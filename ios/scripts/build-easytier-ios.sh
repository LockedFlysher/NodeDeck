#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BRIDGE_DIR="$ROOT/ios/EasyTierBridge"
OUT_DIR="$ROOT/.build/ios-deps/arm64/lib"
OUT_LIB="$OUT_DIR/libnodedeck_easytier_ios.a"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

if [[ -f "$OUT_LIB" && "${FORCE_REBUILD_EASYTIER:-0}" != "1" ]]; then
    echo "==> Reusing existing $OUT_LIB"
    ls -lh "$OUT_LIB"
    exit 0
fi

RUSTC_VER="1.100.1"
TUNA_DATE="$((curl -sSL --max-time 8 "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/channel-rust-stable.toml" 2>/dev/null || true) | awk -F'"' '/^date = / {print $2; exit}')"
TUNA_DATE="${TUNA_DATE:-2026-11-27}"

DL_DIR="$ROOT/.build/rust-std-dl"
LOCAL_TC="$ROOT/.build/rust-toolchain-ios-${RUSTC_VER}"
mkdir -p "$DL_DIR" "$LOCAL_TC"

download_parallel() {
    local url="$1"
    local dst="$2"
    if [[ -f "$dst" ]]; then
        echo "==> Reusing downloaded $(basename "$dst")"
        return 0
    fi
    echo "==> Downloading (resumable 8-chunk / 4-worker curl) $url"
    python3 - "$url" "$dst" <<'PYEOF'
import concurrent.futures, os, subprocess, sys, time

url, dst = sys.argv[1], sys.argv[2]
headers = subprocess.check_output(["curl", "-sSI", "-L", "--max-time", "15", url], text=True)
total = 0
for line in headers.splitlines():
    if line.lower().startswith("content-length:"):
        total = int(line.split(":", 1)[1].strip())
assert total > 0, f"Could not determine Content-Length for {url}"
n = 8
chunk = (total + n - 1) // n

def fetch(i):
    start = i * chunk
    end = min(total - 1, start + chunk - 1)
    expected = end - start + 1
    part_path = f"{dst}.part{i}"
    for attempt in range(12):
        cur = os.path.getsize(part_path) if os.path.exists(part_path) else 0
        if cur == expected:
            return part_path
        if cur > expected:
            os.remove(part_path)
            cur = 0
        rem_start = start + cur
        tmp_seg = f"{part_path}.seg"
        rc = subprocess.call([
            "curl", "-sfL", "--max-time", "90", "--speed-time", "20", "--speed-limit", "1024",
            "-r", f"{rem_start}-{end}", url, "-o", tmp_seg
        ])
        if os.path.exists(tmp_seg):
            seg_size = os.path.getsize(tmp_seg)
            if seg_size > 0:
                with open(part_path, "ab") as dst_f, open(tmp_seg, "rb") as src_f:
                    dst_f.write(src_f.read())
            os.remove(tmp_seg)
        if os.path.exists(part_path) and os.path.getsize(part_path) == expected:
            return part_path
        time.sleep(min(2 * (attempt + 1), 6))
    raise RuntimeError(f"Chunk {i} failed after retries ({os.path.getsize(part_path) if os.path.exists(part_path) else 0}/{expected})")

with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
    part_paths = list(ex.map(fetch, range(n)))

tmp_dst = dst + ".tmp"
with open(tmp_dst, "wb") as out:
    for p in part_paths:
        with open(p, "rb") as f:
            out.write(f.read())
        os.remove(p)
os.replace(tmp_dst, dst)
print(f"Downloaded {total / (1024*1024):.1f} MB -> {dst}")
PYEOF
}

