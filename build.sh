#!/bin/bash
# Builds SimpleView.app (native Swift/AppKit). Usage: ./build.sh [install]
#   install  also copies the app to ~/Applications
set -euo pipefail
cd "$(dirname "$0")"

APP=build/SimpleView.app
ARCH=$(uname -m)

# App icon: (re)render app/AppIcon.icns when the icon script is newer than it.
ICON=app/AppIcon.icns
if [[ ! -f "$ICON" || app/make_icon.swift -nt "$ICON" ]]; then
  TMP=$(mktemp -d)
  swiftc -O -o "$TMP/make_icon" app/make_icon.swift
  "$TMP/make_icon" "$TMP/icon_1024.png" >/dev/null
  SET="$TMP/AppIcon.iconset"
  mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$ICON"
  rm -rf "$TMP"
  echo "Rendered $ICON"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp app/Info.plist "$APP/Contents/Info.plist"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -swift-version 5 \
  -target "$ARCH-apple-macos13.0" \
  -o "$APP/Contents/MacOS/SimpleView" \
  app/main.swift

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/SimpleView.app"
  cp -R "$APP" "$HOME/Applications/"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$HOME/Applications/SimpleView.app"
  echo "Installed to ~/Applications/SimpleView.app"
fi
