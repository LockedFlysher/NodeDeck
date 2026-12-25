#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/usr/bin:/bin:$PATH"

BUILD_IOS="${BUILD_IOS:-1}"
BUILD_ANDROID="${BUILD_ANDROID:-1}"

RUSTC_VER="1.100.1"
LOCAL_TC="$ROOT/.build/rust-toolchain-ios-${RUSTC_VER}"
NDK_DIR="${ANDROID_NDK_HOME:-$HOME/Library/Android/sdk/ndk/27.3.13750724}"
NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/darwin-x86_64/bin"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

FLUTTER_IOS_FRAMEWORKS="$ROOT/flutter/apps/nodedeck_flutter/ios/Frameworks"
FLUTTER_IOS_RUNNER="$ROOT/flutter/apps/nodedeck_flutter/ios/Runner"
FLUTTER_ANDROID_JNILIBS="$ROOT/flutter/apps/nodedeck_flutter/android/app/src/main/jniLibs/arm64-v8a"

if [[ ! -x "$LOCAL_TC/bin/rustc" ]]; then
    echo "ERROR: Rust mobile toolchain not found at $LOCAL_TC/bin/rustc" >&2
    exit 1
fi

if [[ "$BUILD_IOS" == "1" ]]; then
    echo "==> [iOS] Ensuring OpenSSL libcrypto.a (aarch64-apple-ios)..."
    IOS_OPENSSL_PREFIX="$ROOT/.build/ios-deps/arm64"
    if [[ ! -f "$IOS_OPENSSL_PREFIX/lib/libcrypto.a" ]]; then
        "$ROOT/ios/scripts/build-deps-ios.sh"
    fi

    SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
    CC_BIN="$(xcrun --sdk iphoneos --find clang)"
    AR_BIN="$(xcrun --sdk iphoneos --find ar)"

    echo "==> [iOS] Cross-compiling nodedeck-mobile-ffi (aarch64-apple-ios, release, -j$NCPU)..."
    (
        cd "$ROOT"
        export RUSTC="$LOCAL_TC/bin/rustc"
        export IPHONEOS_DEPLOYMENT_TARGET="15.0"
        export OPENSSL_DIR="$IOS_OPENSSL_PREFIX"
        export CC_aarch64_apple_ios="$CC_BIN"
        export AR_aarch64_apple_ios="$AR_BIN"
        export CFLAGS_aarch64_apple_ios="-arch arm64 -isysroot $SDK_PATH -mios-version-min=15.0"
        export CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$CC_BIN"
        export CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS="-C link-arg=-isysroot -C link-arg=$SDK_PATH -C link-arg=-mios-version-min=15.0"
        cargo build --release -j "$NCPU" \
            -p nodedeck-mobile-ffi \
            --lib \
            --target aarch64-apple-ios \
            --target-dir "$ROOT/.build/mobile-ffi-ios-target"
    )

    mkdir -p "$FLUTTER_IOS_FRAMEWORKS" "$FLUTTER_IOS_RUNNER"
    cp -f "$ROOT/.build/mobile-ffi-ios-target/aarch64-apple-ios/release/libnodedeck_mobile_ffi.a" \
          "$FLUTTER_IOS_FRAMEWORKS/libnodedeck_mobile_ffi.a"
    cp -f "$ROOT/crates/nodedeck-mobile-ffi/include/nodedeck_mobile_ffi.h" \
          "$FLUTTER_IOS_RUNNER/nodedeck_mobile_ffi.h"

    echo "==> [iOS] Installed $FLUTTER_IOS_FRAMEWORKS/libnodedeck_mobile_ffi.a"
    ls -lh "$FLUTTER_IOS_FRAMEWORKS/libnodedeck_mobile_ffi.a"
fi

