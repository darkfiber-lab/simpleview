#!/bin/bash
# Makes SimpleView the default app for common image formats (and optionally videos).
# Usage: scripts/make-default.sh [--videos] [path/to/SimpleView.app]
#   default app path: ~/Applications/SimpleView.app (run ./build.sh install first)
set -euo pipefail

VIDEOS=0
APP="$HOME/Applications/SimpleView.app"
for arg in "$@"; do
  case "$arg" in
    --videos) VIDEOS=1 ;;
    *) APP="$arg" ;;
  esac
done
[[ -d "$APP" ]] || { echo "App not found: $APP (run ./build.sh install first)"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/setdefault.swift" <<'SWIFT'
import AppKit
import UniformTypeIdentifiers

let app = URL(fileURLWithPath: CommandLine.arguments[1])
var extensions = ["jpg", "png", "heic", "heif", "gif", "tif", "webp", "bmp", "avif", "jxl"]
if CommandLine.arguments.count > 2 { extensions += ["mp4", "mov", "m4v", "mkv", "webm", "avi"] }

var types: [UTType] = []
for ext in extensions {
    if let t = UTType(filenameExtension: ext), !t.isDynamic, !types.contains(t) { types.append(t) }
}

var pending = types.count
var failed = false
for type in types {
    NSWorkspace.shared.setDefaultApplication(at: app, toOpenContentType: type) { error in
        DispatchQueue.main.async {
            if let error {
                print("  ✗ \(type.identifier): \(error.localizedDescription)")
                failed = true
            } else {
                print("  ✓ \(type.identifier)")
            }
            pending -= 1
        }
    }
}
while pending > 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
exit(failed ? 1 : 0)
SWIFT
swiftc -O -o "$TMP/setdefault" "$TMP/setdefault.swift"
echo "Setting $APP as the default for:"
if [[ $VIDEOS == 1 ]]; then "$TMP/setdefault" "$APP" videos; else "$TMP/setdefault" "$APP"; fi