if [[ ! -x "$LOCAL_TC/bin/rustc" || ! -d "$LOCAL_TC/lib/rustlib/aarch64-apple-ios/lib" || ! -d "$LOCAL_TC/lib/rustlib/aarch64-apple-darwin/lib" ]]; then
    echo "==> Preparing official matching Rust ${RUSTC_VER} toolchain (macOS host + iOS arm64 stdlib)..."
    RUSTC_TXZ="$DL_DIR/rustc-${RUSTC_VER}-aarch64-apple-darwin.tar.xz"
    STD_HOST_TXZ="$DL_DIR/rust-std-${RUSTC_VER}-aarch64-apple-darwin.tar.xz"
    STD_IOS_TXZ="$DL_DIR/rust-std-${RUSTC_VER}-aarch64-apple-ios.tar.xz"

    download_parallel "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/${TUNA_DATE}/rustc-${RUSTC_VER}-aarch64-apple-darwin.tar.xz" "$RUSTC_TXZ"
    download_parallel "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/${TUNA_DATE}/rust-std-${RUSTC_VER}-aarch64-apple-darwin.tar.xz" "$STD_HOST_TXZ"
    download_parallel "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/${TUNA_DATE}/rust-std-${RUSTC_VER}-aarch64-apple-ios.tar.xz" "$STD_IOS_TXZ"

    EXTRACT_WORK="$DL_DIR/extract-tc"
    rm -rf "$EXTRACT_WORK" "$LOCAL_TC"
    mkdir -p "$EXTRACT_WORK" "$LOCAL_TC"

    for txz in "$RUSTC_TXZ" "$STD_HOST_TXZ" "$STD_IOS_TXZ"; do
        sub="$EXTRACT_WORK/$(basename "$txz" .tar.xz)"
        mkdir -p "$sub"
        tar -xJf "$txz" -C "$sub"
        install_sh="$(find "$sub" -maxdepth 2 -name "install.sh" | head -n 1)"
        sh "$install_sh" --prefix="$LOCAL_TC" --disable-ldconfig >/dev/null
    done
    rm -rf "$EXTRACT_WORK"
    echo "==> Installed matching Rust toolchain at $LOCAL_TC"
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CC_BIN="$(xcrun --sdk iphoneos --find clang)"
AR_BIN="$(xcrun --sdk iphoneos --find ar)"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

export RUSTC="$LOCAL_TC/bin/rustc"
export IPHONEOS_DEPLOYMENT_TARGET="17.0"
export CC_aarch64_apple_ios="$CC_BIN"
export AR_aarch64_apple_ios="$AR_BIN"
export CFLAGS_aarch64_apple_ios="-arch arm64 -isysroot $SDK_PATH -mios-version-min=17.0"
export CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$CC_BIN"
export CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS="-C link-arg=-isysroot -C link-arg=$SDK_PATH -C link-arg=-mios-version-min=17.0"
export CARGO_REGISTRIES_CRATES_IO_PROTOCOL="sparse"

echo "==> Preparing patched EasyTier v2.6.4 source (UDP streaming fast-path + 4MB buffers)..."
PATCHED_ET="$ROOT/.build/easytier-v2.6.4-patched"
if [[ ! -f "$PATCHED_ET/easytier/Cargo.toml" ]]; then
    CACHED_ET_CARGO="$(find "${HOME}/.cargo/git/checkouts" -maxdepth 4 -path "*easytier*/easytier/Cargo.toml" 2>/dev/null | head -n 1 || true)"
    rm -rf "$PATCHED_ET"
    if [[ -n "$CACHED_ET_CARGO" && -f "$CACHED_ET_CARGO" ]]; then
        cp -R "$(dirname "$(dirname "$CACHED_ET_CARGO")")" "$PATCHED_ET"
    else
        git clone --depth 1 --branch v2.6.4 https://github.com/EasyTier/EasyTier.git "$PATCHED_ET"
    fi
fi
python3 "$BRIDGE_DIR/patch_easytier.py" "$PATCHED_ET"

echo "==> Building patched EasyTier v2.6.4 staticlib for aarch64-apple-ios ($("$RUSTC" --version), -j$NCPU)..."
mkdir -p "$OUT_DIR"
(
    cd "$BRIDGE_DIR"
    cargo build --release -j "$NCPU" \
        --config 'source.crates-io.replace-with="tuna"' \
        --config 'source.tuna.registry="sparse+https://mirrors.tuna.tsinghua.edu.cn/crates.io-index/"' \
        --config "patch.\"https://github.com/EasyTier/EasyTier.git\".easytier.path=\"$PATCHED_ET/easytier\"" \
        --target aarch64-apple-ios \
        --target-dir "$ROOT/.build/ios-easytier-target"
)

BUILT_LIB="$ROOT/.build/ios-easytier-target/aarch64-apple-ios/release/libnodedeck_easytier_ios.a"
cp -f "$BUILT_LIB" "$OUT_LIB"
echo "==> Installed $OUT_LIB"
ls -lh "$OUT_LIB"
