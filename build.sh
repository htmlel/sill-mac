#!/bin/sh
# Builds build/Sill.app and runs the self-test.
set -e
cd "$(dirname "$0")"
APP=build/Sill.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library main.swift Tray.swift -o "$APP/Contents/MacOS/Sill"
cp Info.plist "$APP/Contents/"
# Icon: icon.swift draws the 1024px PNG, sips makes the sizes, iconutil packs them
I=build/Sill.iconset; rm -rf "$I"; mkdir -p "$I" "$APP/Contents/Resources"
swiftc icon.swift -o build/mkicon && build/mkicon "$I/icon_512x512@2x.png"
for n in 16 32 128 256 512; do
  sips -z $n $n "$I/icon_512x512@2x.png" --out "$I/icon_${n}x${n}.png" >/dev/null
  [ $n = 512 ] || sips -z $((n*2)) $((n*2)) "$I/icon_512x512@2x.png" --out "$I/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$I" -o "$APP/Contents/Resources/Sill.icns"
# Apple Development cert when there is one, so Accessibility / Screen Recording grants survive rebuilds
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force -s "${ID:--}" "$APP"
"$APP/Contents/MacOS/Sill" --selftest

# Install the fresh build in Applications
# Copied next to it first and swapped in, so the taskbar never catches a half-copied app (it showed a blank icon)
rm -rf "/Applications/.Sill.new" && ditto "$APP" "/Applications/.Sill.new" && rm -rf "/Applications/Sill.app" && mv "/Applications/.Sill.new" "/Applications/Sill.app"
