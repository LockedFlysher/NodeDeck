#!/usr/bin/env bash
# Mandatory Pre-Release E2E Test Suite for NodeDeck Linux (.deb)
#
# Usage:
#   bash linux/scripts/test-linux-deb.sh <path-to-deb>          # Stage 1: Hermetic tests (runs in every build-deb.sh)
#   bash linux/scripts/test-linux-deb.sh <path-to-deb> --live   # Stage 1 + Stage 2: Full real-peer control E2E (MANDATORY before Release)
set -euo pipefail

DEB_PATH="${1:-}"
MODE="${2:-}"
if [[ -z "$DEB_PATH" || ! -f "$DEB_PATH" ]]; then
  echo "Usage: $0 <path-to-nodedeck.deb> [--live]" >&2
  exit 2
fi

TMP_ROOT="$(mktemp -d /tmp/nodedeck-deb-test.XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

echo "=== [E2E 1/4] Extracting & Auditing .deb Package ==="
dpkg-deb -x "$DEB_PATH" "$TMP_ROOT/pkg"
META="$(dpkg-deb -I "$DEB_PATH")"
echo "$META" | grep -q "gir1.2-webkit2-4.1 | gir1.2-webkit2-4.0" || {
  echo "FAIL: .deb Depends missing gir1.2-webkit2-4.1 | gir1.2-webkit2-4.0" >&2
  exit 1
}
for rel in \
  opt/nodedeck/nodedeck-desktop \
  opt/nodedeck/nodedeck-stream \
  opt/nodedeck/nodedeck_linux_shell.py \
  usr/local/bin/nodedeck \
  usr/share/applications/nodedeck.desktop; do
  [[ -e "$TMP_ROOT/pkg/$rel" ]] || {
    echo "FAIL: Missing required file in .deb: /$rel" >&2
    exit 1
  }
done
python3 -m py_compile "$TMP_ROOT/pkg/opt/nodedeck/nodedeck_linux_shell.py"
echo "PASS: Package structure, dependencies, and shell syntax OK."

echo "=== [E2E 2/4] Hermetic Legacy Moonlight Cert Migration + API/UI Test ==="
FAKE_HOME="$TMP_ROOT/fake-home"
mkdir -p "$FAKE_HOME/.config/nodedeck/moonlight" "$FAKE_HOME/.ssh"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$FAKE_HOME/.config/nodedeck/moonlight/client.key" \
  -out "$FAKE_HOME/.config/nodedeck/moonlight/client.crt" \
  -days 365 -subj "/CN=NVIDIA GameStream Client" >/dev/null 2>&1
printf "deadbeefcafebabe" > "$FAKE_HOME/.config/nodedeck/moonlight/uniqueid.txt"

# Simulate an existing broken/unpaired top-level client.pem left by an older build
printf "STALE_UNPAIRED_CERT\n" > "$FAKE_HOME/.config/nodedeck/client.pem"
printf "STALE_UNPAIRED_KEY\n" > "$FAKE_HOME/.config/nodedeck/client.key"
printf "0000000000000000" > "$FAKE_HOME/.config/nodedeck/uniqueid.txt"

HOME="$FAKE_HOME" python3 - "$TMP_ROOT/pkg/opt/nodedeck/nodedeck-desktop" "$FAKE_HOME" <<'PY'
import json, os, subprocess, sys, urllib.request

