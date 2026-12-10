#!/usr/bin/env python3
"""Automated multi-user device isolation & authentication security test suite for NodeDeck Control Plane."""

from __future__ import annotations

import json
import os
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

os.environ["NODEDECK_INVITE_CODE"] = "test-invite-secret"
TMP_DIR = tempfile.TemporaryDirectory(prefix="nodedeck-ctrl-test-")
os.environ["NODEDECK_DB_PATH"] = str(Path(TMP_DIR.name) / "control.db")

import nodedeck_control as ctrl  # noqa: E402


def req(base: str, method: str, path: str, body=None, token: str | None = None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    r = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode("utf-8"))


def main():
    ctrl.init_db()
    srv = ThreadingHTTPServer(("127.0.0.1", 0), ctrl.ControlPlaneHandler)
    port = srv.server_address[1]
    base = f"http://127.0.0.1:{port}"
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        # 1. Register two distinct users (alice & bob)
        st, a1 = req(base, "POST", "/api/v1/auth/register", {
            "username": "alice", "password": "alice-password", "invite_code": "test-invite-secret",
            "device_id": "dev-shared-id", "device_name": "alice-workstation", "platform": "linux", "role": "both",
        })
        assert st == 201, f"alice register failed: {st} {a1}"
        st, b1 = req(base, "POST", "/api/v1/auth/register", {
            "username": "bob", "password": "bob-password", "invite_code": "test-invite-secret",
            "device_id": "dev-shared-id", "device_name": "bob-workstation", "platform": "linux", "role": "both",
        })
        assert st == 201, f"bob register failed: {st} {b1}"

        # 2. Verify cryptographic EasyTier mesh isolation (distinct network_name + network_secret)
        assert a1["mesh"]["network_name"] != b1["mesh"]["network_name"], "Users must have distinct mesh network names!"
        assert a1["mesh"]["network_secret"] != b1["mesh"]["network_secret"], "Users must have distinct mesh secrets!"

        tok_a1 = a1["token"]
        tok_b1 = b1["token"]

        # 3. Register second device for Alice
        st, a2 = req(base, "POST", "/api/v1/auth/login", {
            "username": "alice", "password": "alice-password",
            "device_id": "alice-mac", "device_name": "alice-mac", "platform": "macos", "role": "both",
        })
        assert st == 200
        tok_a2 = a2["token"]

        # 4. Register certs & SSH keys for both Alice and Bob
        fake_cert_a = "-----BEGIN CERTIFICATE-----\nALICE_CERT_DATA\n-----END CERTIFICATE-----"
        fake_cert_b = "-----BEGIN CERTIFICATE-----\nBOB_CERT_DATA\n-----END CERTIFICATE-----"
        st, _ = req(base, "POST", "/api/v1/certs/register", {"unique_id": "aaaa1111bbbb2222", "cert_pem": fake_cert_a}, tok_a1)
        assert st == 200
        st, _ = req(base, "POST", "/api/v1/certs/register", {"unique_id": "cccc3333dddd4444", "cert_pem": fake_cert_b}, tok_b1)
        assert st == 200
        st, _ = req(base, "POST", "/api/v1/ssh-keys/register", {"public_key": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAliceKey alice@host"}, tok_a1)
        assert st == 200
        st, _ = req(base, "POST", "/api/v1/ssh-keys/register", {"public_key": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBobKey bob@host"}, tok_b1)
        assert st == 200

        # 5. Cross-user state isolation: Alice must NEVER see Bob's devices, certs, or SSH keys (and vice versa)
        st, state_a = req(base, "GET", "/api/v1/state", token=tok_a1)
        assert st == 200
        assert all(d["device_name"] != "bob-workstation" for d in state_a["devices"]), "LEAK: Alice saw Bob's device!"
        assert all("BOB_CERT_DATA" not in c["cert_pem"] for c in state_a["client_certs"]), "LEAK: Alice saw Bob's cert!"
        assert all("BobKey" not in k["public_key"] for k in state_a["ssh_public_keys"]), "LEAK: Alice saw Bob's SSH key!"

        st, state_b = req(base, "GET", "/api/v1/state", token=tok_b1)
        assert st == 200
        assert len(state_b["devices"]) == 1 and state_b["devices"][0]["device_name"] == "bob-workstation"
        assert len(state_b["client_certs"]) == 1 and "BOB_CERT_DATA" in state_b["client_certs"][0]["cert_pem"]
        assert len(state_b["ssh_public_keys"]) == 1 and "BobKey" in state_b["ssh_public_keys"][0]["public_key"]

        # 6. Cross-user device activation & command isolation
        st, act = req(base, "POST", "/api/v1/devices/activate", {"target_name": "bob-workstation"}, tok_a1)
        assert st == 404, f"SECURITY BUG: Alice activated Bob's device! {st} {act}"

        st, act_ok = req(base, "POST", "/api/v1/devices/activate", {"target_device_id": "alice-mac"}, tok_a1)
        assert st == 200
        cmd_id = act_ok["command_id"]

        # Bob must NOT be able to read or ack Alice's command
        st, _ = req(base, "GET", f"/api/v1/commands/{cmd_id}", token=tok_b1)
        assert st == 404, f"SECURITY BUG: Bob read Alice's command {cmd_id}!"
        st, _ = req(base, "POST", f"/api/v1/commands/{cmd_id}/ack", {"status": "done"}, tok_b1)
        assert st == 404, f"SECURITY BUG: Bob acked Alice's command {cmd_id}!"
        # Even Alice's OTHER device (a1) must NOT ack a command targeted at alice-mac (a2)
        st, _ = req(base, "POST", f"/api/v1/commands/{cmd_id}/ack", {"status": "done"}, tok_a1)
        assert st == 404, "SECURITY BUG: Wrong device acked another device's command!"
        # Target device alice-mac CAN ack it
        st, _ = req(base, "POST", f"/api/v1/commands/{cmd_id}/ack", {"status": "done"}, tok_a2)
        assert st == 200

        # 7. Heartbeat device_id spoofing check + MAC address persistence/normalization
        st, hb = req(base, "POST", "/api/v1/devices/heartbeat", {
            "device_id": "alice-mac",
            "device_name": "spoof-attempt",
            "mac_addresses": ["aa-bb-cc-dd-ee-01", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "AA:BB:CC:DD:EE:01"],
        }, tok_a1)
        assert st == 200 and hb["device"]["device_id"] == "dev-shared-id"
        assert hb["device"]["mac_addresses"] == ["AA:BB:CC:DD:EE:01"], f"Bad MAC normalization: {hb['device']}"
        # Empty mac_addresses in subsequent heartbeat must preserve existing stored MACs
        st, hb2 = req(base, "POST", "/api/v1/devices/heartbeat", {"device_name": "alice-workstation", "mac_addresses": []}, tok_a1)
        assert st == 200 and hb2["device"]["mac_addresses"] == ["AA:BB:CC:DD:EE:01"], "Stored MACs must not be wiped by empty list!"

        # 8. Cross-user revoke blocked; same-user revoke invalidates target token + certs + SSH keys
        st, _ = req(base, "POST", "/api/v1/devices/revoke", {"device_id": "alice-mac"}, tok_b1)
        assert st == 404, "SECURITY BUG: Bob revoked Alice's device!"
        st, _ = req(base, "POST", "/api/v1/devices/revoke", {"device_id": "alice-mac"}, tok_a1)
        assert st == 200
        st, _ = req(base, "GET", "/api/v1/state", token=tok_a2)
        assert st == 401, "Revoked device token must be immediately invalidated!"

        # 9. Cross-user Co-op Rooms: forbidden admin ports rejected, valid game room created with password
        st, bad_room = req(base, "POST", "/api/v1/rooms", {
            "name": "Bad Room",
            "game_name": "Custom",
            "exposed_ports": [{"port": 22, "protocol": "tcp", "label": "SSH"}],
        }, tok_a1)
        assert st == 400, f"SECURITY BUG: SSH port 22 allowed in room! {st} {bad_room}"
        for forbidden_port in (445, 3389, 47989, 48025):
            st, _ = req(base, "POST", "/api/v1/rooms", {
                "name": "Bad Room",
                "exposed_ports": [{"port": forbidden_port, "protocol": "tcp", "label": "x"}],
            }, tok_a1)
            assert st == 400, f"SECURITY BUG: Forbidden port {forbidden_port} allowed!"

        st, created = req(base, "POST", "/api/v1/rooms", {
            "name": "MC 1.21 开黑房",
            "game_name": "Minecraft",
            "password": "mc-secret",
            "exposed_ports": [{"port": 25565, "protocol": "tcp", "label": "Minecraft"}],
        }, tok_a1)
        assert st == 201, f"Create room failed: {st} {created}"
        room = created["room"]
        room_id = room["id"]
        room_code = room["room_code"]
        orig_secret = room["mesh"]["network_secret"]
        assert room["is_host"] is True and room["my_role"] == "host"
        assert room["host"]["username"] == "alice"
        assert room["my_virtual_ip"].startswith("10.100.")
        assert room["exposed_ports"][0]["port"] == 25565
        assert room["exposed_ports"][0]["connect_address"] == f"{room['host']['virtual_ip']}:25565"

        # 10. Non-member cannot view room; wrong room password rejected
        st, _ = req(base, "GET", f"/api/v1/rooms/{room_id}", token=tok_b1)
        assert st == 403, f"Non-member accessed room: {st}"
        st, _ = req(base, "POST", "/api/v1/rooms/join", {"room_code": room_code, "password": "wrong"}, tok_b1)
        assert st == 403, f"Wrong room password accepted: {st}"

        # 11. Bob joins cross-user room -> mutual member visibility, Host & open ports visible, personal devices STILL isolated!
        st, joined = req(base, "POST", "/api/v1/rooms/join", {"room_code": room_code, "password": "mc-secret"}, tok_b1)
        assert st == 200, f"Bob join failed: {st} {joined}"
        b_room = joined["room"]
        assert b_room["my_role"] == "member" and b_room["is_host"] is False
        assert b_room["host"]["username"] == "alice"
        assert b_room["exposed_ports"][0]["connect_address"] == f"{room['host']['virtual_ip']}:25565"
        assert {m["username"] for m in b_room["members"]} == {"alice", "bob"}
        assert b_room["my_virtual_ip"] != room["my_virtual_ip"]
        # Heartbeat returns active_room for both without leaking personal devices/certs/ssh keys
        st, st_b = req(base, "POST", "/api/v1/devices/heartbeat", {}, tok_b1)
        assert st == 200 and st_b["active_room"]["id"] == room_id
        assert all(d["device_name"] != "alice-workstation" for d in st_b["devices"])
        assert all("ALICE_CERT_DATA" not in c["cert_pem"] for c in st_b["client_certs"])

        # 12. Role enforcement: Bob (member) cannot edit ports or kick; Alice (Host) adds voice port -> acl_revision bumps
        st, _ = req(base, "POST", f"/api/v1/rooms/{room_id}/ports", {
            "exposed_ports": [{"port": 25565, "protocol": "tcp", "label": "MC"}]
        }, tok_b1)
        assert st == 403, "Non-host modified ports!"
        st, upd = req(base, "POST", f"/api/v1/rooms/{room_id}/ports", {
            "exposed_ports": [
                {"port": 25565, "protocol": "tcp", "label": "Minecraft"},
                {"port": 24454, "protocol": "udp", "label": "Voice"},
            ]
        }, tok_a1)
        assert st == 200 and upd["room"]["acl_revision"] == 2 and len(upd["room"]["exposed_ports"]) == 2

        # 13. Transfer Host Alice -> Bob -> Host IP in connect_address updates to Bob's IP!
        bob_member = next(m for m in upd["room"]["members"] if m["username"] == "bob")
        st, xfer = req(base, "POST", f"/api/v1/rooms/{room_id}/transfer-host", {
            "user_id": bob_member["user_id"], "device_id": bob_member["device_id"],
        }, tok_a1)
        assert st == 200 and xfer["room"]["host"]["username"] == "bob"
        assert xfer["room"]["exposed_ports"][0]["connect_address"] == f"{bob_member['virtual_ip']}:25565"

        # 14. Owner kicks Bob -> secret rotates, Bob's active_room becomes None, Bob loses API access
        st, kicked = req(base, "POST", f"/api/v1/rooms/{room_id}/kick", {
            "user_id": bob_member["user_id"], "device_id": bob_member["device_id"],
        }, tok_a1)
        assert st == 200 and kicked["secret_rotated"] is True
        assert kicked["room"]["mesh"]["network_secret"] != orig_secret, "Room secret MUST rotate on kick!"
        assert kicked["room"]["host"]["username"] == "alice", "Host must fall back to owner when host is kicked"
        st, st_b_after = req(base, "GET", "/api/v1/state", token=tok_b1)
        assert st == 200 and st_b_after["active_room"] is None
        st, _ = req(base, "GET", f"/api/v1/rooms/{room_id}", token=tok_b1)
        assert st == 403

        print("ALL MULTI-USER DEVICE ISOLATION & CO-OP ROOM SECURITY TESTS PASSED (14/14).")
    finally:
        srv.shutdown()
        TMP_DIR.cleanup()


if __name__ == "__main__":
    main()
