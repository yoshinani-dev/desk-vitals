#!/bin/sh
# Developer ID で署名し、Apple の公証（notarization）を通して、チケットを添付（staple）した配布用 zip を作る。
#
#   ./scripts/sign-and-notarize.sh "Developer ID Application: <名前> (<チームID>)" <notarytool のプロファイル名>
#
# 証明書はログインキーチェーンに、公証用のパスワードは本人が一度だけ
#   xcrun notarytool store-credentials <プロファイル名> --apple-id <Apple ID> --team-id <チームID>
# で保存しておく。このスクリプトはそれらを尋ねたり表示したりしない。
# できたものは dist/DeskVitals-<版>.zip と、その SHA-256。
set -eu
cd "$(dirname "$0")/.."
[ "$#" -eq 2 ] || { sed -n '2,10p' "$0"; exit 2; }
IDENTITY="$1"
PROFILE="$2"
case "$IDENTITY" in
    "Developer ID Application: "*) ;;
    *) echo "Developer ID Application の証明書を指定してください（Apple Development では配布できません）" >&2; exit 2 ;;
esac
. scripts/env.sh

SIGN_IDENTITY="$IDENTITY" ./scripts/build-app.sh
APP="dist/Desk Vitals.app"
codesign --verify --strict --deep --verbose=2 "$APP"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
ZIP="dist/DeskVitals-$VERSION.zip"   # GitHub のリリースは空白を . に変えるので、空白なしの名前にする
rm -f "$ZIP" dist/upload.zip

echo "== 公証に送る（Apple にアプリを送ります）"
ditto -c -k --keepParent "$APP" dist/upload.zip
xcrun notarytool submit dist/upload.zip --keychain-profile "$PROFILE" --wait --output-format json > dist/notarize.json
STATUS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' dist/notarize.json)
ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' dist/notarize.json)
[ -n "$ID" ] && xcrun notarytool log "$ID" --keychain-profile "$PROFILE" dist/notarize-log.json >/dev/null || true
rm -f dist/upload.zip
if [ "$STATUS" != "Accepted" ]; then echo "公証の結果: $STATUS（dist/notarize-log.json を見てください）" >&2; exit 1; fi

echo "== チケットを添付"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=4 "$APP" 2>&1 | tee dist/gatekeeper.txt
grep -q "source=Notarized Developer ID" dist/gatekeeper.txt || { echo "Gatekeeper が受け付けません" >&2; exit 1; }

ditto -c -k --keepParent "$APP" "$ZIP"
(cd dist && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
echo "== できたもの: $ZIP"
cat "$ZIP.sha256"
