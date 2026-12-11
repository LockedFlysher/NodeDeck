#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="$ROOT/.build/ios-deps/arm64/lib"
OUT_LIB="$OUT_DIR/libnodedeck_ffi_ios.a"

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:$PATH"

RUSTC_VER="1.100.1"
LOCAL_TC="$ROOT/.build/rust-toolchain-ios-${RUSTC_VER}"

if [[ ! -x "$LOCAL_TC/bin/rustc" || ! -d "$LOCAL_TC/lib/rustlib/aarch64-apple-ios/lib" ]]; then
    echo "==> iOS Rust toolchain not found at $LOCAL_TC — bootstrapping via build-easytier-ios.sh..."
    "$ROOT/ios/scripts/build-easytier-ios.sh"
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

echo "==> Building nodedeck-ffi staticlib for aarch64-apple-ios ($("$RUSTC" --version), -j$NCPU)..."
mkdir -p "$OUT_DIR"
(
    cd "$ROOT"
    cargo build --release -j "$NCPU" \
        -p nodedeck-ffi \
        --lib \
        --target aarch64-apple-ios \
        --target-dir "$ROOT/.build/ios-uniffi-target"
)

BUILT_LIB="$ROOT/.build/ios-uniffi-target/aarch64-apple-ios/release/libnodedeck_ffi.a"
cp -f "$BUILT_LIB" "$OUT_LIB"
echo "==> Installed $OUT_LIB"
ls -lh "$OUT_LIB"
