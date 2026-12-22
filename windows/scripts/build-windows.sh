#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPS="$ROOT/.build/win-deps"
OUT_DIR="$ROOT/dist/NodeDeck-windows-x86_64"
VERSION="${NODEDECK_VERSION:-$(git -C "$ROOT" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo '3.3.0')}"
MSI_PATH="$ROOT/artifacts/NodeDeck-windows-x86_64-v${VERSION}.msi"
MSI_LATEST="$ROOT/artifacts/NodeDeck-windows-x86_64.msi"

RUSTC_BIN="$ROOT/.build/rust-toolchain-ios-1.100.1/bin/rustc"
if [[ ! -x "$RUSTC_BIN" ]]; then
  RUSTC_BIN="$(which rustc)"
fi

echo "=== [1/6] Checking / fetching Windows x86_64 native dependencies ==="
bash "$SCRIPT_DIR/fetch-win-deps.sh"

echo "=== [2/6] Building native D3D11VA/DXVA2/CUDA streamer (nodedeck-stream.exe) ==="
bash "$SCRIPT_DIR/build-stream-win.sh"

export RUSTC="$RUSTC_BIN"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER=x86_64-w64-mingw32-gcc
export CC_x86_64_pc_windows_gnu=x86_64-w64-mingw32-gcc
export AR_x86_64_pc_windows_gnu=x86_64-w64-mingw32-ar

CARGO_MIRROR_ARGS=(
  --config 'source.crates-io.replace-with="tuna"'
  --config 'source.tuna.registry="sparse+https://mirrors.tuna.tsinghua.edu.cn/crates.io-index/"'
)

echo "=== [3/6] Cross-compiling nodedeck-mesh-daemon.exe ==="
(
  cd "$ROOT"
  cargo build --release -p nodedeck-mesh-daemon --target x86_64-pc-windows-gnu "${CARGO_MIRROR_ARGS[@]}"
)

echo "=== [4/6] Cross-compiling NodeDeck.exe ==="
(
  cd "$ROOT/crates/nodedeck-win"
  cargo build --release --target x86_64-pc-windows-gnu "${CARGO_MIRROR_ARGS[@]}"
)

echo "=== [5/6] Staging portable All-in-One bundle in $OUT_DIR ==="
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/host" "$ROOT/artifacts"

# 1. Core executables
cp "$ROOT/crates/nodedeck-win/target/x86_64-pc-windows-gnu/release/NodeDeck.exe" "$OUT_DIR/NodeDeck.exe"
cp "$ROOT/.build/win-out/nodedeck-stream.exe" "$OUT_DIR/nodedeck-stream.exe"
cp "$ROOT/target/x86_64-pc-windows-gnu/release/nodedeck-mesh-daemon.exe" "$OUT_DIR/nodedeck-mesh-daemon.exe"

# 2. WebView2Loader.dll (x64)
WV2_DLL="$(find "$HOME/.cargo/registry/src" -path "*/webview2-com-sys-*/x64/WebView2Loader.dll" | head -n 1 || true)"
if [[ -z "$WV2_DLL" || ! -f "$WV2_DLL" ]]; then
  echo "ERROR: Could not locate x64 WebView2Loader.dll in cargo registry!" >&2
  exit 1
fi
cp "$WV2_DLL" "$OUT_DIR/WebView2Loader.dll"

# 3. SDL2 + FFmpeg shared DLLs required by nodedeck-stream.exe
cp "$DEPS/sdl2/x86_64-w64-mingw32/bin/SDL2.dll" "$OUT_DIR/"
for dll in avcodec-*.dll avutil-*.dll swresample-*.dll swscale-*.dll; do
  cp "$DEPS/ffmpeg/bin"/$dll "$OUT_DIR/"
done

# 4. Embedded EasyTier mesh + Wintun + Packet.dll
# NOTE: Intentionally omit WinDivert64.sys — NodeDeck only uses Wintun TUN mode and
# WinDivert64.sys triggers HackTool/PUA false positives in Windows Defender & Chinese AVs.
cp "$DEPS/easytier/easytier-core.exe" "$OUT_DIR/"
cp "$DEPS/easytier/easytier-cli.exe" "$OUT_DIR/"
cp "$DEPS/easytier/wintun.dll" "$OUT_DIR/"
cp "$DEPS/easytier/Packet.dll" "$OUT_DIR/"

