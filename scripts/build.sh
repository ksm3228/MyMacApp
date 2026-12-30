#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist/MyApp.app"
rm -rf "$DIST" && mkdir -p "$DIST/Contents/MacOS"
FW="-framework AppKit -framework SwiftUI -framework IOKit -framework ServiceManagement -framework CoreWLAN -framework CoreLocation -framework SystemConfiguration"
OBJ="$(mktemp -d)"
# 유니버설: Apple Silicon + 인텔 맥
for ARCH in arm64 x86_64; do
  swiftc -O -parse-as-library -target $ARCH-apple-macos12 $FW "$ROOT"/Sources/*.swift -o "$OBJ/MyApp-$ARCH"
done
lipo -create "$OBJ/MyApp-arm64" "$OBJ/MyApp-x86_64" -output "$DIST/Contents/MacOS/MyApp"
lipo -info "$DIST/Contents/MacOS/MyApp"
cp "$ROOT/Info.plist" "$DIST/Contents/"
if [ -f "$ROOT/assets/icon.png" ]; then
  mkdir -p "$DIST/Contents/Resources"
  SET="$(mktemp -d)/AppIcon.iconset"; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ROOT/assets/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    d=$((s*2)); sips -z $d $d "$ROOT/assets/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$DIST/Contents/Resources/AppIcon.icns"
fi
codesign --force --sign "${SIGN_ID:--}" "$DIST"
echo "완료: $DIST"
