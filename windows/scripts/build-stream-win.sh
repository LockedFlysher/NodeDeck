#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

WIN_DEPS="$ROOT/.build/win-deps"
PREFIX="$WIN_DEPS/x86_64"
SDL_DIR="$WIN_DEPS/sdl2/x86_64-w64-mingw32"
FF_DIR="$WIN_DEPS/ffmpeg"
OUT_DIR="$ROOT/.build/win-out"
OBJ_DIR="$ROOT/.build/win-stream-obj"
CC="x86_64-w64-mingw32-gcc"
NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

mkdir -p "$OUT_DIR" "$OBJ_DIR"

CFLAGS=(
    -O2 -Wall -Wno-unused-function -Wno-deprecated-declarations
    -DWIN32 -D_WIN32 -DWIN32_LEAN_AND_MEAN -D_WIN32_WINNT=0x0A00 -D__USE_MINGW_ANSI_STDIO=1 -DHAS_QOS_FLOWID -DHAS_PQOS_FLOWID
    -I"$ROOT/Sources/CMoonlightCommon/include"
    -I"$ROOT/Sources/CMoonlightCommon/src"
    -I"$ROOT/Sources/CMoonlightCommon/enet/include"
    -I"$ROOT/Sources/CMoonlightCommon/nanors"
    -I"$ROOT/Sources/CMoonlightCommon/nanors/deps/obl"
    -I"$ROOT/linux"
    -I"$ROOT/windows"
    -I"$SDL_DIR/include"
    -I"$FF_DIR/include"
    -I"$PREFIX/include"
)

# Collect CMoonlightCommon C sources (same set as macOS/Linux/iOS, excluding Unix-only enet/unix.c)
SRCS=()
for f in "$ROOT/Sources/CMoonlightCommon/src"/*.c; do
    base="$(basename "$f")"
    [[ "$base" == "SunshineCryptoBridge.c" ]] && continue
    SRCS+=("$f")
done
for f in "$ROOT/Sources/CMoonlightCommon/enet"/*.c; do
    base="$(basename "$f")"
    [[ "$base" == "unix.c" ]] && continue
    SRCS+=("$f")
done
SRCS+=(
    "$ROOT/Sources/CMoonlightCommon/nanors/rs.c"
    "$ROOT/Sources/CMoonlightCommon/nanors/deps/obl/oblas_common.c"
    "$ROOT/Sources/CMoonlightCommon/nanors/deps/obl/oblas_lite.c"
    "$ROOT/linux/nodedeck_stream.c"
)

echo "==> Compiling ${#SRCS[@]} C translation units for nodedeck-stream.exe (x86_64-w64-mingw32)..."
OBJS=()
PIDS=()
for src in "${SRCS[@]}"; do
    rel="${src#$ROOT/}"
    obj="$OBJ_DIR/${rel//\//_}.o"
    OBJS+=("$obj")
    if [[ ! -f "$obj" || "$src" -nt "$obj" ]]; then
        "$CC" "${CFLAGS[@]}" -c "$src" -o "$obj" &
        PIDS+=($!)
        while [[ "$(jobs -r | wc -l)" -ge "$NCPU" ]]; do sleep 0.05; done
    fi
done
for pid in "${PIDS[@]+"${PIDS[@]}"}"; do
    wait "$pid"
done

echo "==> Compiling native GDI+ anti-aliased HUD (win_hud.cpp)..."
WIN_HUD_OBJ="$OBJ_DIR/windows_win_hud.cpp.o"
x86_64-w64-mingw32-g++ -O2 -std=c++17 -fno-exceptions -fno-rtti -Wall -Wno-deprecated-declarations \
    -DWIN32 -D_WIN32 -D_WIN32_WINNT=0x0A00 \
    -I"$ROOT/windows" -I"$SDL_DIR/include" \
    -c "$ROOT/windows/win_hud.cpp" -o "$WIN_HUD_OBJ"

echo "==> Compiling Windows icon/manifest/version resource for nodedeck-stream.exe..."
RES_OBJ="$OBJ_DIR/nodedeck_stream_res.o"
x86_64-w64-mingw32-windres \
    -I"$ROOT/windows/assets" \
    -i "$ROOT/windows/assets/nodedeck_stream.rc" \
    -O coff \
    -o "$RES_OBJ"

echo "==> Linking nodedeck-stream.exe..."
# MinGW links directly against FFmpeg DLLs in $FF_DIR/bin (avcodec-*.dll, avutil-*.dll, swscale-*.dll)
AVCODEC_DLL="$(ls "$FF_DIR"/bin/avcodec-*.dll | head -n 1)"
AVUTIL_DLL="$(ls "$FF_DIR"/bin/avutil-*.dll | head -n 1)"
SWSCALE_DLL="$(ls "$FF_DIR"/bin/swscale-*.dll | head -n 1)"

"$CC" -O2 -mwindows -Wl,--dynamicbase,--nxcompat,--high-entropy-va -o "$OUT_DIR/nodedeck-stream.exe" \
    "${OBJS[@]}" "$WIN_HUD_OBJ" "$RES_OBJ" \
    "$SDL_DIR/lib/libSDL2.dll.a" \
    "$AVCODEC_DLL" "$AVUTIL_DLL" "$SWSCALE_DLL" \
    "$PREFIX/lib/libopus.a" \
    "$PREFIX/lib/libcrypto.a" \
    -lgdiplus -lws2_32 -liphlpapi -lwinmm -lcrypt32 -lbcrypt -lole32 -luuid -lsetupapi -lversion -limm32 -lgdi32 -luser32 -lshell32 -ladvapi32 \
    -static-libgcc -lm

ls -lh "$OUT_DIR/nodedeck-stream.exe"
