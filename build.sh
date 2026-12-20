#!/bin/bash
# Builds SimpleView.app (native Swift/AppKit). Usage: ./build.sh [install]
#   install  also copies the app to ~/Applications
#
# Environment:
#   VERSION=1.2.3       stamp this version into the app (default: the one in app/Info.plist).
#                       Pre-release suffixes (1.2.3-rc1, 1.2.3-pre.4+abc123) are allowed.
#   UNIVERSAL=1         build for both Apple silicon and Intel (default: this Mac only)
set -euo pipefail
cd "$(dirname "$0")"

APP=build/SimpleView.app
VERSION=${VERSION:-}
case "${VERSION}" in
  *[!0-9A-Za-z.+-]*) echo "Invalid version string: ${VERSION}"; exit 1 ;;
esac
if [[ "${UNIVERSAL:-0}" == 1 ]]; then
  ARCHS=(arm64 x86_64)
else
  ARCHS=("$(uname -m)")
fi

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

if [[ -n "$VERSION" ]]; then
  # macOS wants plain numbers in the bundle versions; the full string (with any
  # pre-release suffix) is kept in SimpleViewBuildVersion.
  BASE=${VERSION%%[-+]*}
  PLIST="$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $BASE" "$PLIST"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BASE" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :SimpleViewBuildVersion string $VERSION" "$PLIST"
fi

SLICES=()
for arch in "${ARCHS[@]}"; do
  mkdir -p "build/$arch"
  swiftc -O -swift-version 5 \
    -target "$arch-apple-macos13.0" \
    -o "build/$arch/SimpleView" \
    app/main.swift
  SLICES+=("build/$arch/SimpleView")
done
lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/SimpleView"

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/SimpleView")${VERSION:+, version $VERSION})"

if [[ "${1:-}" == "install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/SimpleView.app"
  cp -R "$APP" "$HOME/Applications/"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$HOME/Applications/SimpleView.app"
  echo "Installed to ~/Applications/SimpleView.app"
fi