if [[ "$BUILD_ANDROID" == "1" ]]; then
    if [[ ! -x "$NDK_BIN/aarch64-linux-android28-clang" ]]; then
        echo "ERROR: Android NDK clang not found at $NDK_BIN/aarch64-linux-android28-clang" >&2
        exit 1
    fi

    ANDROID_OPENSSL_PREFIX="$ROOT/.build/android-deps/arm64-v8a"
    if [[ ! -f "$ANDROID_OPENSSL_PREFIX/lib/libcrypto.a" ]]; then
        echo "==> [Android] Building OpenSSL 3.5.0 libcrypto.a (android-arm64)..."
        WORK="$ROOT/.build/android-deps-src"
        OPENSSL_TGZ="$ROOT/.build/ios-deps-src/openssl-3.5.0.tar.gz"
        mkdir -p "$WORK" "$ANDROID_OPENSSL_PREFIX/include" "$ANDROID_OPENSSL_PREFIX/lib"
        if [[ ! -f "$OPENSSL_TGZ" ]]; then
            mkdir -p "$(dirname "$OPENSSL_TGZ")"
            curl -fL --retry 3 "https://github.com/openssl/openssl/releases/download/openssl-3.5.0/openssl-3.5.0.tar.gz" -o "$OPENSSL_TGZ"
        fi
        rm -rf "$WORK/openssl-3.5.0"
        tar -xzf "$OPENSSL_TGZ" -C "$WORK"
        (
            cd "$WORK/openssl-3.5.0"
            export ANDROID_NDK_ROOT="$NDK_DIR"
            export PATH="$NDK_BIN:$PATH"
            ./Configure android-arm64 -D__ANDROID_API__=28 \
                no-shared no-dso no-tests no-apps no-docs no-ui-console no-async \
                --prefix="$ANDROID_OPENSSL_PREFIX"
            make -j"$NCPU" build_generated libcrypto.a
            cp -f libcrypto.a "$ANDROID_OPENSSL_PREFIX/lib/libcrypto.a"
            mkdir -p "$ANDROID_OPENSSL_PREFIX/include/openssl"
            cp -R include/openssl/. "$ANDROID_OPENSSL_PREFIX/include/openssl/"
        )
    fi

    echo "==> [Android] Cross-compiling nodedeck-mobile-ffi (aarch64-linux-android, release, -j$NCPU)..."
    (
        cd "$ROOT"
        export RUSTC="$LOCAL_TC/bin/rustc"
        export OPENSSL_DIR="$ANDROID_OPENSSL_PREFIX"
        export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android28-clang"
        export AR_aarch64_linux_android="$NDK_BIN/llvm-ar"
        export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android28-clang"
        export CARGO_TARGET_AARCH64_LINUX_ANDROID_AR="$NDK_BIN/llvm-ar"
        cargo build --release -j "$NCPU" \
            -p nodedeck-mobile-ffi \
            --lib \
            --target aarch64-linux-android \
            --target-dir "$ROOT/.build/mobile-ffi-android-target"
    )

    mkdir -p "$FLUTTER_ANDROID_JNILIBS"
    cp -f "$ROOT/.build/mobile-ffi-android-target/aarch64-linux-android/release/libnodedeck_mobile_ffi.so" \
          "$FLUTTER_ANDROID_JNILIBS/libnodedeck_mobile_ffi.so"
    "$NDK_BIN/llvm-strip" --strip-unneeded "$FLUTTER_ANDROID_JNILIBS/libnodedeck_mobile_ffi.so" 2>/dev/null || true

    if [[ -f "$ROOT/android/app/src/main/jniLibs/arm64-v8a/libeasytier_android_jni.so" ]]; then
        cp -f "$ROOT/android/app/src/main/jniLibs/arm64-v8a/libeasytier_android_jni.so" \
              "$FLUTTER_ANDROID_JNILIBS/libeasytier_android_jni.so"
    fi

    echo "==> [Android] Installed $FLUTTER_ANDROID_JNILIBS/libnodedeck_mobile_ffi.so"
    ls -lh "$FLUTTER_ANDROID_JNILIBS/"
fi

echo "==> Mobile FFI build complete!"
