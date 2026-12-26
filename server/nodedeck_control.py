#!/usr/bin/env python3
"""
NodeDeck Control Plane API (self-hosted, zero third-party dependencies).

Provides unified multi-user registration (invite-code gated), login, sticky IPAM,
per-user isolated EasyTier mesh credentials, device discovery, and Moonlight
public-certificate auto-pairing across Linux, macOS, and Android clients.
"""

from __future__ import annotations

import hashlib
import hmac
import html as html_lib
import ipaddress
import json
import os
import re
import secrets
import sqlite3
import threading
import time
import urllib.parse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

VERSION = "3.3.0"

DB_PATH = Path(os.environ.get("NODEDECK_DB_PATH", "/var/lib/nodedeck-control/control.db"))
INVITE_CODE = os.environ.get("NODEDECK_INVITE_CODE", "").strip()
SEED_URI = os.environ.get("NODEDECK_SEED_URI", "tcp://127.0.0.1:11010").strip()
PUBLIC_BASE_URL = os.environ.get("NODEDECK_PUBLIC_BASE_URL", "https://lockedflysher.duckdns.org:8443/nodedeck-api").rstrip("/")
LISTEN_PORT = int(os.environ.get("NODEDECK_MESH_LISTEN_PORT", "28443"))
ROOM_LISTEN_PORT = int(os.environ.get("NODEDECK_ROOM_LISTEN_PORT", "28444"))
BIND_HOST = os.environ.get("NODEDECK_BIND_HOST", "127.0.0.1")
BIND_PORT = int(os.environ.get("NODEDECK_PORT", "18443"))
DEFAULT_SUBNET = os.environ.get("NODEDECK_DEFAULT_SUBNET", "10.99.0.0/24")
DEVICE_ONLINE_TTL_SEC = int(os.environ.get("NODEDECK_DEVICE_TTL_SEC", "120"))
SESSION_TTL_SEC = int(os.environ.get("NODEDECK_SESSION_TTL_SEC", str(90 * 86400)))
GUEST_SESSION_TTL_SEC = int(os.environ.get("NODEDECK_GUEST_TTL_SEC", str(12 * 3600)))
COLLAB_DEFAULT_TTL_SEC = int(os.environ.get("NODEDECK_COLLAB_TTL_SEC", "1800"))
AUTH_RATE_WINDOW_SEC = int(os.environ.get("NODEDECK_AUTH_RATE_WINDOW_SEC", "300"))
AUTH_RATE_MAX_FAILURES = int(os.environ.get("NODEDECK_AUTH_RATE_MAX_FAILURES", "20"))

ROOM_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
FORBIDDEN_ROOM_PORTS = {22, 23, 135, 137, 138, 139, 445, 3389, 5900, 47984, 47989, 47990, 48010, 48025}
GAME_PORT_PRESETS: dict[str, list[dict[str, Any]]] = {
    "minecraft": [{"port": 25565, "protocol": "tcp", "label": "Minecraft"}],
    "project zomboid": [
        {"port": 16261, "protocol": "udp", "label": "Zomboid Main"},
        {"port": 16262, "protocol": "udp", "label": "Zomboid Direct"},
    ],
    "terraria": [{"port": 7777, "protocol": "tcp", "label": "Terraria"}],
    "palworld": [{"port": 8211, "protocol": "udp", "label": "Palworld"}],
    "stardew valley": [{"port": 24642, "protocol": "udp", "label": "Stardew Valley"}],
    "factorio": [{"port": 34197, "protocol": "udp", "label": "Factorio"}],
    "don't starve together": [{"port": 10999, "protocol": "udp", "label": "DST"}],
}

USERNAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{1,31}$")
UNIQUE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{4,64}$")
DB_LOCK = threading.RLock()
AUTH_FAILURES: dict[str, list[float]] = {}
AUTH_FAILURES_MAX_IPS = 4096
TOKEN_HASH_PREFIX = "sha256:"


def hash_token(raw_token: str) -> str:
    """Stores only SHA-256 hashes of bearer/guest tokens in SQLite (Headscale pattern)."""
    t = raw_token.strip()
    if t.startswith(TOKEN_HASH_PREFIX):
        return t
    return TOKEN_HASH_PREFIX + hashlib.sha256(t.encode("utf-8")).hexdigest()


def _prune_auth_failures_unlocked(now: float) -> None:
    if len(AUTH_FAILURES) <= AUTH_FAILURES_MAX_IPS:
        return
    expired = [ip for ip, ts in AUTH_FAILURES.items() if not any((now - t) <= AUTH_RATE_WINDOW_SEC for t in ts)]
    for ip in expired:
        AUTH_FAILURES.pop(ip, None)
    while len(AUTH_FAILURES) > AUTH_FAILURES_MAX_IPS:
        oldest_ip = min(AUTH_FAILURES.items(), key=lambda kv: kv[1][-1] if kv[1] else 0.0)[0]
        AUTH_FAILURES.pop(oldest_ip, None)


def _check_auth_rate_limit(client_ip: str) -> bool:
    now = time.monotonic()
    with DB_LOCK:
        stamps = [t for t in AUTH_FAILURES.get(client_ip, []) if (now - t) <= AUTH_RATE_WINDOW_SEC]
        if stamps:
            AUTH_FAILURES[client_ip] = stamps
        else:
            AUTH_FAILURES.pop(client_ip, None)
        return len(stamps) < AUTH_RATE_MAX_FAILURES


def _record_auth_failure(client_ip: str) -> None:
    now = time.monotonic()
    with DB_LOCK:
        _prune_auth_failures_unlocked(now)
        stamps = [t for t in AUTH_FAILURES.get(client_ip, []) if (now - t) <= AUTH_RATE_WINDOW_SEC]
        stamps.append(now)
        AUTH_FAILURES[client_ip] = stamps


def get_db() -> sqlite3.Connection:
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(DB_PATH), timeout=15.0, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout=10000")
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA foreign_keys=ON")
    return conn


