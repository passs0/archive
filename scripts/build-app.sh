#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

SDK_VER="$(xcrun --show-sdk-version)"
swift build -c release -Xswiftc -Osize -Xlinker -dead_strip -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER"
BIN_PATH="$(swift build -c release --show-bin-path)"

APP_DIR="$ROOT_DIR/Archive.app"
QL_DIR="$APP_DIR/Contents/PlugIns/ArchiveQuickLook.appex"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
mkdir -p "$QL_DIR/Contents/MacOS" "$QL_DIR/Contents/Resources"

cp "$BIN_PATH/Archive" "$APP_DIR/Contents/MacOS/Archive"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
strip -rSTx "$APP_DIR/Contents/MacOS/Archive"

xcrun swiftc \
    -target arm64-apple-macos14.0 \
    "$BIN_PATH/ArchiveQuickLook.o" \
    "$BIN_PATH/ArchiveCore.o" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -Xlinker -dead_strip \
    -framework Foundation \
    -framework AppKit \
    -framework SwiftUI \
    -framework Quartz \
    -framework QuickLookUI \
    -framework Security \
    -o "$QL_DIR/Contents/MacOS/ArchiveQuickLook"
cp "$ROOT_DIR/Resources/QuickLook-Info.plist" "$QL_DIR/Contents/Info.plist"
strip -rSTx "$QL_DIR/Contents/MacOS/ArchiveQuickLook"

xcrun actool "$ROOT_DIR/Resources/Archive.icon" \
    --compile "$APP_DIR/Contents/Resources" \
    --app-icon Archive \
    --output-partial-info-plist /dev/null \
    --platform macosx \
    --minimum-deployment-target 14.0 >/dev/null

codesign --force --sign - --entitlements "$ROOT_DIR/Resources/QuickLook.entitlements" "$QL_DIR"
codesign --force --sign - "$APP_DIR"

echo "Built $APP_DIR ($(du -sh "$APP_DIR" | cut -f1))"
