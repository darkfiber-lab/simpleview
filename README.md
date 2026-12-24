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
- **Slideshow**: full screen, loops through the folder, pictures stay up for 2–20 seconds and
  videos play to the end. Space pauses it, Esc ends it.
- **Drag files out** like in Finder: drag the picture (or a thumbnail) into Finder, Mail, a
  browser upload or any other app to copy the file there.
- **Right-click** the picture, the video or a thumbnail for Finder's file actions: Open With,
  Get Info, Copy (the file), Copy Image (the pixels), Copy Path, Show in Finder and Move to Trash.
- **Get Info** (⌘I): file details plus, where the file has them, when and with what camera the
  photo was taken, lens and exposure, GPS location with a Show in Maps button, and for videos
  duration, codec, resolution, frame rate, audio and recording date. Everything is read from the
  file itself; nothing is looked up online.
- **Move to Trash** with undo (⌘Z).
- Drag and drop files or folders onto the window, and use Finder's **Open With**.

## Download

Get the latest `SimpleView-vX.Y.Z-macos-universal.zip` from
[Releases](https://github.com/darkfiber-lab/simpleview/releases). It runs on Apple-silicon and
Intel Macs. Unzip it and move **SimpleView.app** to Applications.

SimpleView isn't notarized by Apple, so macOS blocks the first launch. Open
**System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the
SimpleView message. You only need to do this once.

To verify a download, check it against the release's checksums, or check its build
provenance with the GitHub CLI:

```sh
shasum -a 256 -c SHA256SUMS.txt --ignore-missing
gh attestation verify SimpleView-vX.Y.Z-macos-universal.zip --repo darkfiber-lab/simpleview
```

## Requirements

- macOS 13 Ventura or later
- Xcode or the Command Line Tools (`xcode-select --install`) to build
- Optional: `brew install ffmpeg` for MKV, AVI, WebM and other non-native video formats

## Build and install

```sh
./build.sh            # builds build/SimpleView.app
./build.sh install    # also copies it to ~/Applications
UNIVERSAL=1 VERSION=1.2.3 ./build.sh   # Apple silicon + Intel, with a version stamp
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
| Slideshow | S to start, Space to pause, Esc to stop (interval in View menu) | Toolbar button |
| Copy the file somewhere else | | Drag the picture or a thumbnail out (⌘-drag when zoomed in) |
| Move to Trash | Delete or ⌘⌫ (undo with ⌘Z) | |
| File actions | | Right-click (or Control-click) the picture, video or a thumbnail |
| Get Info | ⌘I | |
| Copy file / image / path | ⌘C / ⇧⌘C / ⌥⌘C | |
| Show in Finder | ⇧⌘R | |
| Open | ⌘O | Drop a file or folder on the window |

## Development

- `app/main.swift`: the whole app
- `app/make_icon.swift`: draws the app icon in code. `build.sh` re-renders `app/AppIcon.icns`
  when this script changes.
- `tests/selftest.sh`: smoke test. It generates sample media with ffmpeg, builds with
  `-D SELFTEST`, and the app drives its own UI through each feature, checking 20 results.
  A window appears briefly while it runs. The trash/undo step really moves one generated
  test file to your Trash and back.

## Releasing

Changes go through pull requests, which are squash-merged. Notes for each change go under
`[Unreleased]` in [CHANGELOG.md](CHANGELOG.md).

To release:

1. Open a `release_X.Y.Z` pull request. In it, rename `[Unreleased]` to
   `## [X.Y.Z] - YYYY-MM-DD`, add a fresh empty `[Unreleased]` section with a `---` separator
   above it, and update `CFBundleShortVersionString` in `app/Info.plist`.
2. Merge the pull request, then tag the merge commit and push the tag:
   `git tag vX.Y.Z && git push origin vX.Y.Z`.
3. The [Release workflow](.github/workflows/release.yml) builds the universal app, writes
   SHA-256 checksums, signs the build provenance, and publishes the release with notes from the
   changelog. Tags with a suffix, such as `v1.1.0-rc1`, are published as pre-releases.

CI builds every push (`build.yml`) and runs the self-test on pull requests and weekly
(`tests.yml`). The workflows themselves are checked by zizmor and OpenSSF Scorecard.

## License

[GPL-3.0-or-later](LICENSE) © 2026 darkfiber-lab
