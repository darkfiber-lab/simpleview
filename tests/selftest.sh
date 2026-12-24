#!/bin/bash
# Smoke test: generates sample media, builds SimpleView with -D SELFTEST, and lets it drive
# its own UI through every feature (navigation, zoom, video + ffmpeg fallback, trash/undo,
# folder watching, wrap-around). A window appears briefly while it runs.
#
# Requires ffmpeg (with libx264 and libvpx). Note: the trash/undo step really moves one
# generated test file to your Trash and straight back again.
set -euo pipefail
cd "$(dirname "$0")/.."

command -v ffmpeg >/dev/null || { echo "ffmpeg is required: brew install ffmpeg"; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
MEDIA="$WORK/media"
mkdir -p "$MEDIA"

echo "Generating test media…"
ff() { ffmpeg -nostdin -v error -y "$@"; }
ff -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 -t 3 \
   -c:v libx264 -pix_fmt yuv420p -c:a aac "$MEDIA/clip_h264.mp4"
ff -i "$MEDIA/clip_h264.mp4" -c copy "$MEDIA/clip_remux.mkv"
ff -f lavfi -i testsrc=size=640x360:rate=30 -f lavfi -i sine=frequency=660 -t 2 \
   -c:v libvpx-vp9 -b:v 500k -deadline realtime -c:a libopus "$MEDIA/clip_vp9.webm"
ff -f lavfi -i testsrc=size=320x240:rate=10 -t 1 "$MEDIA/anim.gif"
ff -f lavfi -i testsrc2=size=8000x6000 -frames:v 1 "$MEDIA/big.png"
ff -f lavfi -i smptebars=size=1200x800 -frames:v 1 "$MEDIA/IMG_2.jpg"
cp "$MEDIA/IMG_2.jpg" "$MEDIA/IMG_10.jpg"
sips -s format heic "$MEDIA/IMG_2.jpg" --out "$MEDIA/photo.heic" >/dev/null
echo junk > "$MEDIA/._IMG_2.jpg"   # AppleDouble file: must be ignored

echo "Building self-test binary…"
swiftc -O -swift-version 5 -D SELFTEST -target "$(uname -m)-apple-macos13.0" \
  -o "$WORK/SimpleView" app/main.swift

echo "Running…"
LOG="$WORK/log.txt"
"$WORK/SimpleView" "$MEDIA/IMG_2.jpg" > "$LOG" 2>&1 || true
grep -v '^ *[(),a-z]*$' "$LOG"

echo
fail=0
check() {  # check <description> <extended regex>
  if grep -Eq -- "$2" "$LOG"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}
reject() {  # reject <description> <extended regex>
  if grep -Eq -- "$2" "$LOG"; then echo "FAIL  $1"; fail=1; else echo "PASS  $1"; fi
}
reject "AppleDouble files are skipped"           '"\._'
check  "Finder sort order (IMG_2 before IMG_10)" 'IMG_2\.jpg", "IMG_10\.jpg'
reject "every item loads"                        '-> (timeout|status/error)'
check  "animated GIF has frames"                 'anim\.gif -> image .* frames=[1-9][0-9]'
check  "HEIC decodes"                            'photo\.heic -> image'
check  "MP4 plays natively"                      'clip_h264\.mp4 -> video ready in'
check  "MKV is remuxed and plays"                'clip_remux\.mkv -> video ready \(converted\)'
check  "WebM/VP9 is converted and plays"         'clip_vp9\.webm -> video ready \(converted\)'
check  "zooming loads full resolution"           'bitmap [0-9.]+ -> 8000\.0'
check  "smart zoom zooms in"                     'smart zoom: zoom=[2-9]'
check  "smart zoom again zooms out"              'smart zoom again: zoomed=false'
check  "scroll wheel zooms"                      'scroll wheel \+3 lines: zoom=1\.[1-9]'
check  "trash removes the file"                  'trash: exists=false'
check  "undo restores it"                        'undo: exists=true'
check  "wrap-around backwards"                   'wrap: ← from first -> index [1-9]'
check  "wrap-around forwards"                    'wrap: swipe next from last -> index 0, first image cached=true'
check  "horizontal scroll navigates"             'h-scroll dx=-1\.0: used=true index 0 -> 1'
check  "new files appear without restart"        'has IMG_5=true'
check  "externally deleted files disappear"      'after external delete: items=\[[^]]*\] '
check  "slideshow advances"                      'slideshow: running=true advanced=true .*Slideshow'
check  "slideshow pauses on Space"               'slideshow paused: paused=true stayed=true .*Slideshow paused'
check  "Esc stops the slideshow"                 'slideshow Esc: running=false paused=false'
check  "picture and thumbnail drag out the file" 'drag: canvas=([^ ]+) thumb=\1 current=\1$'
check  "context menu has the Finder actions"    'context menu: \["Open With", "Get Info", "Copy", "Copy Image", "Copy Path", "Show in Finder", "Move to Trash"\]'
check  "Copy and Copy Path"                      'copy: file=photo\.heic path ok=true'
check  "Copy Image"                              'copy image: true'
check  "right-click finds picture and thumbnail" 'right-click: canvas=true thumb=true'
check  "Get Info panel shows the file"           'info panel: visible=true \| Name=photo\.heic; Kind=.*Dimensions='
check  "photo info: camera, exposure, GPS"       'info geo: .*Taken=.*\(UTC\+02:00\).*Camera=Apple iPhone 15 Pro.*1/120 s  ·  ƒ/1\.8  ·  ISO 50.*Coordinates=47\.37690° N, 8\.54170° E; Altitude=408 m'
check  "video info (AVFoundation)"               'info mp4: .*Duration=.*Codec=H\.264'
check  "video info (ffprobe for WebM)"           'info webm: .*Codec=VP9'
check  "finished"                                'SELFTEST DONE'
exit $fail
