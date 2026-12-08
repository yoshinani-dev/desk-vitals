#!/bin/sh
# ビルドして ~/Applications に置き、ログイン時に起動する LaunchAgent を登録して、すぐ起動する。
#   ./scripts/install.sh               インストール / 更新
#   ./scripts/install.sh --uninstall   自動起動を外してアプリを消す
#   SKIP_BUILD=1 ./scripts/install.sh  ビルドせず dist/ にあるもの（公証済みのものなど）を入れる
set -eu
cd "$(dirname "$0")/.."
LABEL=jp.co.yoshinani.desk-vitals
APP="$HOME/Applications/Desk Vitals.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [ "${1:-}" = "--uninstall" ]; then
    rm -rf "$PLIST" "$APP" "$HOME/Library/Application Support/DeskVitals"
    defaults delete "$LABEL" 2>/dev/null || true
    echo "removed"; exit 0
fi
[ "${SKIP_BUILD:-}" = 1 ] || ./scripts/build-app.sh
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
rm -rf "$APP"
ditto "dist/Desk Vitals.app" "$APP"
# ウィジェットをウィジェットギャラリーに出すため、LaunchServices に登録する
/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f "$APP"
sed -e "s|APP_BIN|$APP/Contents/MacOS/DeskVitals|" -e "s|LOG_PATH|$HOME/Library/Logs/DeskVitals.log|" \
    "Resources/$LABEL.plist" > "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed: $APP"
