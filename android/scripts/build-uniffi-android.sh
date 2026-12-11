#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="$ROOT/android/app/src/main/jniLibs/arm64-v8a"
OUT_SO="$OUT_DIR/libnodedeck_ffi.so"

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:$PATH"

RUSTC_VER="1.100.1"
LOCAL_TC="$ROOT/.build/rust-toolchain-ios-${RUSTC_VER}"
DL_DIR="$ROOT/.build/rust-std-dl"
NDK_DIR="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/27.3.13750724}"
NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/darwin-x86_64/bin"

if [[ ! -x "$NDK_BIN/aarch64-linux-android28-clang" ]]; then
    echo "ERROR: Android NDK clang not found at $NDK_BIN/aarch64-linux-android28-clang" >&2
    exit 1
fi

if [[ ! -d "$LOCAL_TC/lib/rustlib/aarch64-linux-android/lib" ]]; then
    echo "==> Installing rust-std-${RUSTC_VER}-aarch64-linux-android into $LOCAL_TC..."
    TUNA_DATE="$((curl -sSL --max-time 8 "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/channel-rust-stable.toml" 2>/dev/null || true) | awk -F'"' '/^date = / {print $2; exit}')"
    TUNA_DATE="${TUNA_DATE:-2026-11-27}"
    mkdir -p "$DL_DIR"
    STD_TXZ="$DL_DIR/rust-std-${RUSTC_VER}-aarch64-linux-android.tar.xz"
    if [[ ! -f "$STD_TXZ" ]]; then
        URL="https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/${TUNA_DATE}/rust-std-${RUSTC_VER}-aarch64-linux-android.tar.xz"
        echo "==> Downloading $URL"
        curl -fL --retry 5 --retry-delay 2 "$URL" -o "${STD_TXZ}.tmp"
        mv "${STD_TXZ}.tmp" "$STD_TXZ"
    fi
    EXTRACT_WORK="$DL_DIR/extract-android-std"
    rm -rf "$EXTRACT_WORK" && mkdir -p "$EXTRACT_WORK"
    tar -xJf "$STD_TXZ" -C "$EXTRACT_WORK"
    install_sh="$(find "$EXTRACT_WORK" -maxdepth 2 -name "install.sh" | head -n 1)"
    sh "$install_sh" --prefix="$LOCAL_TC" --disable-ldconfig >/dev/null
    rm -rf "$EXTRACT_WORK"
fi

NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
export RUSTC="$LOCAL_TC/bin/rustc"
export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android28-clang"
export AR_aarch64_linux_android="$NDK_BIN/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android28-clang"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_AR="$NDK_BIN/llvm-ar"

echo "==> Building nodedeck-ffi cdylib for aarch64-linux-android ($("$RUSTC" --version), -j$NCPU)..."
mkdir -p "$OUT_DIR"
(
    cd "$ROOT"
    cargo build --release -j "$NCPU" \
        -p nodedeck-ffi \
        --lib \
        --target aarch64-linux-android \
        --target-dir "$ROOT/.build/android-uniffi-target"
)

BUILT_SO="$ROOT/.build/android-uniffi-target/aarch64-linux-android/release/libnodedeck_ffi.so"
cp -f "$BUILT_SO" "$OUT_SO"
"$NDK_BIN/llvm-strip" --strip-unneeded "$OUT_SO" 2>/dev/null || true
echo "==> Installed $OUT_SO"
ls -lh "$OUT_SO"
