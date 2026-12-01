#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

WIN_DEPS="$ROOT/.build/win-deps"
DL_DIR="$WIN_DEPS/dl"
PREFIX="$WIN_DEPS/x86_64"
LOCAL_TC="$ROOT/.build/rust-toolchain-ios-1.100.1"
RUSTC_VER="1.100.1"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

mkdir -p "$DL_DIR" "$PREFIX/include" "$PREFIX/lib" "$PREFIX/bin"

fetch_file() {
    local url="$1"
    local dst="$2"
    if [[ -f "$dst" && -s "$dst" ]]; then
        echo "==> Reusing $(basename "$dst")"
        return 0
    fi
    echo "==> Downloading $(basename "$dst")..."
    curl -fL --retry 4 --retry-delay 2 --max-time 300 -o "${dst}.tmp" "$url"
    mv -f "${dst}.tmp" "$dst"
}

# 1. Rust stdlib for x86_64-pc-windows-gnu matching cached rustc 1.100.1
if [[ ! -d "$LOCAL_TC/lib/rustlib/x86_64-pc-windows-gnu/lib" ]]; then
    TUNA_DATE="$((curl -sSL --max-time 8 "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/channel-rust-stable.toml" 2>/dev/null || true) | awk -F'"' '/^date = / {print $2; exit}')"
    TUNA_DATE="${TUNA_DATE:-2026-11-27}"
    STD_WIN="$DL_DIR/rust-std-${RUSTC_VER}-x86_64-pc-windows-gnu.tar.xz"
    fetch_file "https://mirrors.tuna.tsinghua.edu.cn/rustup/dist/${TUNA_DATE}/rust-std-${RUSTC_VER}-x86_64-pc-windows-gnu.tar.xz" "$STD_WIN"
    WORK="$WIN_DEPS/work-rust-std"
    rm -rf "$WORK" && mkdir -p "$WORK"
    tar -xJf "$STD_WIN" -C "$WORK"
    INST="$(find "$WORK" -maxdepth 2 -name install.sh | head -n 1)"
    sh "$INST" --prefix="$LOCAL_TC" --disable-ldconfig >/dev/null
    rm -rf "$WORK"
    echo "==> Installed Rust x86_64-pc-windows-gnu stdlib into $LOCAL_TC"
else
    echo "==> Reusing Rust x86_64-pc-windows-gnu stdlib"
fi

