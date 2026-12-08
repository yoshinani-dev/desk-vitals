#!/bin/sh
# Windows 用のエージェント（windows-agent/）を dist/ にビルドする。Go 1.22 以降が要る（外部のモジュールは使わない）。
set -eu
cd "$(dirname "$0")/../windows-agent"
for arch in amd64 arm64; do
    GOOS=windows GOARCH=$arch CGO_ENABLED=0 go build -trimpath -ldflags "-s -w -H windowsgui" \
        -o "../dist/desk-vitals-agent-$arch.exe" .
    echo "built: dist/desk-vitals-agent-$arch.exe"
done
