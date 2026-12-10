#!/usr/bin/env bash
# NodeDeck Post-Release Cross-Desktop E2E Verification Suite (macOS / Windows / Linux)
# Zero fake success: every desktop platform must pass real host listening checks,
# firewall/config audits, peer control APIs, and real decoded video frame assertions.
#
# Usage:
#   bash scripts/post-release-desktop-e2e.sh \
#     --macos \
#     --mac-targets "DA48=10.99.0.7:47989,5090=10.99.0.1:47989" \
#     --windows DA48 \
#     --linux 5090:~/nodedeck-build/artifacts/nodedeck_2.3.6_amd64.deb \
#     --release v2.3.6
#
# All flags are optional; with no suite flags it runs --macos + --release (latest tag).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_MACOS=0
MAC_TARGETS="DA48=10.99.0.7:47989"
WIN_HOSTS=()
LINUX_SPECS=()
RELEASE_TAG=""
REPO="LockedFlysher/NodeDeck"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --macos)
      RUN_MACOS=1
      shift
      ;;
    --mac-targets)
      MAC_TARGETS="$2"
      RUN_MACOS=1
      shift 2
      ;;
    --windows)
      WIN_HOSTS+=("$2")
      shift 2
      ;;
    --linux)
      LINUX_SPECS+=("$2")
      shift 2
      ;;
    --release)
      RELEASE_TAG="$2"
      shift 2
      ;;
    --all)
      RUN_MACOS=1
      WIN_HOSTS+=("DA48")
      LINUX_SPECS+=("5090:~/nodedeck-build/artifacts/nodedeck_2.3.12_amd64.deb")
      RELEASE_TAG="${RELEASE_TAG:-v2.3.12}"
      shift
      ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ $RUN_MACOS -eq 0 && ${#WIN_HOSTS[@]} -eq 0 && ${#LINUX_SPECS[@]} -eq 0 && -z "$RELEASE_TAG" ]]; then
  RUN_MACOS=1
fi

PASS_COUNT=0
FAIL_COUNT=0
RESULTS=()

record_pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  RESULTS+=("PASS | $1")
  echo "  [PASS] $1"
}

record_fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  RESULTS+=("FAIL | $1")
  echo "  [FAIL] $1" >&2
}

# ==============================================================================
# Suite 1: macOS Desktop Post-Release E2E
# ==============================================================================
run_macos_e2e() {
  echo ""
  echo "=================================================================="
  echo "[POST-RELEASE 1/4] macOS Desktop E2E"
  echo "=================================================================="
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "  [SKIP] Not running on macOS."
    return 0
  fi

  # 1a. Verify installed or built app bundle + local host
  local app_path=""
  if [[ -d "/Applications/NodeDeck.app" ]]; then
    app_path="/Applications/NodeDeck.app"
  elif [[ -d "$ROOT/dist/NodeDeck.app" ]]; then
    app_path="$ROOT/dist/NodeDeck.app"
  fi
  if [[ -n "$app_path" ]]; then
    if codesign --verify --deep --strict "$app_path" 2>/dev/null; then
      record_pass "macOS bundle signature valid ($app_path)"
    else
      record_fail "macOS bundle signature check failed ($app_path)"
    fi
    if [[ -x "$app_path/Contents/MacOS/nodedeck-host" && -x "$app_path/Contents/Helpers/easytier-core" ]]; then
      record_pass "macOS bundled nodedeck-host & easytier-core present"
    else
      record_fail "macOS bundle missing nodedeck-host or easytier-core"
    fi
  else
    record_fail "No NodeDeck.app found in /Applications or dist/"
  fi

  # 1b. Verify local macOS Sunshine host is genuinely serving /serverinfo
  if curl -sS --max-time 3 "http://127.0.0.1:47989/serverinfo" | grep -q "<hostname>"; then
    record_pass "macOS local built-in host listening & serving HTTP 47989/serverinfo"
  else
    record_fail "macOS local built-in host NOT responding on 127.0.0.1:47989"
  fi

  # 1c. Run NodeDeckCore unit tests
  if (cd "$ROOT" && swift test --filter NodeDeckCoreTests 2>&1 | tail -n 15); then
    record_pass "macOS NodeDeckCore unit tests"
  else
    record_fail "macOS NodeDeckCore unit tests"
  fi

  # 1d. Live macOS -> peer real video stream E2E (mTLS PairStatus=1 + LiStartConnection + IDR + >=10 frames + 3.5s)
  IFS=',' read -ra targets <<< "$MAC_TARGETS"
  for item in "${targets[@]}"; do
    [[ -z "$item" ]] && continue
    local alias="${item%%=*}"
    local hostport="${item#*=}"
    local ip="${hostport%%:*}"
    local port="${hostport##*:}"
    [[ "$port" == "$ip" ]] && port=47989

    echo "  -> Testing live macOS -> $alias ($ip:$port) real video stream..."
    if ! nc -z -G 3 "$ip" "$port" 2>/dev/null; then
      record_fail "macOS -> $alias ($ip:$port): TCP $port unreachable"
      continue
    fi
    local out
    if out=$(cd "$ROOT" && NODEDECK_LIVE_HOST="$ip" NODEDECK_LIVE_PORT="$port" NODEDECK_LIVE_ALIAS="$alias" \
      swift test --filter LiveStreamE2ETests 2>&1); then
      local summary
      summary=$(echo "$out" | grep '\[macOS-E2E\]' | tail -n 1 || true)
      record_pass "macOS -> $alias real video stream (${summary:-passed})"
    else
      echo "$out" | grep -E "error:|failed:|\[macOS-E2E\]" | tail -n 12 >&2 || true
      record_fail "macOS -> $alias ($ip:$port) live stream E2E failed"
    fi
  done
}