# 2. EasyTier v2.6.4 Windows x86_64 (easytier-core.exe, easytier-cli.exe, wintun.dll)
ET_DIR="$WIN_DEPS/easytier"
if [[ ! -f "$ET_DIR/easytier-core.exe" ]]; then
    ET_ZIP="$DL_DIR/easytier-windows-x86_64-v2.6.4.zip"
    fetch_file "https://github.com/EasyTier/EasyTier/releases/download/v2.6.4/easytier-windows-x86_64-v2.6.4.zip" "$ET_ZIP"
    rm -rf "$ET_DIR" && mkdir -p "$ET_DIR"
    unzip -qo "$ET_ZIP" -d "$ET_DIR"
    # Flatten nested subfolder if present
    FOUND_CORE="$(find "$ET_DIR" -name easytier-core.exe | head -n 1)"
    if [[ -n "$FOUND_CORE" && "$(dirname "$FOUND_CORE")" != "$ET_DIR" ]]; then
        mv "$(dirname "$FOUND_CORE")"/* "$ET_DIR/"
    fi
    echo "==> Ready: EasyTier Windows x86_64"
else
    echo "==> Reusing EasyTier Windows x86_64"
fi

# 3. Sunshine Windows AMD64 Lite Portable Host (headless nodedeck-host)
HOST_DIR="$WIN_DEPS/sunshine-host"
if [[ ! -f "$HOST_DIR/sunshine.exe" ]]; then
    SUN_ZIP="$DL_DIR/Sunshine-Windows-AMD64-lite.zip"
    fetch_file "https://github.com/SunshineStream/Sunshine/releases/download/v2026.914.233613/Sunshine-Windows-AMD64-lite.zip" "$SUN_ZIP"
    rm -rf "$HOST_DIR" && mkdir -p "$HOST_DIR"
    unzip -qo "$SUN_ZIP" -d "$HOST_DIR"
    FOUND_SUN="$(find "$HOST_DIR" -name sunshine.exe | head -n 1)"
    if [[ -n "$FOUND_SUN" && "$(dirname "$FOUND_SUN")" != "$HOST_DIR" ]]; then
        mv "$(dirname "$FOUND_SUN")"/* "$HOST_DIR/"
    fi
    echo "==> Ready: Sunshine Windows AMD64 portable host"
else
    echo "==> Reusing Sunshine Windows AMD64 portable host"
fi

# 4. SDL2 2.30.11 MinGW x86_64 dev
SDL_DIR="$WIN_DEPS/sdl2"
if [[ ! -f "$SDL_DIR/x86_64-w64-mingw32/bin/SDL2.dll" ]]; then
    SDL_TGZ="$DL_DIR/SDL2-devel-2.30.11-mingw.tar.gz"
    fetch_file "https://github.com/libsdl-org/SDL/releases/download/release-2.30.11/SDL2-devel-2.30.11-mingw.tar.gz" "$SDL_TGZ"
    rm -rf "$SDL_DIR" && mkdir -p "$SDL_DIR"
    tar -xzf "$SDL_TGZ" --strip-components=1 -C "$SDL_DIR"
    echo "==> Ready: SDL2 MinGW x86_64"
else
    echo "==> Reusing SDL2 MinGW x86_64"
fi

# 5. FFmpeg 8.1 Win64 GPL shared (D3D11VA + DXVA2 + CUDA/NVDEC + SW)
FF_DIR="$WIN_DEPS/ffmpeg"
if [[ ! -d "$FF_DIR/include/libavcodec" ]]; then
    FF_ZIP="$DL_DIR/ffmpeg-n8.1-latest-win64-gpl-shared-8.1.zip"
    fetch_file "https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-gpl-shared-8.1.zip" "$FF_ZIP"
    rm -rf "$FF_DIR" && mkdir -p "$FF_DIR"
    unzip -qo "$FF_ZIP" -d "$FF_DIR"
    SUB="$(find "$FF_DIR" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
    if [[ -n "$SUB" ]]; then
        mv "$SUB"/* "$FF_DIR/"
        rmdir "$SUB" 2>/dev/null || true
    fi
    echo "==> Ready: FFmpeg Win64 GPL shared"
else
    echo "==> Reusing FFmpeg Win64 GPL shared"
fi

# 6. Cross-compile libopus 1.5.2 static for x86_64-w64-mingw32
if [[ ! -f "$PREFIX/lib/libopus.a" ]]; then
    OPUS_SRC_TGZ="$ROOT/.build/ios-deps-src/opus-1.5.2.tar.gz"
    if [[ ! -f "$OPUS_SRC_TGZ" ]]; then
        OPUS_SRC_TGZ="$DL_DIR/opus-1.5.2.tar.gz"
        fetch_file "https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz" "$OPUS_SRC_TGZ"
    fi
    WORK="$WIN_DEPS/work-opus"
    rm -rf "$WORK" && mkdir -p "$WORK"
    tar -xzf "$OPUS_SRC_TGZ" --strip-components=1 -C "$WORK"
    (
        cd "$WORK"
        ./configure --host=x86_64-w64-mingw32 --prefix="$PREFIX" \
            --enable-static --disable-shared --disable-doc --disable-extra-programs \
            CFLAGS="-O2" >/dev/null
        make -j"$NCPU" >/dev/null
        make install >/dev/null
    )
    rm -rf "$WORK"
    echo "==> Built static libopus.a for x86_64-w64-mingw32"
else
    echo "==> Reusing static libopus.a"
fi

# 7. Cross-compile OpenSSL 3.5.0 static (libcrypto.a) for x86_64-w64-mingw32
if [[ ! -f "$PREFIX/lib/libcrypto.a" ]]; then
    OSSL_SRC_TGZ="$ROOT/.build/ios-deps-src/openssl-3.5.0.tar.gz"
    if [[ ! -f "$OSSL_SRC_TGZ" ]]; then
        OSSL_SRC_TGZ="$DL_DIR/openssl-3.5.0.tar.gz"
        fetch_file "https://github.com/openssl/openssl/releases/download/openssl-3.5.0/openssl-3.5.0.tar.gz" "$OSSL_SRC_TGZ"
    fi
    WORK="$WIN_DEPS/work-openssl"
    rm -rf "$WORK" && mkdir -p "$WORK"
    tar -xzf "$OSSL_SRC_TGZ" --strip-components=1 -C "$WORK"
    (
        cd "$WORK"
        ./Configure mingw64 --cross-compile-prefix=x86_64-w64-mingw32- \
            --prefix="$PREFIX" --libdir=lib no-shared no-tests no-apps no-docs no-ui-console >/dev/null
        make -j"$NCPU" build_libs >/dev/null
        make install_dev >/dev/null
    )
    rm -rf "$WORK"
    echo "==> Built static libcrypto.a + libssl.a for x86_64-w64-mingw32"
else
    echo "==> Reusing static libcrypto.a"
fi

echo "==> All Windows x86_64 dependencies ready in $WIN_DEPS!"
ls -lh "$PREFIX/lib/libopus.a" "$PREFIX/lib/libcrypto.a" "$ET_DIR/easytier-core.exe" "$HOST_DIR/sunshine.exe" "$SDL_DIR/x86_64-w64-mingw32/bin/SDL2.dll"