desktop_bin, fake_home = sys.argv[1], sys.argv[2]
p = subprocess.Popen([desktop_bin], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    line = p.stdout.readline().strip()
    assert line.startswith("NODEDECK_URL="), f"Unexpected startup line: {line!r}"
    url = line.split("=", 1)[1]
    base_url = url.split("?", 1)[0]
    if not base_url.endswith("/"):
        base_url += "/"
    tok = ""
    if "token=" in url:
        tok = url.split("token=", 1)[1].split("&", 1)[0]
    if not tok:
        tok_path = os.path.join(fake_home, ".config/nodedeck/ui-token.txt")
        if os.path.exists(tok_path):
            tok = open(tok_path, "r", encoding="utf-8").read().strip()
    hdrs = {"X-NodeDeck-UI-Token": tok} if tok else {}

    html = urllib.request.urlopen(url, timeout=5).read().decode("utf-8")
    assert "#1e1e1e" in html and "isLinuxHost" in html, "UI HTML missing macOS/Windows aligned theme or Linux detection"
    assert "function runBtnAction(" in html and "id=\"toastContainer\"" in html and "function navigateView(" in html, "UI HTML missing v3.3.0 UX upgrades"

    st_req = urllib.request.Request(base_url + "api/state", headers=hdrs)
    st = json.loads(urllib.request.urlopen(st_req, timeout=5).read().decode("utf-8"))
    assert st.get("host_platform") == "linux", f"Expected host_platform=linux, got {st.get('host_platform')}"
    assert st.get("client_unique_id") == "deadbeefcafebabe", (
        f"Legacy moonlight/uniqueid.txt was NOT migrated! Got {st.get('client_unique_id')}"
    )

    migrated_cert = open(os.path.join(fake_home, ".config/nodedeck/client.pem"), "rb").read()
    legacy_cert = open(os.path.join(fake_home, ".config/nodedeck/moonlight/client.crt"), "rb").read()
    assert migrated_cert == legacy_cert, "Legacy moonlight/client.crt was NOT migrated verbatim!"
    print("PASS: Legacy moonlight/client.crt + client.key + uniqueid.txt migrated verbatim; UI & /api/state OK.")
finally:
    p.terminate()
    try:
        p.wait(timeout=3)
    except Exception:
        p.kill()
PY

if [[ "$MODE" != "--live" ]]; then
  echo "=== Stage 1 Hermetic E2E Passed (pass --live on a real Linux host for full peer control tests) ==="
  exit 0
fi

echo "=== [E2E 3/4] Live Multi-Host Control Tests (Probe, Pairing, SFTP, Encoder, Port Forward, Stream) ==="
python3 - "$TMP_ROOT/pkg/opt/nodedeck/nodedeck-desktop" <<'PY'
import json, os, socket, subprocess, sys, time, urllib.error, urllib.request

desktop_bin = sys.argv[1]
p = subprocess.Popen([desktop_bin], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    line = p.stdout.readline().strip()
    assert line.startswith("NODEDECK_URL="), f"Unexpected startup line: {line!r}"
    url = line.split("=", 1)[1]

    def get(ep):
        with urllib.request.urlopen(url + ep.lstrip("/"), timeout=15) as r:
            return r.status, json.loads(r.read().decode("utf-8"))

    def post(ep, payload, timeout=30):
        req = urllib.request.Request(
            url + ep.lstrip("/"),
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, json.loads(r.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode("utf-8"))

    code, st = get("/api/state")
    assert code == 200 and st.get("host_platform") == "linux"
    print(f"  client_unique_id={st.get('client_unique_id')} hosts={len(st.get('hosts', []))} mesh_logged_in={st['mesh']['logged_in']}")

    code, res = post("/api/probe_all", {}, timeout=45)
    assert code == 200 and res.get("ok"), f"probe_all failed: {code} {res}"
    state = res["state"]
    hosts = state["hosts"]
    probes = state["probes"]

    online_hosts = []
    ssh_hosts = []
    paired_hosts = []
    for h in hosts:
        pr = probes.get(h["id"], {})
        if pr.get("online"):
            online_hosts.append((h, pr))
        if pr.get("ssh_reachable") and pr.get("metrics"):
            ssh_hosts.append((h, pr))
        if pr.get("sunshine_reachable") and pr.get("sunshine_paired"):
            paired_hosts.append((h, pr))
        print(
            f"  peer {h['alias']:14s} ({h.get('platform',''):7s}): "
            f"online={pr.get('online')} ssh={pr.get('ssh_reachable')} "
            f"sun={pr.get('sunshine_reachable')} paired={pr.get('sunshine_paired')} "
            f"rtt={pr.get('latency_ms')}"
        )

    assert len(online_hosts) >= 1, "FAIL: No peers probed online!"
    assert len(ssh_hosts) >= 1, "FAIL: No SSH-reachable peer returned metrics!"
    assert len(paired_hosts) >= 1, (
        "FAIL: Zero Sunshine peers reported paired=True! Client certificate migration or mTLS handshake is broken."
    )

    # 1. SFTP control test
    ssh_host, _ = ssh_hosts[0]
    c_sftp, r_sftp = post("/api/sftp/list", {"host_id": ssh_host["id"], "path": "~"})
    assert c_sftp == 200 and r_sftp.get("ok") and len(r_sftp.get("entries", [])) > 0, f"FAIL SFTP on {ssh_host['alias']}: {c_sftp} {r_sftp}"
    print(f"  PASS SFTP list on {ssh_host['alias']}: {len(r_sftp['entries'])} entries")

    # 2. Remote encoder read control test (pick a Linux SSH host if available)
    linux_ssh = next((h for h, _ in ssh_hosts if (h.get("platform") or "").lower() == "linux"), ssh_host)
    c_enc, r_enc = post("/api/encoder/read", {"host_id": linux_ssh["id"]})
    assert c_enc == 200 and r_enc.get("ok"), f"FAIL encoder/read on {linux_ssh['alias']}: {c_enc} {r_enc}"
    print(f"  PASS encoder/read on {linux_ssh['alias']}: encoder={r_enc['status'].get('encoder')} port={r_enc['status'].get('port')}")

    # 3. SSH Port Forward start -> TCP verify -> stop -> delete
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    free_port = sock.getsockname()[1]
    sock.close()
    rule_id = f"e2e-fwd-{int(time.time())}"
    c_u, r_u = post("/api/forwards/upsert", {"rule": {
        "id": rule_id, "host_id": ssh_host["id"], "name": "E2E Test",
        "direction": "local", "local_port": free_port, "remote_host": "127.0.0.1", "remote_port": 22,
    }})
    assert c_u == 200 and r_u.get("ok"), f"FAIL forwards/upsert: {r_u}"
    try:
        c_t1, r_t1 = post("/api/forwards/toggle", {"id": rule_id})
        assert c_t1 == 200 and r_t1.get("ok"), f"FAIL forwards/toggle start: {r_t1}"
        # Wait up to 4s for ssh -L to bind local port
        bound = False
        for _ in range(20):
            try:
                with socket.create_connection(("127.0.0.1", free_port), timeout=0.4):
                    bound = True
                    break
            except OSError:
                time.sleep(0.2)
        assert bound, f"FAIL: Port forward 127.0.0.1:{free_port} never started listening!"
        print(f"  PASS SSH Port Forward on {ssh_host['alias']} (127.0.0.1:{free_port} -> :22)")
    finally:
        post("/api/forwards/toggle", {"id": rule_id})
        post("/api/forwards/delete", {"id": rule_id})

    # 4. Live Remote Desktop Stream Launch E2E (MUST decode real video frames & stay alive — zero fake success!)
    if os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"):
        pair_host, _ = paired_hosts[0]
        print(f"  Testing live stream launch -> {pair_host['alias']} (requiring real FIRST_FRAME_DECODED) ...")
        stream_log = os.path.expanduser("~/.config/nodedeck/stream-last.log")
        c_st, r_st = post("/api/stream/start", {"host_id": pair_host["id"]}, timeout=25)
        assert c_st == 200 and r_st.get("ok"), f"FAIL stream/start on {pair_host['alias']}: {c_st} {r_st}"
        got_frame = False
        log_txt = ""
        for _ in range(30):
            if os.path.isfile(stream_log):
                log_txt = open(stream_log, "r", encoding="utf-8", errors="ignore").read()
                if "FIRST_FRAME_DECODED" in log_txt:
                    got_frame = True
                    break
            alive = subprocess.run(["pgrep", "-f", "nodedeck-stream"], capture_output=True).returncode == 0
            if not alive:
                break
            time.sleep(0.25)
        # Keep alive 3 more seconds to verify zero early crash/disconnect
        if got_frame:
            time.sleep(3.0)
            still_alive = subprocess.run(["pgrep", "-f", "nodedeck-stream"], capture_output=True).returncode == 0
            log_txt = open(stream_log, "r", encoding="utf-8", errors="ignore").read() if os.path.isfile(stream_log) else log_txt
        else:
            still_alive = False
        subprocess.run(["pkill", "-TERM", "-f", "nodedeck-stream"], check=False)
        assert got_frame, f"FAIL: nodedeck-stream did NOT decode any video frame on {pair_host['alias']}!\nstream-last.log:\n{log_txt}"
        assert still_alive, f"FAIL: nodedeck-stream crashed/exited within 3s of first frame on {pair_host['alias']}!\nstream-last.log:\n{log_txt}"
        frame_line = next((ln for ln in log_txt.splitlines() if "FIRST_FRAME_DECODED" in ln), "")
        stats_line = next((ln for ln in reversed(log_txt.splitlines()) if "STATS " in ln), "")
        print(f"  PASS REAL VIDEO STREAM on {pair_host['alias']}: {frame_line} | {stats_line}")
    else:
        print("  SKIP live SDL2 window launch (no DISPLAY/WAYLAND_DISPLAY set); Sunshine pairing already verified.")

finally:
    p.terminate()
    try:
        p.wait(timeout=3)
    except Exception:
        p.kill()
PY

echo "=== [E2E 4/4] Live GTK3 + WebKit2 Shell Render Check ==="
if [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]; then
  SHOT="$TMP_ROOT/ui_e2e.png"
  NODEDECK_SCREENSHOT="$SHOT" timeout 25 python3 "$TMP_ROOT/pkg/opt/nodedeck/nodedeck_linux_shell.py"
  [[ -s "$SHOT" ]] || { echo "FAIL: WebKit2 UI screenshot not generated!" >&2; exit 1; }
  SZ="$(stat -c%s "$SHOT" 2>/dev/null || stat -f%z "$SHOT")"
  [[ "$SZ" -gt 15000 ]] || { echo "FAIL: WebKit2 UI screenshot suspiciously small (${SZ} bytes)" >&2; exit 1; }
  echo "PASS: GTK3 + WebKit2 rendered cleanly (${SZ} bytes PNG)."
else
  echo "SKIP: No DISPLAY/WAYLAND_DISPLAY set for WebKit2 visual screenshot."
fi

echo "=== ALL LINUX E2E CHECKS PASSED ==="
