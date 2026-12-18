#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"
app="$PWD/build/TileSift.app"
iconset="$PWD/build/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$double" "$double" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns "$iconset" --output "$app/Contents/Resources/AppIcon.icns"
xcrun swiftc -O -target "$(uname -m)-apple-macos14.0" Sources/*.swift -o "$app/Contents/MacOS/TileSift"
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign "${DRIVE_CLEANER_SIGNING_IDENTITY:--}" "$app"
print -r -- "$app"
