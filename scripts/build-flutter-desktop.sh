#!/usr/bin/env bash
set -euo pipefail

# Unified Desktop Build Script for NodeDeck v4.0 (Flutter UI + Rust nodedeck-engine + Native Streamer)
# Usage:
#   bash scripts/build-flutter-desktop.sh macos
#   bash scripts/build-flutter-desktop.sh linux
#   bash scripts/build-flutter-desktop.sh windows   (run on Windows with Flutter + Rust installed)

TARGET="${1:-$(uname -s | tr '[:upper:]' '[:lower:]')}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/flutter/apps/nodedeck_flutter"
OUT_DIR="$ROOT/dist/flutter-$TARGET"

export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"

case "$TARGET" in
  darwin|macos)
    echo "=== [1/4] Building unified Rust engine (nodedeck-engine) for macOS ==="
    (cd "$ROOT" && cargo build --release -p nodedeck-engine -p nodedeck-mesh-daemon)

    echo "=== [2/4] Building standalone VideoToolbox streamer (nodedeck-stream) ==="
    (cd "$ROOT" && swift build -c release --product nodedeck-stream)

    echo "=== [3/4] Building Flutter macOS Release App ==="
    (cd "$APP_DIR" && flutter pub get && flutter build macos --release)

    echo "=== [4/4] Assembling self-contained NodeDeck-Flutter.app ==="
    BUILT_APP="$APP_DIR/build/macos/Build/Products/Release/NodeDeck.app"
    DEST_APP="$ROOT/dist/NodeDeck-Flutter.app"
    rm -rf "$DEST_APP"
    mkdir -p "$ROOT/dist"
    ditto "$BUILT_APP" "$DEST_APP"
    mkdir -p "$DEST_APP/Contents/Helpers"

    cp "$ROOT/target/release/nodedeck-engine" "$DEST_APP/Contents/MacOS/nodedeck-engine"
    chmod 0755 "$DEST_APP/Contents/MacOS/nodedeck-engine"
    if [[ -x "$ROOT/target/release/nodedeck-ctl" ]]; then
      cp "$ROOT/target/release/nodedeck-ctl" "$DEST_APP/Contents/MacOS/nodedeck-ctl"
      chmod 0755 "$DEST_APP/Contents/MacOS/nodedeck-ctl"
    fi
    cp "$ROOT/.build/release/nodedeck-stream" "$DEST_APP/Contents/MacOS/nodedeck-stream"
    chmod 0755 "$DEST_APP/Contents/MacOS/nodedeck-stream"
    cp "$ROOT/target/release/nodedeck-mesh-daemon" "$DEST_APP/Contents/Helpers/nodedeck-mesh-daemon"
    chmod 0755 "$DEST_APP/Contents/Helpers/nodedeck-mesh-daemon"

    HOST_APP="${HOST_APP:-$ROOT/.build/host/NodeDeckHost.app}"
    if [[ -d "$HOST_APP" && -x "$HOST_APP/Contents/MacOS/nodedeck-host" ]]; then
      cp "$HOST_APP/Contents/MacOS/nodedeck-host" "$DEST_APP/Contents/MacOS/nodedeck-host"
      chmod 0755 "$DEST_APP/Contents/MacOS/nodedeck-host"
      [[ -d "$HOST_APP/Contents/MacOS/host-lib" ]] && ditto "$HOST_APP/Contents/MacOS/host-lib" "$DEST_APP/Contents/MacOS/host-lib"
      [[ -d "$HOST_APP/Contents/Resources/assets" ]] && ditto "$HOST_APP/Contents/Resources/assets" "$DEST_APP/Contents/Resources/assets"
    fi
    for bin in /usr/local/bin/easytier-core /usr/local/bin/easytier-cli; do
      if [[ -x "$bin" ]]; then
        cp "$bin" "$DEST_APP/Contents/Helpers/$(basename "$bin")"
        chmod 0755 "$DEST_APP/Contents/Helpers/$(basename "$bin")"
      fi
    done

    # Sign with persistent local signing identity if available
    SIGN_IDENTITY="${SIGN_IDENTITY:-}"
    if [[ -z "$SIGN_IDENTITY" ]]; then
      VALID_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
      for pat in "Developer ID Application:" "Apple Development:" "NodeDeck Local Signing"; do
        MATCH="$(printf '%s\n' "$VALID_IDS" | awk -F'"' -v p="$pat" 'index($2, p) > 0 { print $2; exit }')"
        if [[ -n "$MATCH" ]]; then
          SIGN_IDENTITY="$MATCH"
          break
        fi
      done
    fi
    if [[ -n "$SIGN_IDENTITY" ]]; then
      echo "==> Signing $DEST_APP with $SIGN_IDENTITY"
      for f in "$DEST_APP/Contents/MacOS/nodedeck-engine" "$DEST_APP/Contents/MacOS/nodedeck-ctl" "$DEST_APP/Contents/MacOS/nodedeck-stream" "$DEST_APP/Contents/MacOS/nodedeck-host" "$DEST_APP/Contents/Helpers/"*; do
        [[ -f "$f" ]] && codesign --force --sign "$SIGN_IDENTITY" "$f"
      done
      if [[ -d "$DEST_APP/Contents/MacOS/host-lib" ]]; then
        for lib in "$DEST_APP/Contents/MacOS/host-lib/"*.dylib; do
          [[ -f "$lib" ]] && codesign --force --sign "$SIGN_IDENTITY" "$lib"
        done
      fi
      codesign --force --deep --sign "$SIGN_IDENTITY" "$DEST_APP"
    fi
    echo "DONE: $DEST_APP"
    ;;

  linux)
    echo "=== [1/3] Building unified Rust engine (nodedeck-engine) for Linux ==="
    (cd "$ROOT" && cargo build --release -p nodedeck-engine -p nodedeck-mesh-daemon)

    echo "=== [2/3] Building Flutter Linux Release Bundle ==="
    (cd "$APP_DIR" && flutter pub get && flutter build linux --release)

    echo "=== [3/3] Staging Linux Flutter + Engine bundle in $OUT_DIR ==="
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    cp -a "$APP_DIR/build/linux/x64/release/bundle/." "$OUT_DIR/"
    cp "$ROOT/target/release/nodedeck-engine" "$OUT_DIR/nodedeck-engine"
    [[ -x "$ROOT/target/release/nodedeck-ctl" ]] && cp "$ROOT/target/release/nodedeck-ctl" "$OUT_DIR/nodedeck-ctl"
    cp "$ROOT/target/release/nodedeck-mesh-daemon" "$OUT_DIR/nodedeck-mesh-daemon"
    [[ -x "$ROOT/.build/nodedeck-stream" ]] && cp "$ROOT/.build/nodedeck-stream" "$OUT_DIR/nodedeck-stream"
    echo "DONE: $OUT_DIR"
    ;;

  windows|mingw*|msys*|cygwin*)
    echo "=== [1/3] Building unified Rust engine (nodedeck-engine.exe) for Windows ==="
    (cd "$ROOT" && cargo build --release -p nodedeck-engine -p nodedeck-mesh-daemon)

    echo "=== [2/3] Building Flutter Windows Release Bundle ==="
    (cd "$APP_DIR" && flutter pub get && flutter build windows --release)

    echo "=== [3/3] Staging Windows Flutter + Engine bundle in $OUT_DIR ==="
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR"
    cp -a "$APP_DIR/build/windows/x64/runner/Release/." "$OUT_DIR/"
    cp "$ROOT/target/release/nodedeck-engine.exe" "$OUT_DIR/nodedeck-engine.exe"
    cp "$ROOT/target/release/nodedeck-mesh-daemon.exe" "$OUT_DIR/nodedeck-mesh-daemon.exe"
    [[ -f "$ROOT/.build/win-out/nodedeck-stream.exe" ]] && cp "$ROOT/.build/win-out/nodedeck-stream.exe" "$OUT_DIR/nodedeck-stream.exe"
    echo "DONE: $OUT_DIR"
    ;;

  *)
    echo "Unsupported target: $TARGET (expected macos | linux | windows)" >&2
    exit 1
    ;;
esac
