#!/bin/sh
# Desk Vitals.app を ./dist に作り、アドホック署名する。
# SwiftPM を通さず swiftc で直接ビルドする（Command Line Tools の swift-package が壊れている環境でも通すため）。
set -eu
cd "$(dirname "$0")/.."
. scripts/env.sh
APP="dist/Desk Vitals.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 ${SDKROOT:+-sdk "$SDKROOT"} -target arm64-apple-macos14.0 \
    -module-name DeskVitals Sources/DeskVitals/*.swift -o "$APP/Contents/MacOS/DeskVitals"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "built: $APP"
