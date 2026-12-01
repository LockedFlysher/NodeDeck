#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEPS_WORK="$ROOT/.build/ios-deps-src"
PREFIX="$ROOT/.build/ios-deps/arm64"
IOS_MIN="17.0"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

OPENSSL_VER="3.5.0"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VER}/openssl-${OPENSSL_VER}.tar.gz"
OPUS_VER="1.5.2"
OPUS_URL="https://github.com/xiph/opus/releases/download/v${OPUS_VER}/opus-${OPUS_VER}.tar.gz"
LIBSSH2_VER="1.11.1"
LIBSSH2_URL="https://github.com/libssh2/libssh2/releases/download/libssh2-${LIBSSH2_VER}/libssh2-${LIBSSH2_VER}.tar.gz"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CC_BIN="$(xcrun --sdk iphoneos --find clang)"
AR_BIN="$(xcrun --sdk iphoneos --find ar)"
RANLIB_BIN="$(xcrun --sdk iphoneos --find ranlib)"

mkdir -p "$DEPS_WORK" "$PREFIX/include" "$PREFIX/lib"

# 1. Build libopus.a (iphoneos arm64)
if [[ ! -f "$PREFIX/lib/libopus.a" ]]; then
    echo "==> Building opus ${OPUS_VER} for iphoneos arm64..."
    OPUS_TGZ="$DEPS_WORK/opus-${OPUS_VER}.tar.gz"
    if [[ ! -f "$OPUS_TGZ" ]]; then
        curl -fL --retry 3 "$OPUS_URL" -o "$OPUS_TGZ"
    fi
    rm -rf "$DEPS_WORK/opus-${OPUS_VER}" "$DEPS_WORK/opus-build"
    tar -xzf "$OPUS_TGZ" -C "$DEPS_WORK"
    cmake -S "$DEPS_WORK/opus-${OPUS_VER}" -B "$DEPS_WORK/opus-build" \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DBUILD_SHARED_LIBS=OFF \
        -DOPUS_BUILD_TESTING=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF \
        -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_INSTALL_PKG_CONFIG_MODULE=OFF \
        -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF
    cmake --build "$DEPS_WORK/opus-build" -j"$NCPU"
    cmake --install "$DEPS_WORK/opus-build"
    echo "==> Installed $PREFIX/lib/libopus.a"
else
    echo "==> Reusing existing $PREFIX/lib/libopus.a"
fi

# 2. Build OpenSSL libcrypto.a (iphoneos arm64)
if [[ ! -f "$PREFIX/lib/libcrypto.a" ]]; then
    echo "==> Building OpenSSL ${OPENSSL_VER} (libcrypto.a) for iphoneos arm64..."
    OPENSSL_TGZ="$DEPS_WORK/openssl-${OPENSSL_VER}.tar.gz"
    if [[ ! -f "$OPENSSL_TGZ" ]]; then
        curl -fL --retry 3 "$OPENSSL_URL" -o "$OPENSSL_TGZ"
    fi
    rm -rf "$DEPS_WORK/openssl-${OPENSSL_VER}"
    tar -xzf "$OPENSSL_TGZ" -C "$DEPS_WORK"
    (
        cd "$DEPS_WORK/openssl-${OPENSSL_VER}"
        export CROSS_TOP="$(dirname "$(dirname "$SDK_PATH")")"
        export CROSS_SDK="$(basename "$SDK_PATH")"
        export CC="$CC_BIN -arch arm64 -isysroot $SDK_PATH -mios-version-min=$IOS_MIN"
        export AR="$AR_BIN"
        export RANLIB="$RANLIB_BIN"
        ./Configure ios64-xcrun \
            no-shared \
            no-dso \
            no-tests \
            no-apps \
            no-docs \
            no-ui-console \
            no-async \
            --prefix="$PREFIX" \
            -mios-version-min="$IOS_MIN"
        make -j"$NCPU" build_generated libcrypto.a
        cp -f libcrypto.a "$PREFIX/lib/libcrypto.a"
        mkdir -p "$PREFIX/include/openssl"
        cp -R include/openssl/. "$PREFIX/include/openssl/"
    )
    echo "==> Installed $PREFIX/lib/libcrypto.a"
else
    echo "==> Reusing existing $PREFIX/lib/libcrypto.a"
fi

# 3. Build libssh2.a (iphoneos arm64, linked against our OpenSSL libcrypto.a)
if [[ ! -f "$PREFIX/lib/libssh2.a" ]]; then
    echo "==> Building libssh2 ${LIBSSH2_VER} for iphoneos arm64..."
    SSH2_TGZ="$DEPS_WORK/libssh2-${LIBSSH2_VER}.tar.gz"
    if [[ ! -f "$SSH2_TGZ" ]]; then
        curl -fL --retry 3 "$LIBSSH2_URL" -o "$SSH2_TGZ"
    fi
    rm -rf "$DEPS_WORK/libssh2-${LIBSSH2_VER}" "$DEPS_WORK/libssh2-build"
    tar -xzf "$SSH2_TGZ" -C "$DEPS_WORK"
    cmake -S "$DEPS_WORK/libssh2-${LIBSSH2_VER}" -B "$DEPS_WORK/libssh2-build" \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_EXAMPLES=OFF \
        -DBUILD_TESTING=OFF \
        -DCRYPTO_BACKEND=OpenSSL \
        -DOPENSSL_ROOT_DIR="$PREFIX" \
        -DOPENSSL_INCLUDE_DIR="$PREFIX/include" \
        -DOPENSSL_CRYPTO_LIBRARY="$PREFIX/lib/libcrypto.a" \
        -DENABLE_ZLIB_COMPRESSION=ON
    cmake --build "$DEPS_WORK/libssh2-build" -j"$NCPU"
    cmake --install "$DEPS_WORK/libssh2-build"
    echo "==> Installed $PREFIX/lib/libssh2.a"
else
    echo "==> Reusing existing $PREFIX/lib/libssh2.a"
fi

echo "==> iOS arm64 static dependencies ready in $PREFIX"
ls -lh "$PREFIX/lib/libcrypto.a" "$PREFIX/lib/libopus.a" "$PREFIX/lib/libssh2.a"
