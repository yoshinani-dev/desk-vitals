# ビルドに使う開発ツールを決める（build-app.sh と install.sh から読み込む）。
# Xcode のライセンスに同意していない Mac では Xcode の swift が動かないので、
# Command Line Tools と、そのコンパイラに合う SDK を使う。
if ! xcrun swift --version >/dev/null 2>&1 || ! xcodebuild -license check >/dev/null 2>&1; then
    export DEVELOPER_DIR=/Library/Developer/CommandLineTools
    if [ -z "${SDKROOT:-}" ]; then
        for sdk in $(ls -d "$DEVELOPER_DIR"/SDKs/MacOSX[0-9]*.[0-9]*.sdk 2>/dev/null | sort -t X -k 3 -V -r); do
            if echo 'print(1)' | swiftc -sdk "$sdk" -typecheck - >/dev/null 2>&1; then
                export SDKROOT="$sdk"; break
            fi
        done
    fi
fi