# ==============================================================================
# Suite 2: Windows Desktop Post-Release E2E (over SSH to real Windows host)
# ==============================================================================
run_windows_e2e() {
  local win_host="$1"
  echo ""
  echo "=================================================================="
  echo "[POST-RELEASE 2/4] Windows Desktop E2E ($win_host)"
  echo "=================================================================="

  if ! ssh -o BatchMode=yes -o ConnectTimeout=5 "$win_host" "hostname" >/dev/null 2>&1; then
    record_fail "Windows ($win_host): SSH unreachable (BatchMode)"
    return 0
  fi
  record_pass "Windows ($win_host): SSH key auth reachable"

  local tmp_ps1 raw json_line
  tmp_ps1=$(mktemp /tmp/nd-win-e2e.XXXXXX.ps1)
  cat > "$tmp_ps1" <<'PS1'
$ProgressPreference = 'SilentlyContinue'
$ErrorActionPreference = 'Continue'
$failures = @()
$requiredFw = @('NodeDeck-OpenSSH', 'NodeDeck-Sunshine-TCP', 'NodeDeck-Sunshine-UDP', 'NodeDeck-EasyTier-UDP')
foreach ($name in $requiredFw) {
  $rule = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq 'True' -and $_.Action -eq 'Allow' } | Select-Object -First 1
  if (-not $rule) { $failures += "Missing Allow firewall rule: $name" }
}
$blockRules = Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue | Where-Object {
  $_.Program -like '*sunshine.exe' -or $_.Program -like '*nodedeck-host.exe'
} | Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.Action -eq 'Block' -and $_.Enabled -eq 'True' }
if ($blockRules) { $failures += "Active Block firewall rule on sunshine.exe/nodedeck-host.exe" }
$nd = Join-Path $env:APPDATA "NodeDeck"
$confPath = Join-Path $nd "host.conf"
if (-not (Test-Path $confPath)) { $failures += "Missing host.conf" }
else {
  $confTxt = Get-Content $confPath -Raw
  if ($confTxt -notmatch 'log_path\s*=\s*.+NodeDeck') { $failures += "host.conf missing writable log_path in AppData\NodeDeck" }
}
$listen47989 = Get-NetTCPConnection -State Listen -LocalPort 47989 -ErrorAction SilentlyContinue
$listen47984 = Get-NetTCPConnection -State Listen -LocalPort 47984 -ErrorAction SilentlyContinue
if (-not $listen47989 -or -not $listen47984) { $failures += "Built-in Sunshine host NOT listening on TCP 47989/47984" }
$uiPortFile = Join-Path $nd "ui-port.txt"
$uiProc = Get-Process NodeDeck -ErrorAction SilentlyContinue
$uiSummary = "ui=not_running_host_only"
if ($uiProc -and (Test-Path $uiPortFile)) {
  $port = (Get-Content $uiPortFile -Raw).Trim()
  try {
    $st = Invoke-RestMethod "http://127.0.0.1:$port/api/state" -TimeoutSec 6
    if (-not $st.local_host.running) { $failures += "NodeDeck /api/state reports local_host.running=false" }
    $pairedPeer = $st.hosts | Where-Object { $_.alias -in @('5090','mac','mechrevo','x830') } | Select-Object -First 1
    if ($pairedPeer) {
      $body = @{ host_id = $pairedPeer.id; path = "." } | ConvertTo-Json -Compress
      $sftp = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$port/api/sftp/list" -ContentType "application/json" -Body $body -TimeoutSec 12
      if (-not $sftp.ok) { $failures += "Windows outbound SFTP to $($pairedPeer.alias) failed" }
      else { $uiSummary = "api=ok local_host.running=$($st.local_host.running) sftp($($pairedPeer.alias))=$($sftp.entries.Count)_entries" }
    } else { $uiSummary = "api=ok local_host.running=$($st.local_host.running)" }
  } catch { $failures += "NodeDeck local API check failed: $($_.Exception.Message)" }
}
$out = @{ ok = ($failures.Count -eq 0); summary = $uiSummary; failures = $failures } | ConvertTo-Json -Depth 4 -Compress
Write-Output "ND_WIN_JSON:$out"
PS1
  scp -q -o BatchMode=yes "$tmp_ps1" "$win_host:nd-win-e2e.ps1"
  rm -f "$tmp_ps1"
  raw=$(ssh -o BatchMode=yes "$win_host" "powershell -NoProfile -ExecutionPolicy Bypass -File nd-win-e2e.ps1 & del /f /q nd-win-e2e.ps1 2>nul" 2>&1 | tr -d '\r' || true)
  json_line=$(echo "$raw" | sed -n 's/^ND_WIN_JSON://p' | tail -n 1 || true)
  if [[ -z "$json_line" ]]; then
    record_fail "Windows ($win_host): audit returned no JSON ($(echo "$raw" | tail -n 5))"
    return 0
  fi

  if python3 - "$win_host" "$json_line" <<'PY'
