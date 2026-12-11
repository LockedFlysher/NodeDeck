#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
APP_NAME="NodeDeck.app"
APP_PATH="$ROOT/dist/$APP_NAME"
UNIVERSAL="${UNIVERSAL:-0}"
INSTALL="${INSTALL:-0}"
HOST_APP="${HOST_APP:-$ROOT/.build/host/NodeDeckHost.app}"

cd "$ROOT"
mkdir -p "$ROOT/.build" "$ROOT/dist"
touch "$ROOT/.build/.metadata_never_index" "$ROOT/dist/.metadata_never_index"

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
if [[ -f "$ROOT/Cargo.toml" ]] && command -v cargo >/dev/null 2>&1; then
    echo "==> Building UniFFI Rust Core static library (nodedeck-ffi)..."
    (cd "$ROOT" && cargo build --release -p nodedeck-ffi)
fi

if [[ "$UNIVERSAL" == "1" ]]; then
    ARM_TRIPLE="arm64-apple-macosx14.0"
    INTEL_TRIPLE="x86_64-apple-macosx14.0"
    swift build -c "$CONFIG" --triple "$ARM_TRIPLE"
    ARM_BIN="$(swift build -c "$CONFIG" --triple "$ARM_TRIPLE" --show-bin-path)/NodeDeck"
    ARM_COPY="$ROOT/.build/NodeDeck-arm64"
    cp "$ARM_BIN" "$ARM_COPY"
    swift build -c "$CONFIG" --triple "$INTEL_TRIPLE"
    INTEL_BIN="$(swift build -c "$CONFIG" --triple "$INTEL_TRIPLE" --show-bin-path)/NodeDeck"
    ARM_BIN="$ARM_COPY"
else
    swift build -c "$CONFIG"
    ARM_BIN="$(swift build -c "$CONFIG" --show-bin-path)/NodeDeck"
    INTEL_BIN=""
fi

rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"

if [[ -n "$INTEL_BIN" ]]; then
    lipo -create "$ARM_BIN" "$INTEL_BIN" -output "$APP_PATH/Contents/MacOS/NodeDeck"
else
    cp "$ARM_BIN" "$APP_PATH/Contents/MacOS/NodeDeck"
fi
cp "$ROOT/Support/Info.plist" "$APP_PATH/Contents/Info.plist"

ICON_WORK="$ROOT/.build/nodedeck-icon"
ICONSET="$ICON_WORK/AppIcon.iconset"
MASTER="$ICON_WORK/AppIcon-1024.png"
rm -rf "$ICON_WORK"
mkdir -p "$ICONSET"

swift "$ROOT/scripts/make-icon.swift" "$MASTER"

for size in 16 32 64 128 256 512 1024; do
    if [[ "$size" == "16" ]]; then
        name="icon_16x16.png"
    elif [[ "$size" == "32" ]]; then
        name="icon_16x16@2x.png"
        sips -z 32 32 "$MASTER" --out "$ICONSET/icon_32x32.png" >/dev/null
    elif [[ "$size" == "64" ]]; then
        name="icon_32x32@2x.png"
    elif [[ "$size" == "128" ]]; then
        name="icon_128x128.png"
    elif [[ "$size" == "256" ]]; then
        name="icon_128x128@2x.png"
        sips -z 256 256 "$MASTER" --out "$ICONSET/icon_256x256.png" >/dev/null
    elif [[ "$size" == "512" ]]; then
        name="icon_256x256@2x.png"
        sips -z 512 512 "$MASTER" --out "$ICONSET/icon_512x512.png" >/dev/null
    else
        name="icon_512x512@2x.png"
    fi
    sips -z "$size" "$size" "$MASTER" --out "$ICONSET/$name" >/dev/null
done

iconutil -c icns "$ICONSET" -o "$APP_PATH/Contents/Resources/AppIcon.icns"

# Embed headless nodedeck-host directly inside NodeDeck.app/Contents/MacOS so:
# 1) NSBundle.mainBundle.bundleURL resolves to NodeDeck.app (required by UNUserNotificationCenter in Sunshine)
# 2) macOS TCC attributes Screen Recording & Accessibility directly to NodeDeck.app (single app in System Settings)
if [[ -d "$HOST_APP" && -x "$HOST_APP/Contents/MacOS/nodedeck-host" ]]; then
    cp "$HOST_APP/Contents/MacOS/nodedeck-host" "$APP_PATH/Contents/MacOS/nodedeck-host"
    chmod 0755 "$APP_PATH/Contents/MacOS/nodedeck-host"
    if [[ -d "$HOST_APP/Contents/MacOS/host-lib" ]]; then
        rm -rf "$APP_PATH/Contents/MacOS/host-lib"
        ditto "$HOST_APP/Contents/MacOS/host-lib" "$APP_PATH/Contents/MacOS/host-lib"
    fi
    if [[ -d "$HOST_APP/Contents/Resources/assets" ]]; then
        rm -rf "$APP_PATH/Contents/Resources/assets"
        ditto "$HOST_APP/Contents/Resources/assets" "$APP_PATH/Contents/Resources/assets"
    fi
