# SimpleView

A small, fast, native image and video viewer for macOS.

<img src="docs/icon.png" width="128" alt="SimpleView icon">

Open a picture or video and browse everything else in the same folder. Video plays with
hardware decoding, and large photos open in a fraction of a second. The whole app is a
single Swift file, about 400 KB once built, with no dependencies.

## Features

- **Video uses the hardware:** playback goes through AVFoundation, with VideoToolbox decoding,
  audio, native controls and Picture in Picture. A 4K 60 fps HEVC clip plays at around 10–15%
  CPU on Apple silicon.
- **Formats macOS can't play natively** (MKV, AVI, WebM, WMV, FLV and others) are converted in
  the background with [ffmpeg](https://ffmpeg.org) if it's installed. Remuxing is near-instant,
  and re-encoding uses the hardware encoder.
- **Images**: anything ImageIO reads, including JPEG, PNG, HEIC, AVIF, WebP, TIFF and camera
  RAW. Animated GIF, APNG and WebP play. Images are decoded off the main thread at screen
  resolution, the camera's rotation (EXIF orientation) is respected, and the files next to the
  current one are pre-loaded.
- **Zoom**: scroll, pinch, double-tap smart zoom, and drag to pan. Zooming past screen
  resolution loads the full-resolution image.
- **Browse**: arrow keys, sideways swipes, and on-screen ‹ › buttons. It wraps around from the
  last file to the first. There's an optional thumbnail strip, and files appear in Finder
  order.
- **Live folder**: files added, removed or renamed in the folder show up without reopening it.
- **Move to Trash** with undo (⌘Z).
- Drag and drop files or folders onto the window, and use Finder's **Open With**.

## Requirements

- macOS 13 Ventura or later
- Xcode or the Command Line Tools (`xcode-select --install`) to build
- Optional: `brew install ffmpeg` for MKV, AVI, WebM and other non-native video formats

## Build and install

```sh
./build.sh            # builds build/SimpleView.app
./build.sh install    # also copies it to ~/Applications
```

To make SimpleView the default app for images (JPEG, PNG, HEIC, GIF, TIFF, WebP, BMP, AVIF,
JPEG XL):

```sh
scripts/make-default.sh            # images
scripts/make-default.sh --videos   # images and common video formats
```

## Controls

| Action | Keyboard | Mouse / trackpad |
| --- | --- | --- |
| Previous / next | ← / → | Sideways swipe, tilt wheel or Shift + wheel, ‹ › buttons |
| First / last | Home / End | |
| Zoom in / out | `=` / `-` (⌘= / ⌘-) | Scroll up / down, pinch |
| Smart zoom | | Double-click, or two-finger double-tap |
| Actual size / fit | `1` / `0` or Esc (⌘0 / ⌘9) | |
| Pan when zoomed | | Drag, sideways scroll, ⌥ + scroll |
| Rotate | R | |
| Play / pause video | Space | |
| Skip ±5 s in video | ⌥← / ⌥→ | |
| Thumbnails | T | |
| Full screen | F or ⌃⌘F, Esc to leave | |
| Move to Trash | Delete or ⌘⌫ (undo with ⌘Z) | |
| Open | ⌘O | Drop a file or folder on the window |

## Development

- `app/main.swift`: the whole app
- `app/make_icon.swift`: draws the app icon in code. `build.sh` re-renders `app/AppIcon.icns`
  when this script changes.
- `tests/selftest.sh`: smoke test. It generates sample media with ffmpeg, builds with
  `-D SELFTEST`, and the app drives its own UI through each feature, checking 20 results.
  A window appears briefly while it runs. The trash/undo step really moves one generated
  test file to your Trash and back.

## License

[GPL-3.0-or-later](LICENSE) © 2026 darkfiber-lab
