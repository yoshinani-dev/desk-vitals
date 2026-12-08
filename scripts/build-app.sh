#!/bin/sh
# Desk Vitals.app（ウィジェット入り）を ./dist に作って署名する。
# SwiftPM を通さず swiftc で直接ビルドする（Command Line Tools の swift-package が壊れている環境でも通すため）。
# 署名は既定でアドホック。SIGN_IDENTITY に証明書の名前を入れると、その証明書で署名する。
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
SIGN="${SIGN_IDENTITY:--}"
APP="dist/Desk Vitals.app"
APPEX="$APP/Contents/PlugIns/DeskVitalsWidget.appex"
SWIFTC="swiftc -O -swift-version 5 ${SDKROOT:+-sdk $SDKROOT} -target arm64-apple-macos14.0"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APPEX/Contents/MacOS"

$SWIFTC -module-name DeskVitals Sources/DeskVitals/*.swift -o "$APP/Contents/MacOS/DeskVitals"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# ウィジェット（WidgetKit の拡張）。常駐アプリと共有するのは WidgetSnapshot.swift だけ。
$SWIFTC -parse-as-library -application-extension -module-name DeskVitalsWidget \
    Sources/DeskVitalsWidget/*.swift Sources/DeskVitals/WidgetSnapshot.swift \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$APPEX/Contents/MacOS/DeskVitalsWidget"
cp Resources/Widget-Info.plist "$APPEX/Contents/Info.plist"

# Developer ID で署名するときは、公証（notarization）に必要な hardened runtime とタイムスタンプを付ける
OPTS=""
if [ "$SIGN" != "-" ] && security find-identity -v -p codesigning | grep -F "$SIGN" | grep -q "Developer ID Application"; then
    OPTS="--options runtime --timestamp"
fi
codesign --force $OPTS --sign "$SIGN" --entitlements Resources/Widget.entitlements "$APPEX"
codesign --force $OPTS --sign "$SIGN" "$APP"
echo "built: $APP"