fi

# Embed built-in EasyTier core, cli, and pure-Rust auto-sync mesh daemon if present
EASYTIER_BIN="${EASYTIER_BIN:-/usr/local/bin/easytier-core}"
EASYTIER_CLI_BIN="${EASYTIER_CLI_BIN:-/usr/local/bin/easytier-cli}"
if [[ -x "$EASYTIER_BIN" ]]; then
    mkdir -p "$APP_PATH/Contents/Helpers"
    cp "$EASYTIER_BIN" "$APP_PATH/Contents/Helpers/easytier-core"
    chmod 0755 "$APP_PATH/Contents/Helpers/easytier-core"
fi
if [[ -x "$EASYTIER_CLI_BIN" ]]; then
    mkdir -p "$APP_PATH/Contents/Helpers"
    cp "$EASYTIER_CLI_BIN" "$APP_PATH/Contents/Helpers/easytier-cli"
    chmod 0755 "$APP_PATH/Contents/Helpers/easytier-cli"
fi
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"
if [[ -f "$ROOT/Cargo.toml" ]] && command -v cargo >/dev/null 2>&1; then
    (cd "$ROOT" && cargo build --release -p nodedeck-mesh-daemon)
    mkdir -p "$APP_PATH/Contents/Helpers"
    cp "$ROOT/target/release/nodedeck-mesh-daemon" "$APP_PATH/Contents/Helpers/nodedeck-mesh-daemon"
    chmod 0755 "$APP_PATH/Contents/Helpers/nodedeck-mesh-daemon"
fi

# Pick a stable code-signing identity so macOS TCC (Screen Recording / Accessibility / Keychain)
# recognizes future upgrades as the same app instead of invalidating cdhash on every build.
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
    echo "==> Signing NodeDeck.app with stable identity: $SIGN_IDENTITY (TCC permissions preserved across upgrades)"
    if [[ -d "$APP_PATH/Contents/MacOS/host-lib" ]]; then
        for lib in "$APP_PATH/Contents/MacOS/host-lib"/*.dylib(N); do
            codesign --force --sign "$SIGN_IDENTITY" "$lib"
        done
    fi
    if [[ -x "$APP_PATH/Contents/MacOS/nodedeck-host" ]]; then
        codesign --force --sign "$SIGN_IDENTITY" "$APP_PATH/Contents/MacOS/nodedeck-host"
    fi
    if [[ -d "$APP_PATH/Contents/Helpers" ]]; then
        for helper in "$APP_PATH/Contents/Helpers"/*(N); do
            [[ -f "$helper" ]] && codesign --force --sign "$SIGN_IDENTITY" "$helper"
        done
    fi
    codesign --force --sign "$SIGN_IDENTITY" "$APP_PATH"
else
    echo "==> WARNING: No persistent code signing certificate found; falling back to ad-hoc signing."
    echo "    Run 'zsh scripts/setup-macos-signing.sh' once so macOS never asks to re-authorize after upgrades."
    codesign --force --deep --sign - "$APP_PATH"
fi
codesign -dr - "$APP_PATH" 2>&1 | head -n 2 || true

ARTIFACT_DIR="$ROOT/artifacts"
if [[ "$UNIVERSAL" == "1" ]]; then
    ARTIFACT_PATH="$ARTIFACT_DIR/NodeDeck-macos-universal.zip"
else
    ARTIFACT_PATH="$ARTIFACT_DIR/NodeDeck-macos-arm64.zip"
fi
mkdir -p "$ARTIFACT_DIR"
rm -f "$ARTIFACT_PATH" "$ARTIFACT_DIR/NodeDeck-macos-universal.zip"
ditto -c -k --norsrc --keepParent "$APP_PATH" "$ARTIFACT_PATH"
(cd "$ARTIFACT_DIR" && shasum -a 256 *.zip *.deb *.apk 2>/dev/null > SHA256SUMS.txt || shasum -a 256 "$(basename "$ARTIFACT_PATH")" > SHA256SUMS.txt)

if [[ "$INSTALL" == "1" ]]; then
    LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    "$LSREG" -u "$APP_PATH" 2>/dev/null || true
    rm -rf "/Applications/$APP_NAME"
    mv "$APP_PATH" "/Applications/$APP_NAME"
    "$LSREG" -f "/Applications/$APP_NAME" 2>/dev/null || true
    printf '/Applications/%s\n' "$APP_NAME"
else
    printf '%s\n' "$APP_PATH"
fi
