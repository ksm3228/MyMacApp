#!/bin/bash
# MyApp 최신 버전 설치: bash <(curl -sL https://github.com/ksm3228/MyMacApp/raw/main/scripts/update.sh)
set -euo pipefail
URL="https://github.com/ksm3228/MyMacApp/releases/latest/download/MyApp-macOS-arm64.zip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "최신 버전 내려받는 중…"
curl -fsSL "$URL" -o "$TMP/app.zip"
ditto -x -k "$TMP/app.zip" "$TMP"

pkill -x MyApp 2>/dev/null || true
sleep 1
rm -rf /Applications/MyApp.app
ditto "$TMP/MyApp.app" /Applications/MyApp.app
xattr -dr com.apple.quarantine /Applications/MyApp.app 2>/dev/null || true
open /Applications/MyApp.app

VER=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/MyApp.app/Contents/Info.plist)
echo "설치 완료: MyApp v$VER"