def init_db() -> None:
    with DB_LOCK:
        conn = get_db()
        try:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS users (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    username TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    password_salt TEXT NOT NULL,
                    password_hash TEXT NOT NULL,
                    mesh_network_name TEXT NOT NULL UNIQUE,
                    mesh_network_secret TEXT NOT NULL,
                    mesh_subnet TEXT NOT NULL DEFAULT '10.99.0.0/24',
                    created_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS devices (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    device_id TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    platform TEXT NOT NULL,
                    role TEXT NOT NULL DEFAULT 'controller',
                    virtual_ip TEXT NOT NULL,
                    ssh_user TEXT NOT NULL DEFAULT '',
                    ssh_port INTEGER NOT NULL DEFAULT 22,
                    sunshine_http_port INTEGER NOT NULL DEFAULT 47989,
                    sunshine_https_port INTEGER NOT NULL DEFAULT 47984,
                    sunshine_enabled INTEGER NOT NULL DEFAULT 0,
                    lan_ips TEXT NOT NULL DEFAULT '[]',
                    mac_addresses TEXT NOT NULL DEFAULT '[]',
                    last_seen INTEGER NOT NULL,
                    created_at INTEGER NOT NULL,
                    UNIQUE(user_id, device_id),
                    UNIQUE(user_id, virtual_ip)
                );

                CREATE TABLE IF NOT EXISTS sessions (
                    token TEXT PRIMARY KEY,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    device_id TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    last_used_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS client_certs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    device_id TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    unique_id TEXT NOT NULL,
                    cert_pem TEXT NOT NULL,
                    updated_at INTEGER NOT NULL,
                    UNIQUE(user_id, device_id)
                );

                CREATE TABLE IF NOT EXISTS ssh_keys (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    device_id TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    public_key TEXT NOT NULL,
                    updated_at INTEGER NOT NULL,
                    UNIQUE(user_id, device_id)
                );

                CREATE TABLE IF NOT EXISTS device_commands (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    target_device_id TEXT NOT NULL,
                    sender_device_id TEXT NOT NULL,
                    action TEXT NOT NULL,
                    payload_json TEXT NOT NULL DEFAULT '{}',
                    status TEXT NOT NULL DEFAULT 'pending',
                    result_json TEXT NOT NULL DEFAULT '{}',
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_device_commands_target
                    ON device_commands(user_id, target_device_id, status);

                CREATE TABLE IF NOT EXISTS rooms (
                    id TEXT PRIMARY KEY,
                    room_code TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL,
                    game_name TEXT NOT NULL DEFAULT 'Custom',
                    owner_user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    host_user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    host_device_id TEXT NOT NULL,
                    password_salt TEXT NOT NULL DEFAULT '',
                    password_hash TEXT NOT NULL DEFAULT '',
                    mesh_network_name TEXT NOT NULL UNIQUE,
                    mesh_network_secret TEXT NOT NULL,
                    mesh_subnet TEXT NOT NULL,
                    exposed_ports_json TEXT NOT NULL DEFAULT '[]',
                    acl_revision INTEGER NOT NULL DEFAULT 1,
                    max_members INTEGER NOT NULL DEFAULT 16,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS room_members (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
                    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    device_id TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    platform TEXT NOT NULL,
                    virtual_ip TEXT NOT NULL,
                    active INTEGER NOT NULL DEFAULT 1,
                    last_seen INTEGER NOT NULL,
                    joined_at INTEGER NOT NULL,
                    UNIQUE(room_id, user_id, device_id),
                    UNIQUE(room_id, virtual_ip)
                );
                CREATE INDEX IF NOT EXISTS idx_room_members_device
                    ON room_members(user_id, device_id, active);

                CREATE TABLE IF NOT EXISTS room_guests (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
                    guest_token TEXT NOT NULL UNIQUE,
                    guest_name TEXT NOT NULL,
                    device_id TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    platform TEXT NOT NULL,
                    virtual_ip TEXT NOT NULL,
                    client_unique_id TEXT NOT NULL DEFAULT '',
                    client_cert_pem TEXT NOT NULL DEFAULT '',
                    active INTEGER NOT NULL DEFAULT 1,
                    last_seen INTEGER NOT NULL,
                    joined_at INTEGER NOT NULL,
                    expires_at INTEGER NOT NULL,
                    UNIQUE(room_id, virtual_ip)
                );
                CREATE INDEX IF NOT EXISTS idx_room_guests_room
                    ON room_guests(room_id, active);
                """
            )
            # Safe idempotent migrations for existing databases
            cols = {r["name"] for r in conn.execute("PRAGMA table_info(devices)").fetchall()}
            if "mac_addresses" not in cols:
                conn.execute("ALTER TABLE devices ADD COLUMN mac_addresses TEXT NOT NULL DEFAULT '[]'")
            rcols = {r["name"] for r in conn.execute("PRAGMA table_info(rooms)").fetchall()}
            if "room_type" not in rcols:
                conn.execute("ALTER TABLE rooms ADD COLUMN room_type TEXT NOT NULL DEFAULT 'game'")
            if "status" not in rcols:
                conn.execute("ALTER TABLE rooms ADD COLUMN status TEXT NOT NULL DEFAULT 'active'")
            if "expires_at" not in rcols:
                conn.execute("ALTER TABLE rooms ADD COLUMN expires_at INTEGER NOT NULL DEFAULT 0")
            if "collab_peer_json" not in rcols:
                conn.execute("ALTER TABLE rooms ADD COLUMN collab_peer_json TEXT NOT NULL DEFAULT '{}'")
            if "host_sunshine_http_port" not in rcols:
                conn.execute("ALTER TABLE rooms ADD COLUMN host_sunshine_http_port INTEGER NOT NULL DEFAULT 47989")
            ucols = {r["name"] for r in conn.execute("PRAGMA table_info(users)").fetchall()}
            if "display_name" not in ucols:
                conn.execute("ALTER TABLE users ADD COLUMN display_name TEXT NOT NULL DEFAULT ''")
            if "avatar" not in ucols:
                conn.execute("ALTER TABLE users ADD COLUMN avatar TEXT NOT NULL DEFAULT ''")
            gcols = {r["name"] for r in conn.execute("PRAGMA table_info(room_guests)").fetchall()}
            if "avatar" not in gcols:
                conn.execute("ALTER TABLE room_guests ADD COLUMN avatar TEXT NOT NULL DEFAULT ''")
            # One-time seamless migration: hash any legacy plaintext bearer/guest tokens at rest
            legacy_sess = conn.execute(
                "SELECT token FROM sessions WHERE token NOT LIKE 'sha256:%'"
            ).fetchall()
            for row in legacy_sess:
                raw_t = row["token"]
                conn.execute("UPDATE OR IGNORE sessions SET token = ? WHERE token = ?", (hash_token(raw_t), raw_t))
            legacy_guests = conn.execute(
                "SELECT id, guest_token FROM room_guests WHERE guest_token NOT LIKE 'sha256:%'"
            ).fetchall()
            for row in legacy_guests:
                conn.execute("UPDATE room_guests SET guest_token = ? WHERE id = ?", (hash_token(row["guest_token"]), row["id"]))
            conn.commit()
        finally:
            conn.close()


def hash_password(password: str, salt_hex: str | None = None) -> tuple[str, str]:
    salt = bytes.fromhex(salt_hex) if salt_hex else secrets.token_bytes(16)
    derived = hashlib.scrypt(
        password.encode("utf-8"),
        salt=salt,
        n=16384,
        r=8,
        p=1,
        dklen=32,
    )
    return salt.hex(), derived.hex()


def verify_password(password: str, salt_hex: str, expected_hash: str) -> bool:
    _, candidate = hash_password(password, salt_hex)
    return hmac.compare_digest(candidate, expected_hash)


def allocate_virtual_ip(
    conn: sqlite3.Connection,
    user_id: int,
    subnet_cidr: str,
    preferred_ip: str | None = None,
) -> str:
    net = ipaddress.IPv4Network(subnet_cidr, strict=False)
    rows = conn.execute("SELECT virtual_ip FROM devices WHERE user_id = ?", (user_id,)).fetchall()
    used = {r["virtual_ip"].split("/")[0] for r in rows}
    # Reserve .254 for seed relay convention if within /24
    reserved_last = str(net.broadcast_address - 1) if net.num_addresses >= 16 else ""

    if preferred_ip:
        cand = preferred_ip.split("/")[0].strip()
        try:
            addr = ipaddress.IPv4Address(cand)
            if addr in net and addr != net.network_address and addr != net.broadcast_address:
                if cand != reserved_last and cand not in used:
                    return cand
        except ValueError:
            pass

    # Prefer strictly fresh IPs above the current high-water mark so newly enrolled devices
    # (e.g. a new iPad) do not immediately reuse a recently deleted/formatted device's IP
    # and collide with stale ~/.ssh/config entries on other machines.
    used_ints = []
    for u in used:
        try:
            used_ints.append(int(ipaddress.IPv4Address(u)))
        except ValueError:
            pass
    high_water = max(used_ints) if used_ints else int(net.network_address)

    for host in net.hosts():
        s = str(host)
        if s == reserved_last or s in used:
            continue
        if int(host) > high_water:
            return s

    # Wrap around only when the upper range is exhausted
    for host in net.hosts():
        s = str(host)
        if s == reserved_last or s in used:
            continue
        return s
    raise RuntimeError("No available virtual IPv4 addresses in user subnet")


def normalize_mac_addresses(raw: Any) -> list[str]:
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        s = str(item or "").strip().upper().replace("-", ":")
        hex_only = s.replace(":", "")
        if len(hex_only) != 12:
            continue
        try:
            b = bytes.fromhex(hex_only)
        except ValueError:
            continue
        if b == b"\x00" * 6 or b == b"\xff" * 6 or (b[0] & 1) != 0:
            continue
        norm = ":".join(f"{x:02X}" for x in b)
        if norm not in seen:
            seen.add(norm)
            out.append(norm)
        if len(out) >= 8:
            break
    return out


def upsert_device(
    conn: sqlite3.Connection,
    user: sqlite3.Row,
    payload: dict[str, Any],
) -> sqlite3.Row:
    now = int(time.time())
    user_id = int(user["id"])
    subnet = user["mesh_subnet"]
    device_id = str(payload.get("device_id") or "").strip()
    if not device_id:
        device_id = f"dev-{secrets.token_hex(8)}"
    device_name = str(payload.get("device_name") or "device").strip()[:64] or "device"
    platform = str(payload.get("platform") or "unknown").strip().lower()[:32]
    role = str(payload.get("role") or "controller").strip().lower()
    if role not in ("controller", "host", "both"):
        role = "controller"
    ssh_user = str(payload.get("ssh_user") or "").strip()[:64]
    ssh_port = int(payload.get("ssh_port") or 22)
    sunshine_http_port = int(payload.get("sunshine_http_port") or 47989)
    sunshine_https_port = int(payload.get("sunshine_https_port") or max(1, sunshine_http_port - 5))
    sunshine_enabled = 1 if bool(payload.get("sunshine_enabled", False)) else 0
    lan_ips = payload.get("lan_ips")
    lan_ips_json = json.dumps(lan_ips if isinstance(lan_ips, list) else [])
    mac_addresses = normalize_mac_addresses(payload.get("mac_addresses"))
    mac_addresses_json = json.dumps(mac_addresses)
    preferred_ip = str(payload.get("preferred_ip") or "").strip() or None

    existing = conn.execute(
        "SELECT * FROM devices WHERE user_id = ? AND device_id = ?",
        (user_id, device_id),
    ).fetchone()

    # Deduplicate reinstalled / container-reset devices before allocating a brand-new virtual_ip:
    # 1) Same user + same platform + overlapping hardware MAC address -> reuse original row & IP.
    # 2) Mobile (ios / android) with same user + same platform + same device_name whose previous
    #    record is offline/stale (last_seen > 120s ago) -> reuse original IP instead of burning
    #    .4, .5, .6 on every LiveContainer / SideStore / PlayCover reinstall.
    reused_existing_id: int | None = None
    if existing is None and mac_addresses:
        mac_set = set(mac_addresses)
        candidates = conn.execute(
            "SELECT * FROM devices WHERE user_id = ? AND platform = ? ORDER BY last_seen DESC",
            (user_id, platform),
        ).fetchall()
        for cand in candidates:
            try:
                cand_macs = set(json.loads(cand["mac_addresses"] or "[]"))
            except Exception:
                cand_macs = set()
            if cand_macs & mac_set:
                existing = cand
                reused_existing_id = int(cand["id"])
                break

    if existing is None and platform in ("ios", "android") and device_name:
        stale_cutoff = now - 120
        stale_cand = conn.execute(
            """
            SELECT * FROM devices
            WHERE user_id = ? AND platform = ? AND LOWER(device_name) = LOWER(?)
              AND last_seen < ?
            ORDER BY last_seen DESC
            LIMIT 1
            """,
            (user_id, platform, device_name, stale_cutoff),
        ).fetchone()
        if stale_cand is not None:
            existing = stale_cand
            reused_existing_id = int(stale_cand["id"])

    if existing is None:
        vip = allocate_virtual_ip(conn, user_id, subnet, preferred_ip=preferred_ip)
        conn.execute(
            """
            INSERT INTO devices (
                user_id, device_id, device_name, platform, role, virtual_ip,
                ssh_user, ssh_port, sunshine_http_port, sunshine_https_port,
                sunshine_enabled, lan_ips, mac_addresses, last_seen, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                user_id, device_id, device_name, platform, role, vip,
                ssh_user, ssh_port, sunshine_http_port, sunshine_https_port,
                sunshine_enabled, lan_ips_json, mac_addresses_json, now, now,
            ),
        )
    else:
        conn.execute(
            """
            UPDATE devices SET
                device_id = ?,
                device_name = ?,
                platform = ?,
                role = ?,
                ssh_user = CASE WHEN ? != '' THEN ? ELSE ssh_user END,
                ssh_port = ?,
                sunshine_http_port = ?,
                sunshine_https_port = ?,
                sunshine_enabled = ?,
                lan_ips = ?,
                mac_addresses = CASE WHEN ? != '[]' THEN ? ELSE mac_addresses END,
                last_seen = ?
            WHERE id = ?
            """,
            (
                device_id if reused_existing_id is not None else existing["device_id"],
                device_name, platform, role,
                ssh_user, ssh_user, ssh_port,
                sunshine_http_port, sunshine_https_port,
                sunshine_enabled, lan_ips_json,
                mac_addresses_json, mac_addresses_json,
                now,
                existing["id"],
            ),
        )

    row = conn.execute(
        "SELECT * FROM devices WHERE user_id = ? AND device_id = ?",
        (user_id, device_id),
    ).fetchone()
    assert row is not None
    return row


def format_device(row: sqlite3.Row, prefix_len: int, now: int) -> dict[str, Any]:
    last_seen = int(row["last_seen"])
    raw_macs = row["mac_addresses"] if "mac_addresses" in row.keys() else "[]"
    return {
        "device_id": row["device_id"],
        "device_name": row["device_name"],
        "platform": row["platform"],
        "role": row["role"],
        "virtual_ip": row["virtual_ip"],
        "virtual_cidr": f"{row['virtual_ip']}/{prefix_len}",
        "ssh_user": row["ssh_user"],
        "ssh_port": int(row["ssh_port"]),
        "sunshine_http_port": int(row["sunshine_http_port"]),
        "sunshine_https_port": int(row["sunshine_https_port"]),
        "sunshine_enabled": bool(row["sunshine_enabled"]),
        "lan_ips": json.loads(row["lan_ips"] or "[]"),
        "mac_addresses": json.loads(raw_macs or "[]"),
        "last_seen": last_seen,
        "online": (now - last_seen) <= DEVICE_ONLINE_TTL_SEC,
    }


def build_state_payload(
    conn: sqlite3.Connection,
    user: sqlite3.Row,
    current_device: sqlite3.Row,
    token: str | None = None,
) -> dict[str, Any]:
    now = int(time.time())
    net = ipaddress.IPv4Network(user["mesh_subnet"], strict=False)
    prefix_len = net.prefixlen
    dev_rows = conn.execute(
        "SELECT * FROM devices WHERE user_id = ? ORDER BY virtual_ip ASC",
        (user["id"],),
    ).fetchall()
    cert_rows = conn.execute(
        "SELECT device_id, device_name, unique_id, cert_pem, updated_at FROM client_certs WHERE user_id = ?",
        (user["id"],),
    ).fetchall()
    ssh_rows = conn.execute(
        "SELECT device_id, device_name, public_key, updated_at FROM ssh_keys WHERE user_id = ?",
        (user["id"],),
    ).fetchall()
    # Expire stale pending commands older than 5 minutes
    conn.execute(
        "UPDATE device_commands SET status = 'expired', updated_at = ? WHERE user_id = ? AND status = 'pending' AND created_at < ?",
        (now, user["id"], now - 300),
    )
    cmd_rows = conn.execute(
        """
        SELECT id, sender_device_id, action, payload_json, created_at
        FROM device_commands
        WHERE user_id = ? AND target_device_id = ? AND status = 'pending'
        ORDER BY id ASC
        """,
        (user["id"], current_device["device_id"]),
    ).fetchall()

    payload: dict[str, Any] = {
        "user": {
            "username": user["username"],
            "display_name": (user["display_name"] if "display_name" in user.keys() else "") or "",
            "avatar": (user["avatar"] if "avatar" in user.keys() else "") or "",
        },
        "device": format_device(current_device, prefix_len, now),
        "mesh": {
            "network_name": user["mesh_network_name"],
            "network_secret": user["mesh_network_secret"],
            "subnet": user["mesh_subnet"],
            "seed_uri": SEED_URI,
            "listen_port": LISTEN_PORT,
        },
        "devices": [format_device(r, prefix_len, now) for r in dev_rows],
        "client_certs": [
            {
                "device_id": c["device_id"],
                "device_name": c["device_name"],
                "unique_id": c["unique_id"],
                "cert_pem": c["cert_pem"],
                "updated_at": int(c["updated_at"]),
            }
            for c in cert_rows
        ],
        "ssh_public_keys": [
            {
                "device_id": k["device_id"],
                "device_name": k["device_name"],
                "public_key": k["public_key"],
                "updated_at": int(k["updated_at"]),
            }
            for k in ssh_rows
        ],
        "pending_commands": [
            {
                "id": int(cmd["id"]),
                "sender_device_id": cmd["sender_device_id"],
                "action": cmd["action"],
                "payload": json.loads(cmd["payload_json"] or "{}"),
                "created_at": int(cmd["created_at"]),
            }
            for cmd in cmd_rows
        ],
        "active_room": get_active_room_for_device(conn, int(user["id"]), current_device["device_id"], now),
    }
    if token is not None:
        payload["token"] = token
    return payload


def generate_room_code(conn: sqlite3.Connection, prefix: str = "", length: int = 6) -> str:
    for _ in range(64):
        code = prefix + "".join(secrets.choice(ROOM_CODE_ALPHABET) for _ in range(length))
        exists = conn.execute("SELECT 1 FROM rooms WHERE room_code = ?", (code,)).fetchone()
        if exists is None:
            return code
    return prefix + secrets.token_hex(4).upper()


def build_share_metadata(
    room_type: str,
    owner_name: str,
    room_code: str,
    room_name: str = "",
    game_name: str = "",
    base_url: str | None = None,
) -> tuple[str, str]:
    base = (base_url or PUBLIC_BASE_URL).rstrip("/")
    who = (owner_name or "好友").strip()
    note = (room_name or "").strip()
    if room_type == "collab":
        share_url = f"{base}/collab/{room_code}"
        is_generic_note = (not note) or note.startswith(f"{who} 的远程协作") or note.endswith("的远程协作")
        if not is_generic_note:
            share_text = (
                f"嘿，我是 {who}，想请你通过 NodeDeck 帮我远程看一下电脑（{note}）。\n"
                f"点击下方链接即可直接连接，结束后权限会自动收回：\n"
                f"{share_url}\n"
                f"协作口令：{room_code}"
            )
        else:
            share_text = (
                f"嘿，我是 {who}，邀请你通过 NodeDeck 临时远程协助我的电脑。\n"
                f"点击下方链接即可直接连接，断开后权限会自动收回：\n"
                f"{share_url}\n"
                f"协作口令：{room_code}"
            )
    else:
        share_url = f"{base}/room/{room_code}"
        g = (game_name or "联机游戏").strip()
        r = note or room_code
        share_text = (
            f"{who} 邀请你一起玩「{g}」，房间「{r}」已就绪，无需账号也能直接加入：\n"
            f"{share_url}\n"
            f"房间码：{room_code}"
        )
    return share_url, share_text


def allocate_room_subnet(conn: sqlite3.Connection) -> str:
    now = int(time.time())
    rows = conn.execute(
        "SELECT mesh_subnet FROM rooms WHERE status = 'active' AND (expires_at = 0 OR expires_at > ?)",
        (now,),
    ).fetchall()
    used = {r["mesh_subnet"] for r in rows}
    for bucket in range(1, 251):
        cand = f"10.100.{bucket}.0/24"
        if cand not in used:
            return cand
    for bucket in range(1, 251):
        cand = f"10.101.{bucket}.0/24"
        if cand not in used:
            return cand
    raise RuntimeError("No available room subnets")


def allocate_room_virtual_ip(
    conn: sqlite3.Connection,
    room_id: str,
    subnet_cidr: str,
    prefer_first: bool = False,
) -> str:
    net = ipaddress.IPv4Network(subnet_cidr, strict=False)
    rows_m = conn.execute("SELECT virtual_ip FROM room_members WHERE room_id = ?", (room_id,)).fetchall()
    rows_g = conn.execute("SELECT virtual_ip FROM room_guests WHERE room_id = ?", (room_id,)).fetchall()
    used = {r["virtual_ip"].split("/")[0] for r in rows_m} | {r["virtual_ip"].split("/")[0] for r in rows_g}
    reserved_last = str(net.broadcast_address - 1) if net.num_addresses >= 16 else ""
    hosts = [str(h) for h in net.hosts() if str(h) != reserved_last]
    if prefer_first and hosts and hosts[0] not in used:
        return hosts[0]
    for ip in hosts:
        if ip not in used:
            return ip
    raise RuntimeError("Room is full (no available IPv4 addresses)")


def normalize_exposed_ports(raw: Any, game_name: str = "") -> list[dict[str, Any]]:
    if raw is None:
        preset = GAME_PORT_PRESETS.get(game_name.strip().lower())
        return [dict(item) for item in preset] if preset else []
    if not isinstance(raw, list):
        raise ValueError("exposed_ports must be a list")
    out: list[dict[str, Any]] = []
    seen: set[tuple[int, str]] = set()
    for item in raw:
        if not isinstance(item, dict):
            raise ValueError("Each exposed port entry must be an object")
        try:
            port = int(item.get("port"))
        except (TypeError, ValueError):
            raise ValueError("Port must be an integer between 1 and 65535")
        if port < 1 or port > 65535:
            raise ValueError(f"Port {port} out of valid range (1-65535)")
        if port in FORBIDDEN_ROOM_PORTS:
            raise ValueError(
                f"Port {port} is a protected system/remote-control port and cannot be exposed in a co-op room"
            )
        proto = str(item.get("protocol") or "tcp").strip().lower()
        if proto in ("tcp+udp", "udp+tcp"):
            proto = "both"
        if proto not in ("tcp", "udp", "both"):
            raise ValueError(f"Unsupported protocol '{proto}'; use tcp, udp, or both")
        label = str(item.get("label") or "").strip()[:32]
        key = (port, proto)
        if key in seen:
            continue
        seen.add(key)
        out.append({"port": port, "protocol": proto, "label": label})
        if len(out) >= 16:
            break
    return out


def format_room_payload(
    conn: sqlite3.Connection,
    room: sqlite3.Row,
    viewer_user_id: int | None,
    viewer_device_id: str,
    now: int | None = None,
    viewer_guest_token: str | None = None,
) -> dict[str, Any]:
    now = now or int(time.time())
    net = ipaddress.IPv4Network(room["mesh_subnet"], strict=False)
    prefix_len = net.prefixlen
    owner_row = conn.execute("SELECT username FROM users WHERE id = ?", (room["owner_user_id"],)).fetchone()
    owner_username = owner_row["username"] if owner_row else ""
    room_type = room["room_type"] or "game"
    room_status = room["status"] or "active"
    expires_at = int(room["expires_at"] or 0)
    if room_status == "active" and expires_at > 0 and now >= expires_at:
        room_status = "expired"
    host_sunshine_http_port = int(room["host_sunshine_http_port"] or 47989)

    mem_rows = conn.execute(
        """
        SELECT rm.*, u.username, u.display_name, u.avatar, d.last_seen AS dev_last_seen
        FROM room_members rm
        JOIN users u ON u.id = rm.user_id
        LEFT JOIN devices d ON d.user_id = rm.user_id AND d.device_id = rm.device_id
        WHERE rm.room_id = ?
        ORDER BY
            CASE WHEN rm.user_id = ? AND rm.device_id = ? THEN 0 ELSE 1 END,
            rm.joined_at ASC, rm.id ASC
        """,
        (room["id"], room["host_user_id"], room["host_device_id"]),
    ).fetchall()

    guest_rows = conn.execute(
        """
        SELECT * FROM room_guests
        WHERE room_id = ? AND (expires_at = 0 OR expires_at > ?)
        ORDER BY joined_at ASC, id ASC
        """,
        (room["id"], now),
    ).fetchall()

    members: list[dict[str, Any]] = []
    host_info: dict[str, Any] | None = None
    my_vip = ""
    my_role = "member"
    is_active_self = False

    for r in mem_rows:
        is_host = (int(r["user_id"]) == int(room["host_user_id"]) and r["device_id"] == room["host_device_id"])
        is_self = (
            viewer_guest_token is None
            and viewer_user_id is not None
            and int(r["user_id"]) == viewer_user_id
            and r["device_id"] == viewer_device_id
        )
        last_seen = max(int(r["last_seen"] or 0), int(r["dev_last_seen"] or 0))
        online = (now - last_seen) <= DEVICE_ONLINE_TTL_SEC
        active = bool(r["active"])
        disp_name = (r["display_name"] or "").strip() if "display_name" in r.keys() else ""
        av = (r["avatar"] or "").strip() if "avatar" in r.keys() else ""
        entry = {
            "user_id": int(r["user_id"]),
            "guest_id": 0,
            "is_guest": False,
            "username": r["username"],
            "display_name": disp_name or r["username"],
            "avatar": av,
            "device_id": r["device_id"],
            "device_name": r["device_name"],
            "platform": r["platform"],
            "virtual_ip": r["virtual_ip"],
            "role": "host" if is_host else "member",
            "is_owner": int(r["user_id"]) == int(room["owner_user_id"]),
            "is_self": is_self,
            "active": active,
            "online": online,
            "last_seen": last_seen,
        }
        members.append(entry)
        if is_host:
            host_info = {
                "user_id": int(r["user_id"]),
                "username": r["username"],
                "display_name": disp_name or r["username"],
                "avatar": av,
                "device_id": r["device_id"],
                "device_name": r["device_name"],
                "platform": r["platform"],
                "virtual_ip": r["virtual_ip"],
                "online": online,
                "active": active,
                "sunshine_http_port": host_sunshine_http_port,
            }
        if is_self:
            my_vip = r["virtual_ip"]
            my_role = "host" if is_host else "member"
            is_active_self = active

    viewer_guest_hash = hash_token(viewer_guest_token) if viewer_guest_token else None
    for g in guest_rows:
        is_self_g = (
            viewer_guest_hash is not None
            and hmac.compare_digest(g["guest_token"], viewer_guest_hash)
        )
        last_seen = int(g["last_seen"] or 0)
        online = (now - last_seen) <= DEVICE_ONLINE_TTL_SEC
        active = bool(g["active"])
        g_av = (g["avatar"] or "").strip() if "avatar" in g.keys() else ""
        members.append({
            "user_id": 0,
            "guest_id": int(g["id"]),
            "is_guest": True,
            "username": g["guest_name"],
            "display_name": g["guest_name"],
            "avatar": g_av,
            "device_id": g["device_id"],
            "device_name": g["device_name"],
            "platform": g["platform"],
            "virtual_ip": g["virtual_ip"],
            "role": "member",
            "is_owner": False,
            "is_self": is_self_g,
            "active": active,
            "online": online,
            "last_seen": last_seen,
        })
        if is_self_g:
            my_vip = g["virtual_ip"]
            my_role = "member"
            is_active_self = active

    host_ip = host_info["virtual_ip"] if host_info else ""
    raw_ports = json.loads(room["exposed_ports_json"] or "[]")
    exposed_ports: list[dict[str, Any]] = []
    for p in raw_ports:
        port_num = int(p.get("port", 0))
        proto = str(p.get("protocol", "tcp"))
        label = str(p.get("label", ""))
        exposed_ports.append({
            "port": port_num,
            "protocol": proto,
            "label": label,
            "connect_address": f"{host_ip}:{port_num}" if host_ip and port_num > 0 else "",
        })

    viewer_is_host = (
        viewer_guest_token is None
        and viewer_user_id is not None
        and int(room["host_user_id"]) == viewer_user_id
        and room["host_device_id"] == viewer_device_id
    )
    owner_row_disp = conn.execute("SELECT display_name FROM users WHERE id = ?", (room["owner_user_id"],)).fetchone()
    owner_display = ((owner_row_disp["display_name"] if owner_row_disp else "") or "").strip() or owner_username
    share_url, share_text = build_share_metadata(
        room_type,
        owner_display,
        room["room_code"],
        room_name=room["name"] or "",
        game_name=room["game_name"] or "",
    )
    collab_peer_raw = json.loads(room["collab_peer_json"] or "{}")
    collab_peer = collab_peer_raw if (viewer_is_host and collab_peer_raw.get("cert_pem")) else None

    return {
        "id": room["id"],
        "room_type": room_type,
        "status": room_status,
        "expires_at": expires_at,
        "room_code": room["room_code"],
        "invite_code": room["room_code"],
        "share_url": share_url,
        "share_text": share_text,
        "name": room["name"],
        "game_name": room["game_name"],
        "has_password": bool(room["password_hash"]),
        "owner_user_id": int(room["owner_user_id"]),
        "owner_username": owner_username,
        "is_owner": (viewer_guest_token is None and viewer_user_id is not None and int(room["owner_user_id"]) == viewer_user_id),
        "is_host": viewer_is_host,
        "is_guest_viewer": viewer_guest_token is not None,
        "my_role": my_role,
        "my_virtual_ip": my_vip,
        "my_virtual_cidr": f"{my_vip}/{prefix_len}" if my_vip else "",
        "is_active_on_this_device": is_active_self,
        "acl_revision": int(room["acl_revision"]),
        "max_members": int(room["max_members"]),
        "host_sunshine_http_port": host_sunshine_http_port,
        "collab_peer": collab_peer,
        "host": host_info,
        "exposed_ports": exposed_ports,
        "mesh": {
            "network_name": room["mesh_network_name"],
            "network_secret": room["mesh_network_secret"],
            "subnet": room["mesh_subnet"],
            "seed_uri": SEED_URI,
            "listen_port": ROOM_LISTEN_PORT,
        },
        "members": members,
        "created_at": int(room["created_at"]),
        "updated_at": int(room["updated_at"]),
    }


def get_active_room_for_device(
    conn: sqlite3.Connection,
    user_id: int,
    device_id: str,
    now: int | None = None,
) -> dict[str, Any] | None:
    now = now or int(time.time())
    row = conn.execute(
        """
        SELECT r.*
        FROM room_members rm
        JOIN rooms r ON r.id = rm.room_id
        WHERE rm.user_id = ? AND rm.device_id = ? AND rm.active = 1
          AND r.status = 'active'
          AND (r.expires_at = 0 OR r.expires_at > ?)
        ORDER BY r.updated_at DESC
        LIMIT 1
        """,
        (user_id, device_id, now),
    ).fetchone()
    if row is None:
        return None
    return format_room_payload(conn, row, user_id, device_id, now)


def render_invite_landing_html(
    room_type: str,
    inviter: str,
    device_name: str,
    platform: str,
    room_name: str,
    code: str,
    status: str,
    share_text: str,
    server_url: str,
) -> str:
    scheme_action = "collab" if room_type == "collab" else "room"
    qs = urllib.parse.urlencode({"code": code, "inviter": inviter, "server": server_url})
    deep_link = f"nodedeck://{scheme_action}?{qs}"
    page_title = (
        f"{inviter} 邀请你远程协助 · NodeDeck"
        if room_type == "collab"
        else f"{inviter} 邀请你加入联机房间 · NodeDeck"
    )
    badge_label = "NodeDeck 临时远程协助" if room_type == "collab" else "NodeDeck 联机房间邀请"
    is_valid = (status == "active")
    esc = html_lib.escape
    auto_js = f'setTimeout(function(){{ window.location.href = {json.dumps(deep_link)}; }}, 350);' if is_valid else ""
    svg_shield = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" style="flex-shrink:0;margin-top:2px"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg>'
    svg_open = '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/></svg>'
    svg_copy = '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>'
    svg_dl = '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg>'
    return f"""<!doctype html>
<html lang="zh-CN"><head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>{esc(page_title)}</title>
<style>
  :root {{ color-scheme: dark; --bg:#0d1117; --card:#161b22; --border:#2b3441; --text:#f0f6fc; --muted:#8b949e; --accent:#2ba0ab; --accent-fg:#061a1d; --ok:#3fb950; --err:#f85149; }}
  * {{ box-sizing:border-box; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; }}
  body {{ margin:0; background:radial-gradient(circle at top,#132a30,#0d1117 65%); color:var(--text); min-height:100vh; display:flex; align-items:center; justify-content:center; padding:20px; }}
  .card {{ width:100%; max-width:520px; background:var(--card); border:1px solid var(--border); border-radius:16px; padding:26px; box-shadow:0 20px 50px rgba(0,0,0,.45); }}
  .pill {{ display:inline-flex; align-items:center; gap:6px; font-size:12px; font-weight:600; padding:4px 10px; border-radius:999px; background:rgba(43,160,171,.16); color:var(--accent); }}
  h1 {{ margin:14px 0 8px; font-size:21px; line-height:1.35; font-weight:650; }}
  .sub {{ color:var(--muted); font-size:13.5px; line-height:1.6; }}
  .box {{ margin:16px 0; padding:12px 14px; border-radius:11px; background:rgba(13,17,23,.85); border:1px solid var(--border); font-size:13px; }}
  .mono {{ font-family:ui-monospace,SFMono-Regular,Menlo,monospace; white-space:pre-wrap; word-break:break-word; line-height:1.55; }}
  .btn {{ display:flex; align-items:center; justify-content:center; gap:8px; width:100%; text-align:center; padding:11px 16px; border-radius:10px; border:0; font-weight:650; font-size:14.5px; cursor:pointer; text-decoration:none; margin-top:10px; }}
  .btn.primary {{ background:var(--accent); color:var(--accent-fg); }}
  .btn.secondary {{ background:transparent; border:1px solid var(--border); color:var(--text); font-size:13.5px; }}
  .shield {{ margin-top:14px; padding:10px 12px; border-radius:10px; background:rgba(63,185,80,.10); border:1px solid rgba(63,185,80,.28); color:#aff5b4; font-size:12.5px; line-height:1.55; display:flex; gap:8px; align-items:flex-start; }}
  .err {{ margin-top:14px; padding:10px 12px; border-radius:10px; background:rgba(248,81,73,.12); border:1px solid rgba(248,81,73,.36); color:#ffdcd7; font-size:13px; }}
</style></head><body>
<div class="card">
  <span class="pill">{esc(badge_label)} · {esc(code)}</span>
  <h1>{esc(inviter)} {'邀请你临时远程协助' if room_type == 'collab' else f'邀请你加入「{room_name}」'}</h1>
  <p class="sub">目标主机：<strong>{esc(device_name)}</strong> ({esc(platform)}) · 无需注册账号，打开 NodeDeck 即可直接加入。</p>
  <div class="box">
    <div style="font-size:11.5px;color:var(--muted);margin-bottom:6px;">邀请内容（可直接复制到 NodeDeck 中粘贴）：</div>
    <div class="mono" id="shareTxt">{esc(share_text)}</div>
  </div>
  {'<a class="btn primary" href="' + esc(deep_link) + '">' + svg_open + ('打开 NodeDeck 开始远程协助' if room_type == 'collab' else '打开 NodeDeck 加入联机房间') + '</a>' if is_valid else '<div class="err">该邀请链接已失效、已使用或已结束，请让发起人重新生成。</div>'}
  <button class="btn secondary" onclick="navigator.clipboard&&navigator.clipboard.writeText(document.getElementById('shareTxt').textContent);this.textContent='已复制到剪贴板';">{svg_copy} 复制邀请内容</button>
  <a class="btn secondary" href="https://lockedflysher.github.io/NodeDeck/" target="_blank" rel="noreferrer">{svg_dl} 尚未安装 NodeDeck？前往下载（五端支持）</a>
  <div class="shield">
    {svg_shield}
    <div><strong>零信任临时隔离保障：</strong>{'本次协助采用独立临时 P2P 加密隧道与 EasyTier ACL 防火墙（屏蔽 SSH / SMB / RDP），且远程桌面凭证仅限本次有效——<strong>任意一方断开后，权限立即自动收回</strong>。' if room_type == 'collab' else '联机房间运行在独立虚拟局域网，EasyTier ACL 默认拒绝所有入站，仅放行房主声明的游戏端口，绝不暴露双方个人设备与文件。'}</div>
  </div>
</div>
<script>{auto_js}</script>
</body></html>"""


PORTAL_HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>NodeDeck Control Plane</title>
<style>
  :root { color-scheme: dark; --bg:#0d1117; --card:#161b22; --border:#30363d; --text:#e6edf3; --muted:#8b949e; --accent:#58a6ff; --ok:#3fb950; --err:#f85149; }
  * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  body { margin:0; background:var(--bg); color:var(--text); min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; }
  .wrap { width:100%; max-width:460px; background:var(--card); border:1px solid var(--border); border-radius:14px; padding:24px; box-shadow:0 12px 32px rgba(0,0,0,.45); }
  h1 { margin:0 0 6px; font-size:20px; }
  .sub { margin:0 0 18px; color:var(--muted); font-size:13px; }
  .tabs { display:flex; gap:8px; margin-bottom:16px; }
  .tab { flex:1; padding:9px; border-radius:8px; border:1px solid var(--border); background:transparent; color:var(--muted); cursor:pointer; font-weight:600; }
  .tab.active { background:rgba(88,166,255,.14); border-color:var(--accent); color:var(--text); }
  label { display:block; font-size:12px; color:var(--muted); margin:10px 0 4px; }
  input { width:100%; padding:10px 12px; border-radius:8px; border:1px solid var(--border); background:#0d1117; color:var(--text); font-size:14px; }
  button.primary { width:100%; margin-top:16px; padding:11px; border:0; border-radius:8px; background:var(--accent); color:#081018; font-weight:700; font-size:14px; cursor:pointer; }
  button.secondary { margin-top:12px; padding:8px 12px; border-radius:8px; border:1px solid var(--border); background:transparent; color:var(--text); cursor:pointer; }
  .msg { margin-top:12px; font-size:13px; min-height:18px; }
  .msg.ok { color:var(--ok); }
  .msg.err { color:var(--err); }
  .dev { display:flex; justify-content:space-between; align-items:center; padding:10px 12px; border:1px solid var(--border); border-radius:10px; margin-top:8px; background:#0d1117; }
  .badge { font-size:11px; padding:2px 8px; border-radius:999px; border:1px solid var(--border); }
  .badge.on { color:var(--ok); border-color:rgba(63,185,80,.4); }
  .badge.off { color:var(--muted); }
  .hidden { display:none; }
</style>
</head>
<body>
<div class="wrap">
  <h1>NodeDeck 账号控制面</h1>
  <p class="sub">登录或凭邀请码注册后，在 Linux / macOS / Android 客户端直接登录即可自动加入私有 P2P 虚拟网。</p>
  <div id="authBox">
    <div class="tabs">
      <button class="tab active" id="tabLogin" onclick="setMode('login')">登录查看设备</button>
      <button class="tab" id="tabReg" onclick="setMode('register')">邀请码注册</button>
    </div>
    <label>用户名</label>
    <input id="u" autocomplete="username" placeholder="2-32位字母/数字/._-" />
    <label>密码</label>
    <input id="p" type="password" autocomplete="current-password" placeholder="4-128位密码" />
    <div id="invWrap" class="hidden">
      <label>邀请码</label>
      <input id="inv" placeholder="请输入邀请码" />
    </div>
    <button class="primary" id="submitBtn" onclick="submitAuth()">登录</button>
    <div id="msg" class="msg"></div>
  </div>
  <div id="dashBox" class="hidden">
    <div style="display:flex;justify-content:space-between;align-items:center;">
      <div><strong id="who"></strong><div class="sub" id="subnetInfo" style="margin:2px 0 0;"></div></div>
      <button class="secondary" onclick="logout()">退出</button>
    </div>
    <div id="devList" style="margin-top:12px;"></div>
  </div>
</div>
<script>
const base = window.location.pathname.replace(/\\/+$/, "");
let mode = "login";
let token = sessionStorage.getItem("nd_token") || "";
function setMode(m) {
  mode = m;
  document.getElementById("tabLogin").classList.toggle("active", m === "login");
  document.getElementById("tabReg").classList.toggle("active", m === "register");
  document.getElementById("invWrap").classList.toggle("hidden", m !== "register");
  document.getElementById("submitBtn").textContent = m === "register" ? "注册账号" : "登录";
  document.getElementById("msg").textContent = "";
}
function showMsg(text, ok) {
  const el = document.getElementById("msg");
  el.textContent = text;
  el.className = "msg " + (ok ? "ok" : "err");
}
async function submitAuth() {
  const username = document.getElementById("u").value.trim();
  const password = document.getElementById("p").value;
  const invite_code = document.getElementById("inv").value.trim();
  const payload = { username, password, device_id: "web-portal-" + username, device_name: "Web Portal", platform: "web", role: "controller" };
  if (mode === "register") payload.invite_code = invite_code;
  try {
    const res = await fetch(base + (mode === "register" ? "/api/v1/auth/register" : "/api/v1/auth/login"), {
      method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify(payload)
    });
    const data = await res.json();
    if (!res.ok) { showMsg(data.error || ("HTTP " + res.status), false); return; }
    token = data.token || "";
    sessionStorage.setItem("nd_token", token);
    renderDash(data);
  } catch (e) { showMsg(String(e), false); }
}
function renderDash(data) {
  document.getElementById("authBox").classList.add("hidden");
  document.getElementById("dashBox").classList.remove("hidden");
  document.getElementById("who").textContent = "账号：" + (data.user?.username || "");
  document.getElementById("subnetInfo").textContent = "私网子网：" + (data.mesh?.subnet || "") + " · 已注册设备 " + (data.devices?.length || 0) + " 台";
  const list = document.getElementById("devList");
  list.innerHTML = "";
  (data.devices || []).forEach(d => {
    const row = document.createElement("div");
    row.className = "dev";
    const left = document.createElement("div");
    const title = document.createElement("div");
    const nameEl = document.createElement("strong");
    nameEl.textContent = d.device_name || "";
    const metaEl = document.createElement("span");
    metaEl.style.cssText = "color:var(--muted);font-size:12px;margin-left:6px;";
    metaEl.textContent = `[${d.platform}/${d.role}]`;
    title.append(nameEl, metaEl);
    const sub = document.createElement("div");
    sub.style.cssText = "color:var(--muted);font-size:12px;margin-top:2px;";
    sub.textContent = (d.virtual_ip || "") + (d.sunshine_enabled ? ` · Remote Desktop :${d.sunshine_http_port}` : "");
    left.append(title, sub);
    const badge = document.createElement("span");
    badge.className = "badge " + (d.online ? "on" : "off");
    badge.textContent = d.online ? "在线" : "离线";
    row.append(left, badge);
    list.appendChild(row);
  });
}
async function logout() {
  if (token) {
    try { await fetch(base + "/api/v1/auth/logout", { method: "POST", headers: {"Authorization": "Bearer " + token, "Content-Type": "application/json"}, body: "{}" }); } catch {}
  }
  token = "";
  sessionStorage.removeItem("nd_token");
  document.getElementById("dashBox").classList.add("hidden");
  document.getElementById("authBox").classList.remove("hidden");
}
if (token) {
  fetch(base + "/api/v1/state", { headers: {"Authorization": "Bearer " + token} })
    .then(r => r.ok ? r.json() : Promise.reject())
    .then(renderDash)
    .catch(() => { token = ""; sessionStorage.removeItem("nd_token"); });
}
</script>
</body>
</html>
"""


class ControlPlaneHandler(BaseHTTPRequestHandler):
    server_version = f"NodeDeckControl/{VERSION}"

    def log_message(self, fmt: str, *args: Any) -> None:
        # Never log Authorization headers or secrets
        print(f"[nodedeck-control] {self.address_string()} {fmt % args}", flush=True)

    def _send_html(self, status: int, html: str) -> None:
        raw = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _send_json(self, status: int, body: dict[str, Any]) -> None:
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length") or "0")
        if length <= 0 or length > 256 * 1024:
            return {}
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8"))

    def _client_ip(self) -> str:
        peer_ip = self.client_address[0]
        if peer_ip in ("127.0.0.1", "::1"):
            forwarded = (self.headers.get("X-Real-IP") or "").strip()
            if forwarded:
                return forwarded
        return peer_ip

    def _authenticate(self, conn: sqlite3.Connection) -> tuple[sqlite3.Row, sqlite3.Row, str] | None:
        auth = self.headers.get("Authorization") or ""
        if not auth.startswith("Bearer "):
            return None
        token = auth[7:].strip()
        if not token:
            return None
        token_key = hash_token(token)
        sess = conn.execute("SELECT * FROM sessions WHERE token = ?", (token_key,)).fetchone()
        if sess is None:
            return None
        now = int(time.time())
        if SESSION_TTL_SEC > 0 and (now - int(sess["last_used_at"])) > SESSION_TTL_SEC:
            conn.execute("DELETE FROM sessions WHERE token = ?", (token_key,))
            conn.commit()
            return None
        user = conn.execute("SELECT * FROM users WHERE id = ?", (sess["user_id"],)).fetchone()
        if user is None:
            return None
        dev = conn.execute(
            "SELECT * FROM devices WHERE user_id = ? AND device_id = ?",
            (user["id"], sess["device_id"]),
        ).fetchone()
        if dev is None:
            return None
        conn.execute("UPDATE sessions SET last_used_at = ? WHERE token = ?", (now, token_key))
        return user, dev, token_key

    def _authenticate_guest(self, conn: sqlite3.Connection) -> tuple[sqlite3.Row, sqlite3.Row, str] | None:
        tok = (self.headers.get("X-NodeDeck-Guest-Token") or "").strip()
        if not tok:
            auth = self.headers.get("Authorization") or ""
            if auth.startswith("Guest "):
                tok = auth[6:].strip()
        if not tok:
            return None
        now = int(time.time())
        tok_key = hash_token(tok)
        g = conn.execute("SELECT * FROM room_guests WHERE guest_token = ?", (tok_key,)).fetchone()
        if g is None:
            return None
        if int(g["expires_at"] or 0) > 0 and now >= int(g["expires_at"]):
            conn.execute("DELETE FROM room_guests WHERE id = ?", (g["id"],))
            conn.commit()
            return None
        room = conn.execute("SELECT * FROM rooms WHERE id = ?", (g["room_id"],)).fetchone()
        if room is None or room["status"] != "active" or (int(room["expires_at"] or 0) > 0 and now >= int(room["expires_at"])):
            conn.execute("DELETE FROM room_guests WHERE id = ?", (g["id"],))
            conn.commit()
            return None
        conn.execute("UPDATE room_guests SET last_seen = ? WHERE id = ?", (now, g["id"]))
        return g, room, tok

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/":
            self._send_html(HTTPStatus.OK, PORTAL_HTML)
            return
        if path == "/api/v1/health":
            self._send_json(HTTPStatus.OK, {"ok": True, "version": VERSION})
            return

        if path.startswith("/collab/") or path.startswith("/room/"):
            parts = path.strip("/").split("/")
            if len(parts) == 2 and parts[1]:
                self._handle_invite_landing_page(parts[0], parts[1])
                return

        if path == "/api/v1/guest/room":
            self._handle_guest_get_room()
            return

        if path.startswith("/api/v1/collab/inspect/"):
            code = path.rsplit("/", 1)[-1].strip().upper()
            if code:
                self._handle_collab_inspect(code)
                return

        if path == "/api/v1/state":
            with DB_LOCK:
                conn = get_db()
                try:
                    auth = self._authenticate(conn)
                    if auth is None:
                        self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                        return
                    user, dev, _ = auth
                    conn.execute("UPDATE devices SET last_seen = ? WHERE id = ?", (int(time.time()), dev["id"]))
                    conn.commit()
                    dev = conn.execute("SELECT * FROM devices WHERE id = ?", (dev["id"],)).fetchone()
                    self._send_json(HTTPStatus.OK, build_state_payload(conn, user, dev))
                    return
                finally:
                    conn.close()

        if path == "/api/v1/rooms":
            self._handle_list_rooms()
            return

        if path.startswith("/api/v1/rooms/"):
            parts = path.strip("/").split("/")
            if len(parts) == 4 and parts[2] == "rooms":
                self._handle_get_room(parts[3])
                return

        if path.startswith("/api/v1/commands/"):
            cmd_id_str = path.rsplit("/", 1)[-1]
            if cmd_id_str.isdigit():
                self._handle_get_command(int(cmd_id_str))
                return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def do_DELETE(self) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path.startswith("/api/v1/rooms/"):
            parts = path.strip("/").split("/")
            if len(parts) == 4 and parts[2] == "rooms":
                self._handle_delete_room(parts[3])
                return
        if path.startswith("/api/v1/devices/"):
            parts = path.strip("/").split("/")
            if len(parts) == 4 and parts[2] == "devices":
                self._handle_revoke_device({"device_id": urllib.parse.unquote(parts[3])})
                return
        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        try:
            body = self._read_json()
        except Exception:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid JSON body"})
            return

        if path == "/api/v1/auth/register":
            self._handle_register(body)
        elif path == "/api/v1/auth/login":
            self._handle_login(body)
        elif path == "/api/v1/auth/logout":
            self._handle_logout()
        elif path == "/api/v1/devices/heartbeat":
            self._handle_heartbeat(body)
        elif path == "/api/v1/devices/activate":
            self._handle_activate_device(body)
        elif path == "/api/v1/devices/revoke":
            self._handle_revoke_device(body)
        elif path == "/api/v1/account/profile":
            self._handle_update_account_profile(body)
        elif path == "/api/v1/guest/profile":
            self._handle_update_guest_profile(body)
        elif path == "/api/v1/certs/register":
            self._handle_cert_register(body)
        elif path == "/api/v1/ssh-keys/register":
            self._handle_ssh_key_register(body)
        elif path == "/api/v1/rooms":
            self._handle_create_room(body)
        elif path == "/api/v1/rooms/join":
            self._handle_join_room(body)
        elif path == "/api/v1/rooms/guest-join":
            self._handle_guest_join_room(body)
        elif path == "/api/v1/guest/room/leave":
            self._handle_guest_leave_room()
        elif path == "/api/v1/collab/create":
            self._handle_collab_create(body)
        elif path == "/api/v1/collab/accept":
            self._handle_collab_accept(body)
        elif path.startswith("/api/v1/collab/") and path.endswith("/end"):
            parts = path.strip("/").split("/")
            if len(parts) == 5 and parts[2] == "collab":
                self._handle_collab_end(parts[3])
                return
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})
        elif path.startswith("/api/v1/rooms/"):
            parts = path.strip("/").split("/")
            if len(parts) == 5 and parts[2] == "rooms":
                room_id, action = parts[3], parts[4]
                if action == "activate":
                    self._handle_activate_room(room_id)
                elif action == "deactivate":
                    self._handle_deactivate_room(room_id)
                elif action == "ports":
                    self._handle_update_room_ports(room_id, body)
                elif action == "transfer-host":
                    self._handle_transfer_room_host(room_id, body)
                elif action == "kick":
                    self._handle_kick_room_member(room_id, body)
                elif action == "leave":
                    self._handle_leave_room(room_id)
                else:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})
                return
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})
        elif path.startswith("/api/v1/commands/") and path.endswith("/ack"):
            parts = path.strip("/").split("/")
            if len(parts) == 5 and parts[3].isdigit():
                self._handle_ack_command(int(parts[3]), body)
                return
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid command id"})
        else:
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Not found"})

    def _handle_register(self, body: dict[str, Any]) -> None:
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many failed authentication attempts; try again later"})
            return
        username = str(body.get("username") or "").strip()
        password = str(body.get("password") or "")
        invite = str(body.get("invite_code") or "").strip()

        if not INVITE_CODE:
            self._send_json(HTTPStatus.SERVICE_UNAVAILABLE, {"error": "Registration is disabled on this server"})
            return
        if not hmac.compare_digest(invite, INVITE_CODE):
            _record_auth_failure(client_ip)
            self._send_json(HTTPStatus.FORBIDDEN, {"error": "Invalid invite code"})
            return
        if not USERNAME_RE.match(username):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Username must be 2-32 chars (letters, digits, . _ -)"})
            return
        if len(password) < 4 or len(password) > 128:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Password must be 4-128 characters"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                exists = conn.execute("SELECT id FROM users WHERE username = ?", (username,)).fetchone()
                if exists is not None:
                    self._send_json(HTTPStatus.CONFLICT, {"error": "Username already exists"})
                    return
                now = int(time.time())
                salt_hex, hash_hex = hash_password(password)
                net_name = f"nd-{username.lower()}-{secrets.token_hex(4)}"
                net_secret = secrets.token_urlsafe(24)
                cur = conn.execute(
                    """
                    INSERT INTO users (
                        username, password_salt, password_hash,
                        mesh_network_name, mesh_network_secret, mesh_subnet, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (username, salt_hex, hash_hex, net_name, net_secret, DEFAULT_SUBNET, now),
                )
                user = conn.execute("SELECT * FROM users WHERE id = ?", (cur.lastrowid,)).fetchone()
                dev = upsert_device(conn, user, body)
                token = secrets.token_urlsafe(32)
                conn.execute(
                    "INSERT INTO sessions (token, user_id, device_id, created_at, last_used_at) VALUES (?, ?, ?, ?, ?)",
                    (hash_token(token), user["id"], dev["device_id"], now, now),
                )
                conn.commit()
                self._send_json(HTTPStatus.CREATED, build_state_payload(conn, user, dev, token=token))
            finally:
                conn.close()

    def _handle_login(self, body: dict[str, Any]) -> None:
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many failed login attempts; try again later"})
            return
        username = str(body.get("username") or "").strip()
        password = str(body.get("password") or "")
        if not username or not password:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Username and password required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                user = conn.execute("SELECT * FROM users WHERE username = ?", (username,)).fetchone()
                if user is None or not verify_password(password, user["password_salt"], user["password_hash"]):
                    _record_auth_failure(client_ip)
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Invalid username or password"})
                    return
                now = int(time.time())
                dev = upsert_device(conn, user, body)
                token = secrets.token_urlsafe(32)
                conn.execute(
                    "INSERT INTO sessions (token, user_id, device_id, created_at, last_used_at) VALUES (?, ?, ?, ?, ?)",
                    (hash_token(token), user["id"], dev["device_id"], now, now),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, build_state_payload(conn, user, dev, token=token))
            finally:
                conn.close()

    def _handle_logout(self) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is not None:
                    _, _, token = auth
                    conn.execute("DELETE FROM sessions WHERE token = ?", (token,))
                    conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True})
            finally:
                conn.close()

    def _handle_heartbeat(self, body: dict[str, Any]) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                merged = dict(body)
                merged["device_id"] = dev["device_id"]
                if not merged.get("device_name"):
                    merged["device_name"] = dev["device_name"]
                if not merged.get("platform"):
                    merged["platform"] = dev["platform"]
                if not merged.get("role"):
                    merged["role"] = dev["role"]
                updated_dev = upsert_device(conn, user, merged)
                now = int(time.time())
                conn.execute(
                    "UPDATE room_members SET last_seen = ?, device_name = ?, platform = ? WHERE user_id = ? AND device_id = ?",
                    (now, updated_dev["device_name"], updated_dev["platform"], user["id"], updated_dev["device_id"]),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, build_state_payload(conn, user, updated_dev))
            finally:
                conn.close()

    def _handle_cert_register(self, body: dict[str, Any]) -> None:
        cert_pem = str(body.get("cert_pem") or "").strip()
        unique_id = str(body.get("unique_id") or "").strip()
        if (
            len(cert_pem) > 8192
            or not cert_pem.startswith("-----BEGIN CERTIFICATE-----")
            or not cert_pem.endswith("-----END CERTIFICATE-----")
            or not UNIQUE_ID_RE.match(unique_id)
        ):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Valid X.509 cert_pem and unique_id required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                now = int(time.time())
                device_name = str(body.get("device_name") or dev["device_name"]).strip()[:64]
                conn.execute(
                    """
                    INSERT INTO client_certs (user_id, device_id, device_name, unique_id, cert_pem, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(user_id, device_id) DO UPDATE SET
                        device_name = excluded.device_name,
                        unique_id = excluded.unique_id,
                        cert_pem = excluded.cert_pem,
                        updated_at = excluded.updated_at
                    """,
                    (user["id"], dev["device_id"], device_name, unique_id, cert_pem + "\n", now),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True})
            finally:
                conn.close()

    def _handle_ssh_key_register(self, body: dict[str, Any]) -> None:
        pubkey = str(body.get("public_key") or "").strip()
        allowed_prefixes = (
            "ssh-ed25519 ",
            "ssh-rsa ",
            "ecdsa-sha2-nistp256 ",
            "ecdsa-sha2-nistp384 ",
            "ecdsa-sha2-nistp521 ",
        )
        if not pubkey or "\n" in pubkey or "\r" in pubkey or len(pubkey) > 4096 or not pubkey.startswith(allowed_prefixes):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Valid single-line OpenSSH public_key required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                now = int(time.time())
                device_name = str(body.get("device_name") or dev["device_name"]).strip()[:64]
                conn.execute(
                    """
                    INSERT INTO ssh_keys (user_id, device_id, device_name, public_key, updated_at)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(user_id, device_id) DO UPDATE SET
                        device_name = excluded.device_name,
                        public_key = excluded.public_key,
                        updated_at = excluded.updated_at
                    """,
                    (user["id"], dev["device_id"], device_name, pubkey, now),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True})
            finally:
                conn.close()

    def _sanitize_avatar(self, raw: Any) -> str:
        val = str(raw or "").strip()
        if not val:
            return ""
        if val.startswith("data:image/"):
            # Safe inline avatar data URL (png/jpeg/webp, max 64 KB)
            if not re.match(r"^data:image/(png|jpeg|jpg|webp);base64,[A-Za-z0-9+/=]+$", val):
                raise ValueError("Invalid avatar image format (use png, jpeg, or webp)")
            if len(val) > 65536:
                raise ValueError("Avatar image too large (max 64KB)")
            return val
        if len(val) > 64:
            raise ValueError("Avatar preset too long")
        return val

    def _handle_update_account_profile(self, body: dict[str, Any]) -> None:
        display_name = str(body.get("display_name") or "").strip()[:32]
        try:
            avatar = self._sanitize_avatar(body.get("avatar"))
        except ValueError as e:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
            return
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, _, _ = auth
                conn.execute(
                    "UPDATE users SET display_name = ?, avatar = ? WHERE id = ?",
                    (display_name, avatar, user["id"]),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, {
                    "ok": True,
                    "user": {
                        "username": user["username"],
                        "display_name": display_name,
                        "avatar": avatar,
                    },
                })
            finally:
                conn.close()

    def _handle_update_guest_profile(self, body: dict[str, Any]) -> None:
        guest_token = (self.headers.get("X-NodeDeck-Guest-Token") or "").strip()
        if not guest_token:
            self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Guest token required"})
            return
        guest_name = str(body.get("display_name") or body.get("guest_name") or "").strip()[:32]
        try:
            avatar = self._sanitize_avatar(body.get("avatar"))
        except ValueError as e:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
            return
        now = int(time.time())
        with DB_LOCK:
            conn = get_db()
            try:
                g = conn.execute("SELECT * FROM room_guests WHERE guest_token = ?", (hash_token(guest_token),)).fetchone()
                if g is None or (int(g["expires_at"] or 0) > 0 and now >= int(g["expires_at"])):
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Invalid or expired guest session"})
                    return
                new_name = guest_name or g["guest_name"]
                conn.execute(
                    "UPDATE room_guests SET guest_name = ?, avatar = ?, last_seen = ? WHERE id = ?",
                    (new_name, avatar, now, g["id"]),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (g["room_id"],)).fetchone()
                room_payload = (
                    format_room_payload(conn, room, None, "", now=now, viewer_guest_token=guest_token)
                    if room is not None else None
                )
                self._send_json(HTTPStatus.OK, {
                    "ok": True,
                    "display_name": new_name,
                    "avatar": avatar,
                    "room": room_payload,
                })
            finally:
                conn.close()

    def _handle_revoke_device(self, body: dict[str, Any]) -> None:
        target_id = str(body.get("device_id") or "").strip()
        target_ip = str(body.get("virtual_ip") or "").strip()
        target_name = str(body.get("device_name") or "").strip()
        if not target_id and not target_ip and not target_name:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "device_id, virtual_ip, or device_name required"})
            return
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, _, _ = auth
                target = None
                if target_id:
                    target = conn.execute(
                        "SELECT id, device_id FROM devices WHERE user_id = ? AND device_id = ?",
                        (user["id"], target_id),
                    ).fetchone()
                if target is None and target_ip:
                    target = conn.execute(
                        "SELECT id, device_id FROM devices WHERE user_id = ? AND virtual_ip = ?",
                        (user["id"], target_ip),
                    ).fetchone()
                if target is None and target_name:
                    target = conn.execute(
                        "SELECT id, device_id FROM devices WHERE user_id = ? AND lower(device_name) = lower(?)",
                        (user["id"], target_name),
                    ).fetchone()
                if target is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Device not found in this account"})
                    return
                resolved_id = target["device_id"]
                conn.execute("DELETE FROM sessions WHERE user_id = ? AND device_id = ?", (user["id"], resolved_id))
                conn.execute("DELETE FROM client_certs WHERE user_id = ? AND device_id = ?", (user["id"], resolved_id))
                conn.execute("DELETE FROM ssh_keys WHERE user_id = ? AND device_id = ?", (user["id"], resolved_id))
                conn.execute(
                    "DELETE FROM device_commands WHERE user_id = ? AND (target_device_id = ? OR sender_device_id = ?)",
                    (user["id"], resolved_id, resolved_id),
                )
                conn.execute("DELETE FROM room_members WHERE user_id = ? AND device_id = ?", (user["id"], resolved_id))
                conn.execute("DELETE FROM devices WHERE id = ? AND user_id = ?", (target["id"], user["id"]))
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "revoked_device_id": resolved_id})
            finally:
                conn.close()

    def _handle_activate_device(self, body: dict[str, Any]) -> None:
        target_id = str(body.get("target_device_id") or "").strip()
        target_ip = str(body.get("target_ip") or "").strip()
        target_name = str(body.get("target_name") or "").strip()
        action = str(body.get("action") or "activate_host").strip()
        if action not in ("activate_host", "sync_certs"):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Unsupported command action"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, sender_dev, _ = auth
                target = None
                if target_id:
                    target = conn.execute(
                        "SELECT * FROM devices WHERE user_id = ? AND device_id = ?",
                        (user["id"], target_id),
                    ).fetchone()
                if target is None and target_ip:
                    target = conn.execute(
                        "SELECT * FROM devices WHERE user_id = ? AND virtual_ip = ?",
                        (user["id"], target_ip),
                    ).fetchone()
                if target is None and target_name:
                    target = conn.execute(
                        "SELECT * FROM devices WHERE user_id = ? AND lower(device_name) = lower(?)",
                        (user["id"], target_name),
                    ).fetchone()
                if target is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Target device not found in this account"})
                    return

                now = int(time.time())
                cur = conn.execute(
                    """
                    INSERT INTO device_commands (
                        user_id, target_device_id, sender_device_id, action, payload_json, status, result_json, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, 'pending', '{}', ?, ?)
                    """,
                    (
                        user["id"],
                        target["device_id"],
                        sender_dev["device_id"],
                        action,
                        json.dumps({"requested_by": sender_dev["device_name"]}),
                        now,
                        now,
                    ),
                )
                conn.commit()
                net = ipaddress.IPv4Network(user["mesh_subnet"], strict=False)
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "command_id": int(cur.lastrowid),
                        "status": "pending",
                        "target_device": format_device(target, net.prefixlen, now),
                    },
                )
            finally:
                conn.close()

    def _handle_get_command(self, cmd_id: int) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, _, _ = auth
                row = conn.execute(
                    "SELECT * FROM device_commands WHERE id = ? AND user_id = ?",
                    (cmd_id, user["id"]),
                ).fetchone()
                if row is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Command not found"})
                    return
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "id": int(row["id"]),
                        "target_device_id": row["target_device_id"],
                        "action": row["action"],
                        "status": row["status"],
                        "result": json.loads(row["result_json"] or "{}"),
                        "updated_at": int(row["updated_at"]),
                    },
                )
            finally:
                conn.close()

    def _handle_ack_command(self, cmd_id: int, body: dict[str, Any]) -> None:
        status = str(body.get("status") or "done").strip().lower()
        if status not in ("done", "failed"):
            status = "done"
        result_obj = body.get("result")
        if not isinstance(result_obj, dict):
            result_obj = {}

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                row = conn.execute(
                    "SELECT * FROM device_commands WHERE id = ? AND user_id = ? AND target_device_id = ?",
                    (cmd_id, user["id"], dev["device_id"]),
                ).fetchone()
                if row is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Command not found for this device"})
                    return
                now = int(time.time())
                conn.execute(
                    "UPDATE device_commands SET status = ?, result_json = ?, updated_at = ? WHERE id = ?",
                    (status, json.dumps(result_obj), now, cmd_id),
                )
                # If activation reported updated Sunshine status/ports, persist immediately on device record
                if status == "done" and result_obj.get("sunshine_enabled") is True:
                    hp = int(result_obj.get("sunshine_http_port") or dev["sunshine_http_port"] or 47989)
                    hsp = int(result_obj.get("sunshine_https_port") or max(1, hp - 5))
                    conn.execute(
                        "UPDATE devices SET sunshine_enabled = 1, sunshine_http_port = ?, sunshine_https_port = ?, role = 'both', last_seen = ? WHERE id = ?",
                        (hp, hsp, now, dev["id"]),
                    )
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "id": cmd_id, "status": status})
            finally:
                conn.close()

    # =========================================================================
    # Cross-User Secure Co-op Gaming Rooms (/api/v1/rooms)
    # =========================================================================

    def _handle_list_rooms(self) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                now = int(time.time())
                rows = conn.execute(
                    """
                    SELECT DISTINCT r.*
                    FROM rooms r
                    JOIN room_members rm ON rm.room_id = r.id
                    WHERE rm.user_id = ? AND rm.device_id = ?
                    ORDER BY rm.active DESC, r.updated_at DESC
                    """,
                    (user["id"], dev["device_id"]),
                ).fetchall()
                rooms = [format_room_payload(conn, r, int(user["id"]), dev["device_id"], now) for r in rows]
                self._send_json(HTTPStatus.OK, {"ok": True, "rooms": rooms})
            finally:
                conn.close()

    def _handle_get_room(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                mem = conn.execute(
                    "SELECT 1 FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room_id, user["id"], dev["device_id"]),
                ).fetchone()
                if mem is None:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Not a member of this room"})
                    return
                now = int(time.time())
                conn.execute(
                    "UPDATE room_members SET last_seen = ? WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (now, room_id, user["id"], dev["device_id"]),
                )
                conn.commit()
                self._send_json(
                    HTTPStatus.OK,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_create_room(self, body: dict[str, Any]) -> None:
        name = str(body.get("name") or "").strip()[:64]
        game_name = str(body.get("game_name") or "Custom").strip()[:48] or "Custom"
        password = str(body.get("password") or "")
        activate = bool(body.get("activate", True))
        if not name:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Room name required"})
            return
        if password and (len(password) < 2 or len(password) > 64):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Room password must be 2-64 characters"})
            return
        try:
            ports = normalize_exposed_ports(body.get("exposed_ports"), game_name=game_name)
        except ValueError as e:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                now = int(time.time())
                room_id = f"rm-{secrets.token_hex(6)}"
                room_code = generate_room_code(conn)
                mesh_name = f"nd-room-{secrets.token_hex(5)}"
                mesh_secret = secrets.token_hex(24)
                mesh_subnet = allocate_room_subnet(conn)
                salt_hex, hash_hex = hash_password(password) if password else ("", "")

                conn.execute(
                    """
                    INSERT INTO rooms (
                        id, room_code, name, game_name, owner_user_id, host_user_id, host_device_id,
                        password_salt, password_hash, mesh_network_name, mesh_network_secret,
                        mesh_subnet, exposed_ports_json, acl_revision, max_members, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 16, ?, ?)
                    """,
                    (
                        room_id, room_code, name, game_name, user["id"], user["id"], dev["device_id"],
                        salt_hex, hash_hex, mesh_name, mesh_secret,
                        mesh_subnet, json.dumps(ports, ensure_ascii=False), now, now,
                    ),
                )
                if activate:
                    conn.execute(
                        "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                        (user["id"], dev["device_id"]),
                    )
                vip = allocate_room_virtual_ip(conn, room_id, mesh_subnet, prefer_first=True)
                conn.execute(
                    """
                    INSERT INTO room_members (
                        room_id, user_id, device_id, device_name, platform, virtual_ip, active, last_seen, joined_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (room_id, user["id"], dev["device_id"], dev["device_name"], dev["platform"], vip, 1 if activate else 0, now, now),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                self._send_json(
                    HTTPStatus.CREATED,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_join_room(self, body: dict[str, Any]) -> None:
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many failed attempts; try again later"})
            return
        room_code = str(body.get("room_code") or "").strip().upper()
        password = str(body.get("password") or "")
        activate = bool(body.get("activate", True))
        if not room_code:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "room_code required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE room_code = ?", (room_code,)).fetchone()
                if room is None:
                    _record_auth_failure(client_ip)
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                now = int(time.time())
                if (room["room_type"] or "game") != "game":
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Collaboration invites must use /api/v1/collab/accept"})
                    return
                if room["status"] != "active" or (int(room["expires_at"] or 0) > 0 and now >= int(room["expires_at"])):
                    self._send_json(HTTPStatus.GONE, {"error": "Room has ended or expired"})
                    return
                if room["password_hash"]:
                    if not password or not verify_password(password, room["password_salt"], room["password_hash"]):
                        _record_auth_failure(client_ip)
                        self._send_json(HTTPStatus.FORBIDDEN, {"error": "Invalid room password"})
                        return
                existing = conn.execute(
                    "SELECT * FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room["id"], user["id"], dev["device_id"]),
                ).fetchone()
                if existing is None:
                    cnt_m = int(conn.execute(
                        "SELECT COUNT(*) AS c FROM room_members WHERE room_id = ?",
                        (room["id"],),
                    ).fetchone()["c"])
                    cnt_g = int(conn.execute(
                        "SELECT COUNT(*) AS c FROM room_guests WHERE room_id = ? AND expires_at > ?",
                        (room["id"], now),
                    ).fetchone()["c"])
                    if cnt_m + cnt_g >= int(room["max_members"]):
                        self._send_json(HTTPStatus.CONFLICT, {"error": "Room is full"})
                        return
                    if activate:
                        conn.execute(
                            "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                            (user["id"], dev["device_id"]),
                        )
                    vip = allocate_room_virtual_ip(conn, room["id"], room["mesh_subnet"], prefer_first=False)
                    conn.execute(
                        """
                        INSERT INTO room_members (
                            room_id, user_id, device_id, device_name, platform, virtual_ip, active, last_seen, joined_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (room["id"], user["id"], dev["device_id"], dev["device_name"], dev["platform"], vip, 1 if activate else 0, now, now),
                    )
                else:
                    if activate:
                        conn.execute(
                            "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                            (user["id"], dev["device_id"]),
                        )
                    conn.execute(
                        "UPDATE room_members SET active = ?, last_seen = ?, device_name = ?, platform = ? WHERE id = ?",
                        (1 if activate else int(existing["active"]), now, dev["device_name"], dev["platform"], existing["id"]),
                    )
                conn.execute("UPDATE rooms SET updated_at = ? WHERE id = ?", (now, room["id"]))
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room["id"],)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_activate_room(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                mem = conn.execute(
                    "SELECT id FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room_id, user["id"], dev["device_id"]),
                ).fetchone()
                if mem is None:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Not a member of this room"})
                    return
                now = int(time.time())
                room_row = conn.execute("SELECT status, expires_at FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room_row is None or room_row["status"] != "active" or (int(room_row["expires_at"] or 0) > 0 and now >= int(room_row["expires_at"])):
                    self._send_json(HTTPStatus.GONE, {"error": "Room has ended or expired"})
                    return
                conn.execute(
                    "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                    (user["id"], dev["device_id"]),
                )
                conn.execute(
                    "UPDATE room_members SET active = 1, last_seen = ? WHERE id = ?",
                    (now, mem["id"]),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_deactivate_room(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                conn.execute(
                    "UPDATE room_members SET active = 0 WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room_id, user["id"], dev["device_id"]),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                payload = format_room_payload(conn, room, int(user["id"]), dev["device_id"]) if room else None
                self._send_json(HTTPStatus.OK, {"ok": True, "room": payload})
            finally:
                conn.close()

    def _handle_update_room_ports(self, room_id: str, body: dict[str, Any]) -> None:
        try:
            ports = normalize_exposed_ports(body.get("exposed_ports", []))
        except ValueError as e:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(e)})
            return
        game_name_raw = body.get("game_name")

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                is_owner = int(room["owner_user_id"]) == int(user["id"])
                is_host = (int(room["host_user_id"]) == int(user["id"]) and room["host_device_id"] == dev["device_id"])
                if not (is_owner or is_host):
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Only the room Host or Owner can change open ports"})
                    return
                now = int(time.time())
                game_name = str(game_name_raw).strip()[:48] if game_name_raw is not None and str(game_name_raw).strip() else room["game_name"]
                conn.execute(
                    "UPDATE rooms SET exposed_ports_json = ?, game_name = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                    (json.dumps(ports, ensure_ascii=False), game_name, now, room_id),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_transfer_room_host(self, room_id: str, body: dict[str, Any]) -> None:
        try:
            target_uid = int(body.get("user_id"))
        except (TypeError, ValueError):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "user_id required"})
            return
        target_dev = str(body.get("device_id") or "").strip()
        if not target_dev:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "device_id required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                is_owner = int(room["owner_user_id"]) == int(user["id"])
                is_host = (int(room["host_user_id"]) == int(user["id"]) and room["host_device_id"] == dev["device_id"])
                if not (is_owner or is_host):
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Only the Host or Owner can transfer Host role"})
                    return
                target = conn.execute(
                    "SELECT * FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room_id, target_uid, target_dev),
                ).fetchone()
                if target is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Target member not in room"})
                    return
                now = int(time.time())
                conn.execute(
                    "UPDATE rooms SET host_user_id = ?, host_device_id = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                    (target_uid, target_dev, now, room_id),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {"ok": True, "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)},
                )
            finally:
                conn.close()

    def _handle_kick_room_member(self, room_id: str, body: dict[str, Any]) -> None:
        try:
            target_uid = int(body.get("user_id") or 0)
        except (TypeError, ValueError):
            target_uid = 0
        try:
            target_guest_id = int(body.get("guest_id") or 0)
        except (TypeError, ValueError):
            target_guest_id = 0
        target_dev = str(body.get("device_id") or "").strip()
        if not target_dev and target_guest_id <= 0:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "device_id or guest_id required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                is_owner = int(room["owner_user_id"]) == int(user["id"])
                is_host = (int(room["host_user_id"]) == int(user["id"]) and room["host_device_id"] == dev["device_id"])
                if not (is_owner or is_host):
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Only the Host or Owner can kick members"})
                    return
                if target_guest_id > 0 or target_uid == 0:
                    if target_guest_id > 0:
                        cur = conn.execute(
                            "DELETE FROM room_guests WHERE room_id = ? AND id = ?",
                            (room_id, target_guest_id),
                        )
                    else:
                        cur = conn.execute(
                            "DELETE FROM room_guests WHERE room_id = ? AND device_id = ?",
                            (room_id, target_dev),
                        )
                else:
                    if target_uid == int(room["owner_user_id"]) and not is_owner:
                        self._send_json(HTTPStatus.FORBIDDEN, {"error": "Cannot kick the room Owner"})
                        return
                    if target_uid == int(user["id"]) and target_dev == dev["device_id"]:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Use leave to exit the room yourself"})
                        return
                    cur = conn.execute(
                        "DELETE FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                        (room_id, target_uid, target_dev),
                    )
                if cur.rowcount == 0:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Target member not in room"})
                    return
                # Cryptographically rotate room mesh secret so the kicked device loses mesh access immediately!
                now = int(time.time())
                new_secret = secrets.token_hex(24)
                new_host_uid = int(room["host_user_id"])
                new_host_dev = room["host_device_id"]
                if target_uid == new_host_uid and target_dev == new_host_dev:
                    new_host_uid = int(user["id"])
                    new_host_dev = dev["device_id"]
                conn.execute(
                    """
                    UPDATE rooms
                    SET mesh_network_secret = ?, host_user_id = ?, host_device_id = ?,
                        acl_revision = acl_revision + 1, updated_at = ?
                    WHERE id = ?
                    """,
                    (new_secret, new_host_uid, new_host_dev, now, room_id),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "secret_rotated": True,
                        "room": format_room_payload(conn, room, int(user["id"]), dev["device_id"], now),
                    },
                )
            finally:
                conn.close()

    def _handle_leave_room(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, dev, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                conn.execute(
                    "DELETE FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room_id, user["id"], dev["device_id"]),
                )
                rem = conn.execute(
                    "SELECT * FROM room_members WHERE room_id = ? ORDER BY joined_at ASC, id ASC",
                    (room_id,),
                ).fetchall()
                if not rem:
                    conn.execute("DELETE FROM rooms WHERE id = ?", (room_id,))
                    conn.commit()
                    self._send_json(HTTPStatus.OK, {"ok": True, "dissolved": True})
                    return
                now = int(time.time())
                # Rotate secret on leave as well so departed device cannot rejoin the mesh without re-joining via API
                new_secret = secrets.token_hex(24)
                new_owner = int(room["owner_user_id"])
                if not any(int(r["user_id"]) == new_owner for r in rem):
                    new_owner = int(rem[0]["user_id"])
                new_host_uid = int(room["host_user_id"])
                new_host_dev = room["host_device_id"]
                if new_host_uid == int(user["id"]) and new_host_dev == dev["device_id"]:
                    new_host_uid = int(rem[0]["user_id"])
                    new_host_dev = rem[0]["device_id"]
                conn.execute(
                    """
                    UPDATE rooms
                    SET owner_user_id = ?, host_user_id = ?, host_device_id = ?,
                        mesh_network_secret = ?, acl_revision = acl_revision + 1, updated_at = ?
                    WHERE id = ?
                    """,
                    (new_owner, new_host_uid, new_host_dev, new_secret, now, room_id),
                )
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "dissolved": False})
            finally:
                conn.close()

    def _handle_delete_room(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                user, _, _ = auth
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Room not found"})
                    return
                if int(room["owner_user_id"]) != int(user["id"]):
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Only the room Owner can dissolve this room"})
                    return
                conn.execute("DELETE FROM rooms WHERE id = ?", (room_id,))
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "deleted": True})
            finally:
                conn.close()

    # =========================================================================
    # Accountless Guest Room Joining & Cross-User Temporary Collaboration (v3.0)
    # =========================================================================

    def _handle_invite_landing_page(self, kind: str, code: str) -> None:
        code_norm = code.strip().upper()
        with DB_LOCK:
            conn = get_db()
            try:
                now = int(time.time())
                room = conn.execute("SELECT * FROM rooms WHERE room_code = ?", (code_norm,)).fetchone()
                if room is None:
                    html_doc = render_invite_landing_html(
                        room_type="collab" if kind == "collab" else "game",
                        inviter="NodeDeck",
                        device_name="-",
                        platform="-",
                        room_name="",
                        code=code_norm,
                        status="not_found",
                        share_text=code_norm,
                        server_url=PUBLIC_BASE_URL,
                    )
                    self._send_html(HTTPStatus.NOT_FOUND, html_doc)
                    return
                owner = conn.execute("SELECT username, display_name FROM users WHERE id = ?", (room["owner_user_id"],)).fetchone()
                inviter = ((owner["display_name"] if owner else "") or "").strip() or (owner["username"] if owner else "NodeDeck")
                host_mem = conn.execute(
                    "SELECT device_name, platform FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room["id"], room["host_user_id"], room["host_device_id"]),
                ).fetchone()
                dev_name = host_mem["device_name"] if host_mem else room["host_device_id"]
                plat = host_mem["platform"] if host_mem else "desktop"
                status = room["status"] or "active"
                exp = int(room["expires_at"] or 0)
                if status == "active" and exp > 0 and now >= exp:
                    status = "expired"
                if (room["room_type"] or "game") == "collab":
                    peer_obj = json.loads(room["collab_peer_json"] or "{}")
                    if status == "active" and peer_obj.get("cert_pem"):
                        status = "already_accepted"
                _, share_text = build_share_metadata(
                    room["room_type"] or "game",
                    inviter,
                    room["room_code"],
                    room_name=room["name"] or "",
                    game_name=room["game_name"] or "",
                )
                html_doc = render_invite_landing_html(
                    room_type=room["room_type"] or "game",
                    inviter=inviter,
                    device_name=dev_name,
                    platform=plat,
                    room_name=room["name"],
                    code=room["room_code"],
                    status=status,
                    share_text=share_text,
                    server_url=PUBLIC_BASE_URL,
                )
                self._send_html(HTTPStatus.OK, html_doc)
            finally:
                conn.close()

    def _handle_guest_join_room(self, body: dict[str, Any]) -> None:
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many failed attempts; try again later"})
            return
        room_code = str(body.get("room_code") or "").strip().upper()
        password = str(body.get("password") or "")
        guest_name = str(body.get("guest_name") or "").strip()[:32] or "访客玩家"
        device_id = str(body.get("device_id") or "").strip()[:64] or f"guest-{secrets.token_hex(6)}"
        device_name = str(body.get("device_name") or guest_name).strip()[:64]
        platform = str(body.get("platform") or "desktop").strip()[:24]
        if not room_code:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "room_code required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                now = int(time.time())
                room = conn.execute("SELECT * FROM rooms WHERE room_code = ?", (room_code,)).fetchone()
                if room is None or room["status"] != "active" or (room["room_type"] or "game") != "game":
                    _record_auth_failure(client_ip)
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Co-op room not found or no longer active"})
                    return
                if room["password_hash"]:
                    if not password or not verify_password(password, room["password_salt"], room["password_hash"]):
                        _record_auth_failure(client_ip)
                        self._send_json(HTTPStatus.FORBIDDEN, {"error": "Invalid room password"})
                        return
                cnt_m = int(conn.execute("SELECT COUNT(*) AS c FROM room_members WHERE room_id = ?", (room["id"],)).fetchone()["c"])
                cnt_g = int(conn.execute("SELECT COUNT(*) AS c FROM room_guests WHERE room_id = ? AND (expires_at = 0 OR expires_at > ?)", (room["id"], now)).fetchone()["c"])
                if (cnt_m + cnt_g) >= int(room["max_members"]):
                    self._send_json(HTTPStatus.CONFLICT, {"error": "Room is full"})
                    return
                # Replace any previous guest row for the same device_id in this room
                conn.execute("DELETE FROM room_guests WHERE room_id = ? AND device_id = ?", (room["id"], device_id))
                vip = allocate_room_virtual_ip(conn, room["id"], room["mesh_subnet"], prefer_first=False)
                gtok = f"ndg_{secrets.token_urlsafe(32)}"
                exp = now + GUEST_SESSION_TTL_SEC
                conn.execute(
                    """
                    INSERT INTO room_guests (
                        room_id, guest_token, guest_name, device_id, device_name, platform,
                        virtual_ip, active, last_seen, joined_at, expires_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
                    """,
                    (room["id"], hash_token(gtok), guest_name, device_id, device_name, platform, vip, now, now, exp),
                )
                conn.execute("UPDATE rooms SET updated_at = ? WHERE id = ?", (now, room["id"]))
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room["id"],)).fetchone()
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "guest_token": gtok,
                        "room": format_room_payload(conn, room, None, device_id, now, viewer_guest_token=gtok),
                    },
                )
            finally:
                conn.close()

    def _handle_guest_get_room(self) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate_guest(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Guest session expired or revoked"})
                    return
                g, room, gtok = auth
                now = int(time.time())
                conn.commit()
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "room": format_room_payload(conn, room, None, g["device_id"], now, viewer_guest_token=gtok),
                    },
                )
            finally:
                conn.close()

    def _handle_guest_leave_room(self) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate_guest(conn)
                if auth is None:
                    self._send_json(HTTPStatus.OK, {"ok": True, "already_left": True})
                    return
                g, room, _ = auth
                now = int(time.time())
                conn.execute("DELETE FROM room_guests WHERE id = ?", (g["id"],))
                new_secret = secrets.token_hex(24)
                if (room["room_type"] or "game") == "collab":
                    # Disconnecting from a collaboration session immediately ends it & revokes collaborator cert!
                    conn.execute(
                        "UPDATE rooms SET status = 'ended', collab_peer_json = '{}', mesh_network_secret = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                        (new_secret, now, room["id"]),
                    )
                    conn.execute("DELETE FROM room_members WHERE room_id = ?", (room["id"],))
                    conn.execute("DELETE FROM room_guests WHERE room_id = ?", (room["id"],))
                else:
                    conn.execute(
                        "UPDATE rooms SET mesh_network_secret = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                        (new_secret, now, room["id"]),
                    )
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "left": True})
            finally:
                conn.close()

    def _handle_collab_create(self, body: dict[str, Any]) -> None:
        # Initiator MUST have a logged-in NodeDeck account!
        ttl_sec = int(body.get("ttl_seconds") or COLLAB_DEFAULT_TTL_SEC)
        ttl_sec = max(120, min(ttl_sec, 4 * 3600))
        note = str(body.get("note") or "").strip()[:48]

        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                if auth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Account sign-in required to initiate collaboration"})
                    return
                user, dev, _ = auth
                now = int(time.time())
                room_id = f"cl-{secrets.token_hex(6)}"
                invite_code = generate_room_code(conn, prefix="C-", length=8)
                mesh_name = f"nd-collab-{secrets.token_hex(5)}"
                mesh_secret = secrets.token_hex(24)
                mesh_subnet = allocate_room_subnet(conn)
                http_port = int(body.get("sunshine_http_port") or dev["sunshine_http_port"] or 47989)
                expires_at = now + ttl_sec
                room_name = note or f"{user['username']} 的远程协作 ({dev['device_name']})"
                # Store streaming port metadata for visibility (ACL on collab host enforces exact Sunshine ports only)
                collab_ports = [{"port": http_port, "protocol": "tcp", "label": "Remote Collaboration"}]

                # End any previous active collab owned by this exact device to keep 1 clean active session
                old_collabs = conn.execute(
                    "SELECT id FROM rooms WHERE room_type = 'collab' AND host_user_id = ? AND host_device_id = ? AND status = 'active'",
                    (user["id"], dev["device_id"]),
                ).fetchall()
                for oc in old_collabs:
                    conn.execute(
                        "UPDATE rooms SET status = 'ended', collab_peer_json = '{}', mesh_network_secret = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                        (secrets.token_hex(24), now, oc["id"]),
                    )
                    conn.execute("DELETE FROM room_members WHERE room_id = ?", (oc["id"],))
                    conn.execute("DELETE FROM room_guests WHERE room_id = ?", (oc["id"],))

                conn.execute(
                    """
                    INSERT INTO rooms (
                        id, room_code, name, game_name, room_type, status, expires_at,
                        owner_user_id, host_user_id, host_device_id,
                        password_salt, password_hash, mesh_network_name, mesh_network_secret,
                        mesh_subnet, exposed_ports_json, collab_peer_json, host_sunshine_http_port,
                        acl_revision, max_members, created_at, updated_at
                    ) VALUES (?, ?, ?, 'Remote Collab', 'collab', 'active', ?, ?, ?, ?, '', '', ?, ?, ?, ?, '{}', ?, 1, 2, ?, ?)
                    """,
                    (
                        room_id, invite_code, room_name, expires_at,
                        user["id"], user["id"], dev["device_id"],
                        mesh_name, mesh_secret, mesh_subnet,
                        json.dumps(collab_ports, ensure_ascii=False), http_port, now, now,
                    ),
                )
                conn.execute(
                    "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                    (user["id"], dev["device_id"]),
                )
                vip = allocate_room_virtual_ip(conn, room_id, mesh_subnet, prefer_first=True)
                conn.execute(
                    """
                    INSERT INTO room_members (
                        room_id, user_id, device_id, device_name, platform, virtual_ip, active, last_seen, joined_at
                    ) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)
                    """,
                    (room_id, user["id"], dev["device_id"], dev["device_name"], dev["platform"], vip, now, now),
                )
                conn.commit()
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                formatted = format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)
                self._send_json(
                    HTTPStatus.CREATED,
                    {
                        "ok": True,
                        "invite_code": invite_code,
                        "share_url": formatted["share_url"],
                        "share_text": formatted["share_text"],
                        "room": formatted,
                    },
                )
            finally:
                conn.close()

    def _handle_collab_inspect(self, invite_code: str) -> None:
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many requests; try again later"})
            return
        with DB_LOCK:
            conn = get_db()
            try:
                now = int(time.time())
                room = conn.execute("SELECT * FROM rooms WHERE room_code = ?", (invite_code,)).fetchone()
                if room is None:
                    _record_auth_failure(client_ip)
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Invite code not found"})
                    return
                owner = conn.execute("SELECT username, display_name FROM users WHERE id = ?", (room["owner_user_id"],)).fetchone()
                inviter = ((owner["display_name"] if owner else "") or "").strip() or (owner["username"] if owner else "")
                host_mem = conn.execute(
                    "SELECT device_name, platform FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                    (room["id"], room["host_user_id"], room["host_device_id"]),
                ).fetchone()
                status = room["status"] or "active"
                exp = int(room["expires_at"] or 0)
                if status == "active" and exp > 0 and now >= exp:
                    status = "expired"
                peer_obj = json.loads(room["collab_peer_json"] or "{}")
                if (room["room_type"] or "game") == "collab" and status == "active" and peer_obj.get("cert_pem"):
                    status = "already_accepted"
                share_url, share_text = build_share_metadata(
                    room["room_type"] or "game",
                    inviter,
                    room["room_code"],
                    room_name=room["name"] or "",
                    game_name=room["game_name"] or "",
                )
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "ok": True,
                        "room_type": room["room_type"] or "game",
                        "invite_code": room["room_code"],
                        "inviter_username": inviter,
                        "room_name": room["name"],
                        "host_device_name": host_mem["device_name"] if host_mem else "",
                        "host_platform": host_mem["platform"] if host_mem else "",
                        "has_password": bool(room["password_hash"]),
                        "status": status,
                        "expires_at": exp,
                        "share_url": share_url,
                        "share_text": share_text,
                    },
                )
            finally:
                conn.close()

    def _handle_collab_accept(self, body: dict[str, Any]) -> None:
        # Works BOTH for logged-in users (Bearer) AND accountless Guests!
        client_ip = self._client_ip()
        if not _check_auth_rate_limit(client_ip):
            self._send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": "Too many failed attempts; try again later"})
            return
        invite_code = str(body.get("invite_code") or body.get("room_code") or "").strip().upper()
        cert_pem = str(body.get("cert_pem") or "").strip()
        unique_id = str(body.get("unique_id") or "").strip()
        guest_name = str(body.get("guest_name") or "").strip()[:32] or "协作者"
        device_id = str(body.get("device_id") or "").strip()[:64] or f"collab-{secrets.token_hex(6)}"
        device_name = str(body.get("device_name") or guest_name).strip()[:64]
        platform = str(body.get("platform") or "desktop").strip()[:24]

        if not invite_code:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invite_code required"})
            return
        if "BEGIN CERTIFICATE" not in cert_pem or "END CERTIFICATE" not in cert_pem or len(cert_pem) > 8192:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Valid client cert_pem required for temporary remote control"})
            return
        if not unique_id or not UNIQUE_ID_RE.match(unique_id):
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Valid client unique_id required"})
            return

        with DB_LOCK:
            conn = get_db()
            try:
                now = int(time.time())
                auth = self._authenticate(conn)
                room = conn.execute("SELECT * FROM rooms WHERE room_code = ?", (invite_code,)).fetchone()
                if room is None or (room["room_type"] or "game") != "collab":
                    _record_auth_failure(client_ip)
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Collaboration invite not found"})
                    return
                if room["status"] != "active" or (int(room["expires_at"] or 0) > 0 and now >= int(room["expires_at"])):
                    self._send_json(HTTPStatus.GONE, {"error": "Collaboration invite has expired or ended"})
                    return
                existing_peer = json.loads(room["collab_peer_json"] or "{}")
                if existing_peer.get("cert_pem"):
                    self._send_json(HTTPStatus.CONFLICT, {"error": "This collaboration invite has already been accepted"})
                    return

                if auth is not None:
                    user, dev, _ = auth
                    if int(user["id"]) == int(room["host_user_id"]) and dev["device_id"] == room["host_device_id"]:
                        self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Cannot accept your own collaboration invite on the same device"})
                        return
                    conn.execute(
                        "UPDATE room_members SET active = 0 WHERE user_id = ? AND device_id = ?",
                        (user["id"], dev["device_id"]),
                    )
                    vip = allocate_room_virtual_ip(conn, room["id"], room["mesh_subnet"], prefer_first=False)
                    conn.execute(
                        """
                        INSERT INTO room_members (
                            room_id, user_id, device_id, device_name, platform, virtual_ip, active, last_seen, joined_at
                        ) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)
                        """,
                        (room["id"], user["id"], dev["device_id"], dev["device_name"], dev["platform"], vip, now, now),
                    )
                    peer_obj = {
                        "username": user["username"],
                        "device_id": dev["device_id"],
                        "device_name": dev["device_name"],
                        "platform": dev["platform"],
                        "virtual_ip": vip,
                        "unique_id": unique_id,
                        "cert_pem": cert_pem + "\n",
                        "is_guest": False,
                        "accepted_at": now,
                    }
                    conn.execute(
                        "UPDATE rooms SET collab_peer_json = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                        (json.dumps(peer_obj, ensure_ascii=False), now, room["id"]),
                    )
                    conn.commit()
                    room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room["id"],)).fetchone()
                    formatted = format_room_payload(conn, room, int(user["id"]), dev["device_id"], now)
                    self._send_json(HTTPStatus.OK, {"ok": True, "guest_token": "", "room": formatted})
                else:
                    vip = allocate_room_virtual_ip(conn, room["id"], room["mesh_subnet"], prefer_first=False)
                    gtok = f"ndc_{secrets.token_urlsafe(32)}"
                    exp = int(room["expires_at"] or (now + COLLAB_DEFAULT_TTL_SEC))
                    conn.execute(
                        """
                        INSERT INTO room_guests (
                            room_id, guest_token, guest_name, device_id, device_name, platform,
                            virtual_ip, client_unique_id, client_cert_pem, active, last_seen, joined_at, expires_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
                        """,
                        (room["id"], hash_token(gtok), guest_name, device_id, device_name, platform, vip, unique_id, cert_pem + "\n", now, now, exp),
                    )
                    peer_obj = {
                        "username": guest_name,
                        "device_id": device_id,
                        "device_name": device_name,
                        "platform": platform,
                        "virtual_ip": vip,
                        "unique_id": unique_id,
                        "cert_pem": cert_pem + "\n",
                        "is_guest": True,
                        "accepted_at": now,
                    }
                    conn.execute(
                        "UPDATE rooms SET collab_peer_json = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                        (json.dumps(peer_obj, ensure_ascii=False), now, room["id"]),
                    )
                    conn.commit()
                    room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room["id"],)).fetchone()
                    formatted = format_room_payload(conn, room, None, device_id, now, viewer_guest_token=gtok)
                    self._send_json(HTTPStatus.OK, {"ok": True, "guest_token": gtok, "room": formatted})
            finally:
                conn.close()

    def _handle_collab_end(self, room_id: str) -> None:
        with DB_LOCK:
            conn = get_db()
            try:
                auth = self._authenticate(conn)
                gauth = None if auth is not None else self._authenticate_guest(conn)
                if auth is None and gauth is None:
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Unauthorized"})
                    return
                room = conn.execute("SELECT * FROM rooms WHERE id = ?", (room_id,)).fetchone()
                if room is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "Collaboration session not found"})
                    return
                allowed = False
                if auth is not None:
                    user, dev, _ = auth
                    if int(room["owner_user_id"]) == int(user["id"]):
                        allowed = True
                    else:
                        mem = conn.execute(
                            "SELECT 1 FROM room_members WHERE room_id = ? AND user_id = ? AND device_id = ?",
                            (room_id, user["id"], dev["device_id"]),
                        ).fetchone()
                        allowed = mem is not None
                elif gauth is not None:
                    g, _, _ = gauth
                    allowed = (g["room_id"] == room_id)
                if not allowed:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Not a participant of this collaboration session"})
                    return
                now = int(time.time())
                # Mark ended, wipe collaborator cert, rotate secret, delete all member & guest rows!
                conn.execute(
                    "UPDATE rooms SET status = 'ended', collab_peer_json = '{}', mesh_network_secret = ?, acl_revision = acl_revision + 1, updated_at = ? WHERE id = ?",
                    (secrets.token_hex(24), now, room_id),
                )
                conn.execute("DELETE FROM room_members WHERE room_id = ?", (room_id,))
                conn.execute("DELETE FROM room_guests WHERE room_id = ?", (room_id,))
                conn.commit()
                self._send_json(HTTPStatus.OK, {"ok": True, "ended": True, "control_revoked": True})
            finally:
                conn.close()


class ControlPlaneHTTPServer(ThreadingHTTPServer):
    request_queue_size = 256
    allow_reuse_address = True
    daemon_threads = True


def main() -> None:
    init_db()
    server = ControlPlaneHTTPServer((BIND_HOST, BIND_PORT), ControlPlaneHandler)
    print(
        f"[nodedeck-control] v{VERSION} listening on http://{BIND_HOST}:{BIND_PORT} "
        f"(db={DB_PATH}, seed={SEED_URI}, invite_enabled={bool(INVITE_CODE)}, backlog={server.request_queue_size})",
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