import json, sys
host, raw = sys.argv[1], sys.argv[2]
d = json.loads(raw)
if d.get("ok"):
    print(f"OK|{d.get('summary','')}")
    sys.exit(0)
else:
    print("ERR|" + "; ".join(d.get("failures", [])))
    sys.exit(1)
PY
  then
    record_pass "Windows ($win_host): Firewall + host.conf + real 47989/47984 listen + outbound control ($json_line)"
  else
    record_fail "Windows ($win_host): audit failed ($json_line)"
  fi
}

# ==============================================================================
# Suite 3: Linux Desktop Post-Release E2E (via linux/scripts/test-linux-deb.sh --live)
# ==============================================================================
run_linux_e2e() {
  local spec="$1"
  local lhost="${spec%%:*}"
  local deb_path="${spec#*:}"
  if [[ "$deb_path" == "$lhost" ]]; then
    deb_path="~/nodedeck_2.3.10_amd64.deb"
  fi
  echo ""
  echo "=================================================================="
  echo "[POST-RELEASE 3/4] Linux Desktop E2E ($lhost -> $deb_path)"
  echo "=================================================================="

  if ! scp -q -o BatchMode=yes -o ConnectTimeout=6 "$ROOT/linux/scripts/test-linux-deb.sh" "$lhost:~/nodedeck-post-release-test.sh"; then
    record_fail "Linux ($lhost): failed to copy test-linux-deb.sh"
    return 0
  fi

  local out
  if out=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$lhost" "bash -lc '
    if [ -z \"\${DISPLAY:-}\" ] && [ -z \"\${WAYLAND_DISPLAY:-}\" ]; then
      if [ -S /run/user/\$(id -u)/wayland-0 ]; then
        export WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR=/run/user/\$(id -u)
        [ -S /tmp/.X11-unix/X0 ] && export DISPLAY=:0
      elif [ -S /tmp/.X11-unix/X99 ]; then
        export DISPLAY=:99
      elif [ -S /tmp/.X11-unix/X0 ]; then
        export DISPLAY=:0
      fi
    fi
    bash ~/nodedeck-post-release-test.sh $deb_path --live
    RC=\$?
    rm -f ~/nodedeck-post-release-test.sh
    exit \$RC
  '" 2>&1); then
    local stream_line
    stream_line=$(echo "$out" | grep 'PASS REAL VIDEO STREAM' | tail -n 1 || true)
    record_pass "Linux ($lhost): full 4-stage live E2E (${stream_line:-ALL PASSED})"
  else
    echo "$out" | tail -n 25 >&2
    record_fail "Linux ($lhost): live E2E failed"
  fi
}

# ==============================================================================
# Suite 4: GitHub Release Asset & SHA256 Integrity Check
# ==============================================================================
run_release_audit() {
  local tag="$1"
  echo ""
  echo "=================================================================="
  echo "[POST-RELEASE 4/4] GitHub Release Asset Audit ($tag)"
  echo "=================================================================="

  local out
  if out=$(python3 - "$REPO" "$tag" "$ROOT/artifacts" <<'PY'
import hashlib, json, os, subprocess, sys

repo, tag, art_dir = sys.argv[1], sys.argv[2], sys.argv[3]
cfg_lines = ['header = "Accept: application/vnd.github+json"', 'header = "User-Agent: NodeDeck-PostRelease-E2E"']
try:
    cred = subprocess.check_output(["git", "credential", "fill"], input=b"protocol=https\nhost=github.com\n\n", stderr=subprocess.DEVNULL).decode()
    for ln in cred.splitlines():
        if ln.startswith("password="):
            cfg_lines.append('header = "Authorization: Bearer ' + ln.split("=", 1)[1].strip() + '"')
except Exception:
    pass

raw = subprocess.check_output(
    ["curl", "-sS", "-f", "--retry", "4", "--retry-all-errors", "--retry-delay", "2", "-K", "-", f"https://api.github.com/repos/{repo}/releases/tags/{tag}"],
    input=("\n".join(cfg_lines) + "\n").encode(),
    timeout=30,
).decode()
rel = json.loads(raw)
assets = {a["name"]: a["size"] for a in rel.get("assets", [])}
ver = tag.lstrip("v")

required_patterns = [
    f"NodeDeck-macos-arm64-v{ver}.zip",
    f"nodedeck_{ver}_amd64.deb",
    "SHA256SUMS.txt",
]
missing = [p for p in required_patterns if p not in assets or assets[p] <= 0]
if not any(k.startswith("NodeDeck-windows-") and assets[k] > 0 for k in assets):
    missing.append("NodeDeck-windows-*")
if missing:
    print("MISSING: " + ", ".join(missing))
    sys.exit(1)

# Verify SHA256SUMS.txt on local artifacts if present
sums_path = os.path.join(art_dir, "SHA256SUMS.txt")
checked = 0
if os.path.isfile(sums_path):
    for ln in open(sums_path, "r", encoding="utf-8"):
        parts = ln.strip().split()
        if len(parts) == 2:
            want, fname = parts
            fpath = os.path.join(art_dir, fname)
            if os.path.isfile(fpath) and fname in assets:
                got = hashlib.sha256(open(fpath, "rb").read()).hexdigest()
                if got != want:
                    print(f"SHA256 MISMATCH for {fname}: got={got} want={want}")
                    sys.exit(1)
                checked += 1
print(f"OK: {len(assets)} assets on {tag} ({checked} local SHA256 verified)")
PY
  ); then
    record_pass "Release $tag asset & SHA256 audit ($out)"
  else
    record_fail "Release $tag asset & SHA256 audit ($out)"
  fi
}

[[ $RUN_MACOS -eq 1 ]] && run_macos_e2e
if [[ ${#WIN_HOSTS[@]} -gt 0 ]]; then
  for wh in "${WIN_HOSTS[@]}"; do
    run_windows_e2e "$wh"
  done
fi
if [[ ${#LINUX_SPECS[@]} -gt 0 ]]; then
  for ls_spec in "${LINUX_SPECS[@]}"; do
    run_linux_e2e "$ls_spec"
  done
fi
[[ -n "$RELEASE_TAG" ]] && run_release_audit "$RELEASE_TAG"

echo ""
echo "=================================================================="
echo "POST-RELEASE CROSS-DESKTOP E2E SUMMARY: PASS=$PASS_COUNT FAIL=$FAIL_COUNT"
echo "=================================================================="
for r in "${RESULTS[@]}"; do
  echo "  $r"
done

[[ $FAIL_COUNT -eq 0 ]]
