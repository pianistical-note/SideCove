#!/bin/bash
set -euo pipefail

# Resolve the directory containing this .command script
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_PATH="$SCRIPT_DIR/SideCove.xcodeproj"
SCHEME="SideCove"
CONFIGURATION="Release"
APP_NAME="SideCove.app"

OUTPUT_DIR="$SCRIPT_DIR/build"
IPA_NAME="SideCove.ipa"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/SideCove-IPA.XXXXXX")"
ARCHIVE_PATH="$WORK_DIR/SideCove.xcarchive"
PAYLOAD_DIR="$WORK_DIR/Payload"

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "========================================"
echo "  SideCove IPA Builder"
echo "========================================"
echo "Project:       $PROJECT_PATH"
echo "Scheme:        $SCHEME ($CONFIGURATION)"
echo "Output:        $IPA_PATH"
echo ""

if [ ! -d "$PROJECT_PATH" ]; then
    echo "Error: Could not find SideCove.xcodeproj at $PROJECT_PATH"
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

echo "[1/3] Archiving $SCHEME for iOS (unsigned Release)..."
XCODEBUILD_CMD=(
    xcodebuild archive
    -project "$PROJECT_PATH"
    -scheme "$SCHEME"
    -configuration "$CONFIGURATION"
    -sdk iphoneos
    -destination "generic/platform=iOS"
    -archivePath "$ARCHIVE_PATH"
    CODE_SIGNING_ALLOWED=NO
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGN_IDENTITY=""
    DEVELOPMENT_TEAM=""
)

if command -v xcbeautify >/dev/null 2>&1; then
    "${XCODEBUILD_CMD[@]}" | xcbeautify
else
    "${XCODEBUILD_CMD[@]}" -quiet
fi

APP_PATH="$ARCHIVE_PATH/Products/Applications/$APP_NAME"
if [ ! -d "$APP_PATH" ]; then
    echo "Error: Expected app bundle not found at $APP_PATH"
    exit 1
fi

echo "[2/3] Assembling Payload..."
mkdir -p "$PAYLOAD_DIR"
ditto "$APP_PATH" "$PAYLOAD_DIR/$APP_NAME"

# Remove any leftover code signature or provisioning profile for clean sideloading
rm -rf "$PAYLOAD_DIR/$APP_NAME/_CodeSignature"
rm -f "$PAYLOAD_DIR/$APP_NAME/embedded.mobileprovision"

echo "[3/3] Packaging $IPA_NAME..."
rm -f "$IPA_PATH"
(
    cd "$WORK_DIR"
    zip -qry "$IPA_PATH" Payload
)

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Info.plist" 2>/dev/null || echo "unknown")"
APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Info.plist" 2>/dev/null || echo "unknown")"
IPA_SIZE="$(du -h "$IPA_PATH" | awk '{print $1}')"

echo ""
echo "========================================"
echo "  Build Succeeded!"
echo "========================================"
echo "Version: $APP_VERSION ($APP_BUILD)"
echo "Size:    $IPA_SIZE"
echo "IPA:     $IPA_PATH"
echo ""

# Reveal the generated .ipa in Finder
open -R "$IPA_PATH"
