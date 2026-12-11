#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:$PATH"

BUILD_IOS="${BUILD_IOS:-1}"
BUILD_ANDROID="${BUILD_ANDROID:-1}"

cd "$ROOT"

echo "==> [1/4] Building host nodedeck-ffi (macOS arm64) & uniffi-bindgen..."
cargo build --release -p nodedeck-ffi

echo "==> [2/4] Generating Swift & Kotlin bindings from libnodedeck_ffi.dylib..."
rm -rf "$ROOT/.build/uniffi-out"
mkdir -p "$ROOT/.build/uniffi-out/swift" "$ROOT/.build/uniffi-out/kotlin"
"$ROOT/target/release/uniffi-bindgen" generate \
    --library "$ROOT/target/release/libnodedeck_ffi.dylib" \
    --language swift \
    --out-dir "$ROOT/.build/uniffi-out/swift"
"$ROOT/target/release/uniffi-bindgen" generate \
    --library "$ROOT/target/release/libnodedeck_ffi.dylib" \
    --language kotlin \
    --out-dir "$ROOT/.build/uniffi-out/kotlin"

mkdir -p "$ROOT/Sources/CNodeDeckFFI/include" \
         "$ROOT/Sources/NodeDeckCore/Generated" \
         "$ROOT/android/app/src/main/java/uniffi/nodedeck_ffi"

cp "$ROOT/.build/uniffi-out/swift/nodedeck_ffiFFI.h" "$ROOT/Sources/CNodeDeckFFI/include/nodedeck_ffiFFI.h"
cp "$ROOT/.build/uniffi-out/swift/nodedeck_ffiFFI.modulemap" "$ROOT/Sources/CNodeDeckFFI/include/module.modulemap"
cp "$ROOT/.build/uniffi-out/swift/nodedeck_ffi.swift" "$ROOT/Sources/NodeDeckCore/Generated/nodedeck_ffi.swift"
cp "$ROOT/.build/uniffi-out/kotlin/uniffi/nodedeck_ffi/nodedeck_ffi.kt" \
   "$ROOT/android/app/src/main/java/uniffi/nodedeck_ffi/nodedeck_ffi.kt"

if [[ "$BUILD_IOS" == "1" ]]; then
    echo "==> [3/4] Cross-compiling nodedeck-ffi for iOS arm64..."
    "$ROOT/ios/scripts/build-uniffi-ios.sh"
fi

if [[ "$BUILD_ANDROID" == "1" ]]; then
    echo "==> [4/4] Cross-compiling nodedeck-ffi for Android arm64-v8a..."
    "$ROOT/android/scripts/build-uniffi-android.sh"
fi

echo "==> UniFFI Rust Core build & bindings sync complete!"
