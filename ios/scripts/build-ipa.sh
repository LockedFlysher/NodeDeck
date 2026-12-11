#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IOS_DIR="$ROOT/ios"
DERIVED="$ROOT/.build/ios-derived"
PAYLOAD_WORK="$ROOT/.build/ios-ipa-stage"
ARTIFACT_DIR="$ROOT/artifacts"
IPA_NAME="NodeDeck-ios-arm64.ipa"
IPA_PATH="$ARTIFACT_DIR/$IPA_NAME"
DEPLOY="${DEPLOY:-0}"
DEVICE_ID="${DEVICE_ID:-}"
LC_BUNDLE_ID="${LC_BUNDLE_ID:-}"

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

echo "==> Step 1: Ensure iOS arm64 static dependencies (libcrypto.a, libopus.a, libnodedeck_easytier_ios.a, libnodedeck_ffi_ios.a)"
"$IOS_DIR/scripts/build-deps-ios.sh"
"$IOS_DIR/scripts/build-easytier-ios.sh"
"$IOS_DIR/scripts/build-uniffi-ios.sh"

echo "==> Step 2: Generate Xcode project with xcodegen"
(cd "$IOS_DIR" && xcodegen generate --spec project.yml)

echo "==> Step 3: Build NodeDeck.app for iphoneos (arm64, Release)"
rm -rf "$DERIVED"
xcodebuild \
    -project "$IOS_DIR/NodeDeckiOS.xcodeproj" \
    -scheme NodeDeck \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build

APP_PATH="$DERIVED/Build/Products/Release-iphoneos/NodeDeck.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: Built app not found at $APP_PATH" >&2
    exit 1
fi

echo "==> Step 4: Package $IPA_PATH"
rm -rf "$PAYLOAD_WORK" "$IPA_PATH"
mkdir -p "$PAYLOAD_WORK/Payload" "$ARTIFACT_DIR"
ditto "$APP_PATH" "$PAYLOAD_WORK/Payload/NodeDeck.app"
(cd "$PAYLOAD_WORK" && zip -qry "$IPA_PATH" Payload)

echo "==> Built IPA: $IPA_PATH"
ls -lh "$IPA_PATH"

if [[ "$DEPLOY" == "1" ]]; then
    echo "==> Step 5: Deploy to connected iPad LiveContainer"
    if [[ -z "$DEVICE_ID" ]]; then
        DEVICE_ID="$(xcrun devicectl list devices | awk '/(connected|available \(paired\))/ { for (i=1; i<=NF; i++) if ($i ~ /^[0-9A-Fa-f-]+$/ && length($i) >= 16) { print $i; exit } }')"
    fi
    if [[ -z "$DEVICE_ID" ]]; then
        echo "ERROR: No paired physical iOS/iPadOS device found via devicectl." >&2
        exit 1
    fi
    if [[ -z "$LC_BUNDLE_ID" ]]; then
        LC_BUNDLE_ID="$(xcrun devicectl device info apps --device "$DEVICE_ID" | awk '/com\.kdt\.livecontainer/ { for (i=1; i<=NF; i++) if ($i ~ /^com\.kdt\.livecontainer/) { print $i; exit } }')"
    fi
    if [[ -z "$LC_BUNDLE_ID" ]]; then
        echo "ERROR: LiveContainer not found on device $DEVICE_ID." >&2
        exit 1
    fi
    echo "    Device:        $DEVICE_ID"
    echo "    LiveContainer: $LC_BUNDLE_ID"
    xcrun devicectl device copy to \
        --device "$DEVICE_ID" \
        --domain-type appDataContainer \
        --domain-identifier "$LC_BUNDLE_ID" \
        --source "$IPA_PATH" \
        --destination "Documents/$IPA_NAME"
    xcrun devicectl device copy to \
        --device "$DEVICE_ID" \
        --domain-type appDataContainer \
        --domain-identifier "$LC_BUNDLE_ID" \
        --source "$IPA_PATH" \
        --destination "Documents/NodeDeck-ios-v2.2.0-ssh-mesh.ipa"
    echo "==> Pushed $IPA_NAME & NodeDeck-ios-v2.2.0-ssh-mesh.ipa to LiveContainer/Documents/ successfully!"
fi