# 5. Embedded Windows local Sunshine host (All-in-One Host role)
cp -R "$DEPS/sunshine-host/"* "$OUT_DIR/host/"

# 6. Optional Authenticode code signing (eliminates SmartScreen/AV unknown-publisher warnings)
sign_pe() {
  local target="$1"
  if [[ -n "${WIN_SIGN_PFX:-}" && -f "${WIN_SIGN_PFX}" ]]; then
    if command -v osslsigncode >/dev/null 2>&1; then
      local tmp="${target}.signed"
      osslsigncode sign \
        -pkcs12 "$WIN_SIGN_PFX" \
        -pass "${WIN_SIGN_PASS:-}" \
        -n "NodeDeck" \
        -i "https://github.com/sunnypea/NodeDeck" \
        -h sha256 \
        -t "${WIN_SIGN_TSA:-http://timestamp.digicert.com}" \
        -in "$target" \
        -out "$tmp"
      mv -f "$tmp" "$target"
      echo "  [signed] $(basename "$target")"
    else
      echo "  [warn] WIN_SIGN_PFX set but osslsigncode not found; skipping signing $(basename "$target")" >&2
    fi
  fi
}

for exe in "$OUT_DIR/NodeDeck.exe" "$OUT_DIR/nodedeck-stream.exe" "$OUT_DIR/nodedeck-mesh-daemon.exe"; do
  sign_pe "$exe"
done

cat > "$OUT_DIR/README-Windows.txt" << 'EOF'
NodeDeck for Windows (x86_64 All-in-One)
========================================

Quick Start / 快速开始:
1. Double-click NodeDeck-windows-x86_64-v*.msi to install or upgrade in-place
   into C:\Program Files\NodeDeck (re-running a newer or same-version MSI
   automatically stops running processes and overwrites cleanly).
   双击 NodeDeck-windows-x86_64-v*.msi 即可安装或覆盖升级到 C:\Program Files\NodeDeck。
2. Launch NodeDeck from Desktop or Start Menu shortcut.
   从桌面或开始菜单快捷方式启动 NodeDeck。
3. Built-in EasyTier Mesh (Wintun Virtual NIC): NodeDeck automatically elevates
   its mesh daemon via UAC when you sign in (or right-click NodeDeck -> Run as administrator).
   使用内置 EasyTier 组网时，登录后会自动通过 UAC 提权启动组网服务（也可右键以管理员身份运行）。

Included Components / 内置组件:
- NodeDeck.exe                Desktop control panel (Edge WebView2 + Rust Core)
- nodedeck-stream.exe         Native hardware-accelerated streamer (D3D11 + D3D11VA/DXVA2/CUDA + Opus)
- nodedeck-mesh-daemon.exe    Control-plane sync & mesh daemon
- easytier-core.exe / cli     Embedded P2P/UDP-Relay Mesh engine + wintun.dll + Packet.dll
- host\sunshine.exe           Built-in headless Windows host (NVENC/AMF/QuickSync)
EOF

echo "=== Verifying DLL completeness for all primary binaries ==="
for exe in NodeDeck.exe nodedeck-stream.exe nodedeck-mesh-daemon.exe; do
  echo "  -> $exe"
  x86_64-w64-mingw32-objdump -p "$OUT_DIR/$exe" | awk '/DLL Name:/ {print "     " $3}' | sort -u
done

echo "=== [6/6] Packaging Windows MSI installer ($MSI_PATH) ==="
bash "$SCRIPT_DIR/build-msi-win.sh" "$OUT_DIR" "$VERSION" "$MSI_PATH"
sign_pe "$MSI_PATH"
cp -f "$MSI_PATH" "$MSI_LATEST"

ls -lh "$MSI_PATH"
du -sh "$OUT_DIR"
echo "=== DONE: Windows x86_64 MSI installer ready ==="
