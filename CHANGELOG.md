# Changelog

## [Unreleased]

---

## [1.2.0] - 2026-12-24

### Added

- **Right-click menu** on the picture, the video and the thumbnails (Control-click works too): Open With, Get Info, Copy, Copy Image, Copy Path, Show in Finder and Move to Trash. The same commands are in the File and Edit menus (⌘I, ⌘C, ⇧⌘C, ⌥⌘C, ⇧⌘R).
- **Get Info** panel: name, kind, size, created and modified dates and folder; image dimensions, format and color profile; when the photo was taken, camera, lens, exposure and focal length; GPS coordinates, altitude and direction with **Show in Maps**; for videos duration, codec, resolution, frame rate, bit rate, audio, recording date, camera and location (via ffprobe for formats macOS can't open). The panel follows the picture on screen while it's open.

---

## [1.1.0] - 2026-12-21

### Added

- **Slideshow** (S, toolbar or View menu): full screen, loops through the folder, pictures stay up for 2, 3, 5, 10 or 20 seconds (View → Slideshow Interval) and videos play to the end. Space pauses it on a picture, Esc stops it.
- **Drag files out**, like in Finder: drag the picture or a thumbnail into Finder, Mail, a browser or another app to copy the file. When zoomed in, a plain drag still pans; hold ⌘ to drag the file instead.
- `SECURITY.md` with private vulnerability reporting, and Dependabot updates for the pinned GitHub Actions.

### Fixed

- **Self-test**: the full-resolution zoom check waits for the decode instead of a fixed second, so it no longer fails on slow CI machines.

---

## [1.0.0] - 2026-12-20

First release: a native Swift/AppKit rewrite of the earlier Go/Fyne prototype.

### Added
- **Hardware-accelerated video** — playback through AVFoundation (VideoToolbox decoding, Metal display) with audio, native controls and Picture in Picture. 4K 60 fps HEVC plays at about 10–15% CPU on Apple silicon.
- **Other video formats** — MKV, AVI, WebM, WMV, FLV and more are converted in the background with ffmpeg if it is installed: remuxed when the codecs allow (near-instant), otherwise re-encoded with the hardware encoder, with x264 as a last resort
- **Fast image viewing** — images are decoded off the main thread at screen resolution, with EXIF orientation applied, and the files on either side are pre-loaded. Everything ImageIO reads is supported, including HEIC, AVIF, WebP and camera RAW; animated GIF, APNG and WebP play.
- **Zoom** — scroll to zoom around the pointer, pinch, browser-style smart zoom (double-click or two-finger double-tap), keyboard zoom, and drag or sideways scroll to pan. Zooming past screen resolution loads the full-resolution image.
- **Browsing** — arrow keys, sideways swipe or tilt wheel, and on-screen ‹ › buttons, wrapping around from the last file to the first; Home/End; optional thumbnail strip; Finder sort order
- **Live folder** — files added, removed or renamed in the open folder appear without reopening it
- **Move to Trash** with undo (⌘Z)
- **Rotate**, full screen, drag and drop, Finder "Open With"
- **App icon**
- `scripts/make-default.sh` makes SimpleView the default app for images (`--videos` for videos too)
- `tests/selftest.sh` smoke test with 20 checks, run in CI
- Release workflow: universal (Apple silicon + Intel) app, SHA-256 checksums and signed build provenance
