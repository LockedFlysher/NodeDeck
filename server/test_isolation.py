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

        # 15. Accountless Guest joins a Co-op Game Room (NO Bearer token!) -> sees Host, Open Ports, Members
        st, gj = req(base, "POST", "/api/v1/rooms/guest-join", {
            "room_code": room_code,
            "password": "mc-secret",
            "guest_name": "无账号小明",
            "device_id": "guest-xiaoming-01",
            "device_name": "XiaoMing-PC",
            "platform": "windows",
        })
        assert st == 200, f"Guest join failed: {st} {gj}"
        gtok = gj["guest_token"]
        assert gtok.startswith("ndg_")
        assert gj["room"]["host"]["username"] == "alice"
        assert gj["room"]["exposed_ports"][0]["port"] == 25565
        assert any(m["is_guest"] and m["username"] == "无账号小明" for m in gj["room"]["members"])

        # 16. Guest CANNOT create rooms, CANNOT access personal /api/v1/state!
        st, _ = req(base, "POST", "/api/v1/rooms", {"name": "Illegal Guest Room"}, token=gtok)
        assert st == 401, f"SECURITY BUG: Guest created a room! {st}"
        st, _ = req(base, "GET", "/api/v1/state", token=gtok)
        assert st == 401, f"SECURITY BUG: Guest accessed /api/v1/state! {st}"
        # Guest CAN poll /api/v1/guest/room with X-NodeDeck-Guest-Token
        r_g = urllib.request.Request(base + "/api/v1/guest/room", headers={"X-NodeDeck-Guest-Token": gtok})
        with urllib.request.urlopen(r_g, timeout=5) as resp:
            g_poll = json.loads(resp.read().decode())
        assert g_poll["ok"] is True and g_poll["room"]["id"] == room_id

        # 17. Host kicks Guest -> room secret rotates AND Guest token immediately invalidated (401)!
        guest_mem = next(m for m in g_poll["room"]["members"] if m["is_guest"])
        sec_before_kick = g_poll["room"]["mesh"]["network_secret"]
        st, gk = req(base, "POST", f"/api/v1/rooms/{room_id}/kick", {"guest_id": guest_mem["guest_id"]}, tok_a1)
        assert st == 200 and gk["secret_rotated"] is True
        assert gk["room"]["mesh"]["network_secret"] != sec_before_kick
        try:
            urllib.request.urlopen(r_g, timeout=5)
            raise AssertionError("Kicked guest token still worked!")
        except urllib.error.HTTPError as e:
            assert e.code == 401

        # 18. Cross-User Remote Collaboration: Initiator MUST have an account (unauthenticated -> 401)
        st, _ = req(base, "POST", "/api/v1/collab/create", {"note": "Unauthorized"})
        assert st == 401, "SECURITY BUG: Unauthenticated user created collab invite!"

        # 19. Logged-in Alice creates Collab Invite -> warm human share text & SVG landing page
        st, cc = req(base, "POST", "/api/v1/collab/create", {"note": "帮我看下报错", "sunshine_http_port": 47989}, tok_a1)
        assert st == 201, f"Collab create failed: {st} {cc}"
        cid = cc["room"]["id"]
        ccode = cc["invite_code"]
        assert ccode.startswith("C-")
        assert "alice" in cc["share_text"] and ccode in cc["share_text"] and cc["share_url"] in cc["share_text"], f"Bad share_text: {cc['share_text']}"
        assert "[nodedeck][" not in cc["share_text"], f"Robotic bracket syntax leaked: {cc['share_text']}"
        assert cc["share_url"].endswith(f"/collab/{ccode}")

        # Browser landing page GET /collab/<ccode> returns 200 HTML with nodedeck://collab?code=...
        with urllib.request.urlopen(base + f"/collab/{ccode}", timeout=5) as resp:
            landing_html = resp.read().decode("utf-8")
            assert resp.status == 200
        assert "alice" in landing_html and ccode in landing_html and "<svg" in landing_html
        assert f"nodedeck://collab?code={ccode}" in landing_html

        # Public inspect endpoint does NOT leak mesh secret
        st, insp = req(base, "GET", f"/api/v1/collab/inspect/{ccode}")
        assert st == 200 and insp["inviter_username"] == "alice" and insp["status"] == "active"
        assert "mesh" not in insp

        # 20. Accountless Guest accepts collab invite -> single-use lock rejects 2nd acceptor (409)
        collab_cert = "-----BEGIN CERTIFICATE-----\nGUEST_COLLAB_CERT\n-----END CERTIFICATE-----"
        st, acc = req(base, "POST", "/api/v1/collab/accept", {
            "invite_code": ccode,
            "guest_name": "远程协助好友",
            "device_id": "guest-helper-01",
            "device_name": "Helper-Mac",
            "platform": "macos",
            "unique_id": "abcd1234ef567890",
            "cert_pem": collab_cert,
        })
        assert st == 200, f"Guest collab accept failed: {st} {acc}"
        c_gtok = acc["guest_token"]
        assert c_gtok.startswith("ndc_")
        assert acc["room"]["room_type"] == "collab"
        assert acc["room"]["host"]["username"] == "alice"
        assert acc["room"]["my_virtual_ip"] != acc["room"]["host"]["virtual_ip"]
        # Second acceptor MUST get 409 Conflict (single-use!)
        st, _ = req(base, "POST", "/api/v1/collab/accept", {
            "invite_code": ccode,
            "guest_name": "Intruder",
            "unique_id": "9999888877776666",
            "cert_pem": collab_cert,
        })
        assert st == 409, f"SECURITY BUG: Single-use collab invite accepted twice! {st}"

        # 21. Initiator Alice's heartbeat receives active_room with ephemeral collab_peer cert
        st, hb_a = req(base, "POST", "/api/v1/devices/heartbeat", {}, tok_a1)
        assert st == 200 and hb_a["active_room"]["id"] == cid
        assert hb_a["active_room"]["collab_peer"]["unique_id"] == "abcd1234ef567890"
        assert "GUEST_COLLAB_CERT" in hb_a["active_room"]["collab_peer"]["cert_pem"]

        # 22. Disconnect ends collab -> Guest token immediately 401, Alice active_room becomes None, invite cannot be reused (410)!
        r_end = urllib.request.Request(
            base + f"/api/v1/collab/{cid}/end",
            data=b"{}", method="POST",
            headers={"X-NodeDeck-Guest-Token": c_gtok, "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(r_end, timeout=5) as resp:
            end_res = json.loads(resp.read().decode())
        assert end_res["ended"] is True and end_res["control_revoked"] is True

        # Guest token dead (401)
        r_g2 = urllib.request.Request(base + "/api/v1/guest/room", headers={"X-NodeDeck-Guest-Token": c_gtok})
        try:
            urllib.request.urlopen(r_g2, timeout=5)
            raise AssertionError("Ended collab guest token still worked!")
        except urllib.error.HTTPError as e:
            assert e.code == 401

        # Alice active_room cleared -> Host daemon tears down collab tunnel & strips ephemeral cert from Sunshine!
        st, hb_a2 = req(base, "POST", "/api/v1/devices/heartbeat", {}, tok_a1)
        assert st == 200 and hb_a2["active_room"] is None

        # Re-accepting ended invite returns 410 Gone
        st, _ = req(base, "POST", "/api/v1/collab/accept", {
            "invite_code": ccode,
            "guest_name": "Retry",
            "unique_id": "abcd1234ef567890",
            "cert_pem": collab_cert,
        })
        assert st == 410, f"Ended collab invite should return 410, got {st}"

        # 23. Account Profile update (display_name + emoji & PNG data URL avatar) visible in /state & /rooms
        st, prof = req(base, "POST", "/api/v1/account/profile", {
            "display_name": "爱丽丝",
            "avatar": "🦊",
        }, tok_a1)
        assert st == 200 and prof["user"]["display_name"] == "爱丽丝" and prof["user"]["avatar"] == "🦊", (st, prof)
        st, state_a = req(base, "GET", "/api/v1/state", None, tok_a1)
        assert st == 200 and state_a["user"]["display_name"] == "爱丽丝" and state_a["user"]["avatar"] == "🦊"
        # Invalid avatar rejected (400)
        st, _ = req(base, "POST", "/api/v1/account/profile", {"display_name": "A", "avatar": "data:image/svg+xml;base64,abc"}, tok_a1)
        assert st == 400

        # 24. Guest Profile update inside a Co-op room visible to Host!
        st, pr_room = req(base, "POST", "/api/v1/rooms", {
            "name": "Voice Room", "game_name": "Minecraft",
            "exposed_ports": [{"port": 25565, "protocol": "tcp", "label": "MC"}], "activate": True
        }, tok_a1)
        assert st in (200, 201), (st, pr_room)
        pr_code = pr_room["room"]["room_code"]
        st, gj_p = req(base, "POST", "/api/v1/rooms/guest-join", {
            "room_code": pr_code, "guest_name": "Guest1", "device_id": "g-prof-1",
            "device_name": "GuestPC", "platform": "windows"
        })
        assert st == 200
        gp_tok = gj_p["guest_token"]
        r_gp = urllib.request.Request(
            base + "/api/v1/guest/profile",
            data=json.dumps({"display_name": "酷炫访客", "avatar": "🎮"}).encode(),
            method="POST",
            headers={"X-NodeDeck-Guest-Token": gp_tok, "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(r_gp, timeout=5) as resp:
            gp_res = json.loads(resp.read().decode())
        assert gp_res["ok"] is True and gp_res["display_name"] == "酷炫访客" and gp_res["avatar"] == "🎮"
        members_after = gp_res["room"]["members"]
        assert any(m["display_name"] == "爱丽丝" and m["avatar"] == "🦊" for m in members_after)
        assert any(m["display_name"] == "酷炫访客" and m["avatar"] == "🎮" and m["is_guest"] for m in members_after)

        # 25. Cloud Device deletion via DELETE /api/v1/devices/<device_id> permanently removes device from cloud!
        st, reg_a2 = req(base, "POST", "/api/v1/auth/login", {
            "username": "alice", "password": "alice-password",
            "device_id": "a-dev-del-me", "device_name": "OldLaptop", "platform": "windows", "role": "client"
        })
        assert st == 200
        st, st_before = req(base, "GET", "/api/v1/state", None, tok_a1)
        assert any(d["device_id"] == "a-dev-del-me" for d in st_before["devices"])
        st, del_res = req(base, "DELETE", "/api/v1/devices/a-dev-del-me", None, tok_a1)
        assert st == 200 and del_res["revoked_device_id"] == "a-dev-del-me", (st, del_res)
        st, st_after = req(base, "GET", "/api/v1/state", None, tok_a1)
        assert not any(d["device_id"] == "a-dev-del-me" for d in st_after["devices"])

        # 26. Security Hardening: SQLite MUST store ONLY SHA-256 hashed bearer & guest tokens (zero plaintext at rest)!
        import sqlite3
        db_conn = sqlite3.connect(str(ctrl.DB_PATH))
        try:
            sess_tokens = [r[0] for r in db_conn.execute("SELECT token FROM sessions").fetchall()]
            guest_tokens = [r[0] for r in db_conn.execute("SELECT guest_token FROM room_guests").fetchall()]
            assert sess_tokens and all(t.startswith("sha256:") for t in sess_tokens), sess_tokens
            assert guest_tokens and all(t.startswith("sha256:") for t in guest_tokens), guest_tokens
            assert tok_a1 not in sess_tokens, "Raw bearer token leaked into SQLite!"
            assert gp_tok not in guest_tokens, "Raw guest token leaked into SQLite!"

            # 27. Device IP deduplication on reinstall:
            # (a) Desktop with same hardware MAC reuses original virtual_ip
            st, d_mac1 = req(base, "POST", "/api/v1/auth/login", {
                "username": "alice", "password": "alice-password",
                "device_id": "win-desk-old", "device_name": "WorkPC", "platform": "windows",
                "mac_addresses": ["AA:BB:CC:DD:EE:01"],
            })
            assert st == 200
            vip_mac1 = d_mac1["device"]["virtual_ip"]
            st, d_mac2 = req(base, "POST", "/api/v1/auth/login", {
                "username": "alice", "password": "alice-password",
                "device_id": "win-desk-reinstalled", "device_name": "WorkPC", "platform": "windows",
                "mac_addresses": ["aa-bb-cc-dd-ee-01"],
            })
            assert st == 200 and d_mac2["device"]["virtual_ip"] == vip_mac1, (vip_mac1, d_mac2["device"])

            # (b) Mobile (iPad) reinstall after stale cutoff reuses original virtual_ip,
            # while a second simultaneously active iPad still gets a distinct IP!
            st, ipad1 = req(base, "POST", "/api/v1/auth/login", {
                "username": "alice", "password": "alice-password",
                "device_id": "ios-ipad-aaa1", "device_name": "iPad", "platform": "ios",
            })
            assert st == 200
            vip_ipad1 = ipad1["device"]["virtual_ip"]
            # Active second iPad right now -> distinct IP
            st, ipad2 = req(base, "POST", "/api/v1/auth/login", {
                "username": "alice", "password": "alice-password",
                "device_id": "ios-ipad-bbb2", "device_name": "iPad", "platform": "ios",
            })
            assert st == 200 and ipad2["device"]["virtual_ip"] != vip_ipad1
            # Age ios-ipad-aaa1 past 120s stale cutoff, then reinstall with new random device_id -> reuses vip_ipad1!
            db_conn.execute(
                "UPDATE devices SET last_seen = last_seen - 600 WHERE device_id = ?",
                ("ios-ipad-aaa1",),
            )
            db_conn.commit()
            st, ipad1_reinstall = req(base, "POST", "/api/v1/auth/login", {
                "username": "alice", "password": "alice-password",
                "device_id": "ios-ipad-ccc3", "device_name": "iPad", "platform": "ios",
            })
            assert st == 200 and ipad1_reinstall["device"]["virtual_ip"] == vip_ipad1, (
                vip_ipad1,
                ipad1_reinstall["device"],
            )
        finally:
            db_conn.close()

        print("ALL MULTI-USER ISOLATION, GUEST CO-OP, EPHEMERAL COLLAB, PROFILE, DELETE, HASHED-TOKEN & IP-DEDUP TESTS PASSED (27/27).")
    finally:
        srv.shutdown()
        TMP_DIR.cleanup()


if __name__ == "__main__":
    main()
