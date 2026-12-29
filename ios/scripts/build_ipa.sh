#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$IOS_DIR/build"
DIST_DIR="$IOS_DIR/dist"
IPA_PATH="$DIST_DIR/Airwire.ipa"

if [ ! -d "$IOS_DIR/Frameworks/libopus.xcframework" ]; then
    echo "libopus.xcframework missing; building..."
    "$SCRIPT_DIR/build_libopus.sh"
fi

cd "$IOS_DIR"
xcodegen generate

rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$DIST_DIR"

xcodebuild \
    -project Airwire.xcodeproj \
    -scheme Airwire \
    -configuration Release \
    -sdk iphoneos \
    -arch arm64 \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build

APP_SRC="$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos/Airwire.app"
if [ ! -d "$APP_SRC" ]; then
    echo "ERROR: Built Airwire.app not found at $APP_SRC"
    exit 1
fi

STAGE_DIR="$BUILD_DIR/PayloadStage"
mkdir -p "$STAGE_DIR/Payload"
cp -R "$APP_SRC" "$STAGE_DIR/Payload/Airwire.app"

APP_DST="$STAGE_DIR/Payload/Airwire.app"
EXT_DST="$APP_DST/PlugIns/AirwireBroadcastExtension.appex"

# Ad-hoc sign with entitlements so TrollStore (CoreTrust) preserves App Groups
# and LiveContainer can re-sign cleanly without missing signature blobs.
if [ -d "$EXT_DST" ]; then
    codesign --force --sign - \
        --entitlements "$IOS_DIR/AirwireBroadcastExtension/AirwireBroadcastExtension.entitlements" \
        "$EXT_DST"
fi

codesign --force --sign - \
    --entitlements "$IOS_DIR/AirwireApp/AirwireApp.entitlements" \
    "$APP_DST"

(cd "$STAGE_DIR" && zip -qry "$IPA_PATH" Payload)

echo "Built $IPA_PATH ($(du -h "$IPA_PATH" | awk '{print $1}'))"
