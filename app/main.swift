// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 darkfiber-lab
//
// SimpleView — a lightweight native image & video viewer for macOS.
//
// Video goes through AVFoundation (VideoToolbox hardware decode, Metal-composited
// AVPlayerView, audio, native controls). Images are decoded off the main thread
// with ImageIO, downsampled to screen resolution, and shown via a GPU-composited
// CALayer. ffmpeg is only used as a fallback to remux/convert containers that
// AVFoundation cannot open (mkv, avi, webm, wmv, ...).

import AppKit
import AVFoundation
import AVKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - Media model

enum MediaKind { case image, video }

struct MediaItem: Hashable {
    let url: URL
    let kind: MediaKind
}

enum MediaScanner {
    /// Containers AVFoundation can't open but that we can convert with ffmpeg.
    /// Most of these have no system UTType unless a third-party app declares one.
    static let extraVideoExtensions: Set<String> = [
        "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "m2ts", "mts", "3gp",
        "ogv", "vob", "divx", "asf", "rmvb",
    ]

    static func kind(for url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        if extraVideoExtensions.contains(ext) { return .video }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .svg) { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        return nil
    }

    static func scan(directory: URL) -> [MediaItem] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var items: [MediaItem] = []
        for url in urls {
            // AppleDouble files ("._IMG.jpg") on non-APFS drives aren't hidden by the flag above.
            if url.lastPathComponent.hasPrefix("._") { continue }
            guard (try? url.resourceValues(forKeys: Set(keys)).isRegularFile) == true,
                  let kind = kind(for: url) else { continue }
            items.append(MediaItem(url: url, kind: kind))
        }
        // Finder order: case-insensitive, numbers compared numerically (IMG_2 < IMG_10).
        items.sort {
            $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        return items
    }
}

// MARK: - Image decoding

final class DecodedImage: @unchecked Sendable {
    let frames: [CGImage]
    let delays: [Double]
    let originalSize: CGSize

    init(frames: [CGImage], delays: [Double], originalSize: CGSize) {
        self.frames = frames
        self.delays = delays
        self.originalSize = originalSize
    }

    var isAnimated: Bool { frames.count > 1 }
    var displaySize: CGSize { CGSize(width: frames[0].width, height: frames[0].height) }
    var byteCost: Int { frames.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

enum ImageDecoder {
    static let maxAnimatedFrames = 1000

    static func decode(url: URL, maxPixel: Int) -> DecodedImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else { return nil }
        let primary = CGImageSourceGetPrimaryImageIndex(src)
        let originalSize = pixelSize(src, primary)

        // Animated GIF / APNG / WebP / HEICS: full frames, composited by ImageIO.
        if count > 1, frameDelay(src, 0) != nil {
            var frames: [CGImage] = []
            var delays: [Double] = []
            let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            for i in 0..<min(count, maxAnimatedFrames) {
                guard let frame = CGImageSourceCreateImageAtIndex(src, i, opts) else { continue }
                var delay = frameDelay(src, i) ?? 0.1
                if delay < 0.02 { delay = 0.1 }  // same clamp browsers use
                frames.append(frame)
                delays.append(delay)
            }
            if frames.count > 1 {
                return DecodedImage(frames: frames, delays: delays, originalSize: originalSize)
            }
        }

        // Stills: decode once, already downsampled to what the screen can show,
        // with EXIF orientation applied, and fully decoded here (not lazily on main).
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, primary, opts as CFDictionary) else { return nil }
        return DecodedImage(frames: [image], delays: [], originalSize: originalSize)
    }

    private static func pixelSize(_ src: CGImageSource, _ index: Int) -> CGSize {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] else { return .zero }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        return orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    private static func frameDelay(_ src: CGImageSource, _ index: Int) -> Double? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [CFString: Any] else { return nil }
        let keys: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
        ]
        for (dictKey, unclampedKey, clampedKey) in keys {
            guard let dict = props[dictKey] as? [CFString: Any] else { continue }
            if let v = dict[unclampedKey] as? Double, v > 0 { return v }
            if let v = dict[clampedKey] as? Double { return v }
        }
        return nil
    }
}

/// Decodes images on background threads, de-duplicates in-flight requests,
/// and keeps a small cache so stepping back and forth is instant.
@MainActor
final class ImagePipeline {
    private let cache = NSCache<NSURL, DecodedImage>()
    private var waiters: [URL: [(DecodedImage?) -> Void]] = [:]
    private let queue = DispatchQueue(label: "simpleview.decode", qos: .userInitiated, attributes: .concurrent)
    var maxPixel = 4096

    init() {
        cache.countLimit = 8
        cache.totalCostLimit = 512 * 1024 * 1024
    }

    func cached(_ url: URL) -> DecodedImage? { cache.object(forKey: url as NSURL) }

    func removeAll() { cache.removeAllObjects() }

    func remove(_ url: URL) { cache.removeObject(forKey: url as NSURL) }

    /// Decodes at (up to) full resolution for zooming. Not cached: only the current image needs it.
    func loadFullResolution(_ url: URL, maxPixel: Int, completion: @escaping (CGImage?) -> Void) {
        queue.async {
            let image = ImageDecoder.decode(url: url, maxPixel: maxPixel)?.frames.first
            DispatchQueue.main.async { completion(image) }
        }
    }

    func load(_ url: URL, completion: ((DecodedImage?) -> Void)? = nil) {
        if let hit = cached(url) {
            completion?(hit)
            return
        }
        if waiters[url] != nil {
            if let completion { waiters[url]?.append(completion) }
            return
        }
        waiters[url] = completion.map { [$0] } ?? []
        let maxPixel = self.maxPixel
        queue.async {
            let image = ImageDecoder.decode(url: url, maxPixel: maxPixel)
            DispatchQueue.main.async {
                if let image { self.cache.setObject(image, forKey: url as NSURL, cost: image.byteCost) }
                let callbacks = self.waiters.removeValue(forKey: url) ?? []
                callbacks.forEach { $0(image) }
            }
        }
    }
}

// MARK: - Image view (GPU-composited layer; rotation/zoom/pan are transforms, not re-renders)

final class ImageCanvasView: NSView {
    private let imageLayer = CALayer()
    /// Logical image size in original pixels (layout is based on this, whatever bitmap is in the layer).
    private var imageSize: CGSize = .zero
    private(set) var contentsPixelWidth: CGFloat = 0
    private var isAnimated = false
    private var requestedFullResolution = false
    private var isDragging = false
    private var animateNextLayout = false

    /// 1 = fit to window. Never below fit.
    private(set) var zoom: CGFloat = 1
    private var pan: CGPoint = .zero
    /// Zoom limit: one original pixel at most this many points.
    private static let maxPointsPerPixel: CGFloat = 16

    var onNeedsFullResolution: (() -> Void)?
    var onZoomChange: (() -> Void)?

    var rotation = 0 {
        didSet { resetZoom() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var acceptsFirstResponder: Bool { true }

    func show(_ image: DecodedImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.removeAllAnimations()
        if let image {
            imageLayer.contents = image.frames[0]
            let original = image.originalSize
            imageSize = original.width > 0 && original.height > 0 ? original : image.displaySize
            contentsPixelWidth = CGFloat(image.frames[0].width)
            isAnimated = image.isAnimated
            if image.isAnimated { imageLayer.add(Self.animation(for: image), forKey: "frames") }
        } else {
            imageLayer.contents = nil
            imageSize = .zero
            contentsPixelWidth = 0
            isAnimated = false
        }
        CATransaction.commit()
        requestedFullResolution = false
        resetZoom()
    }

    /// Swap in a sharper bitmap of the same picture (used once the user zooms past screen resolution).
    func upgradeContents(_ image: CGImage) {
        guard !isAnimated, imageSize.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
        contentsPixelWidth = CGFloat(image.width)
    }

    private static func animation(for image: DecodedImage) -> CAKeyframeAnimation {
        let total = image.delays.reduce(0, +)
        var keyTimes: [NSNumber] = []
        var t = 0.0
        for d in image.delays {
            keyTimes.append(NSNumber(value: t / total))
            t += d
        }
        keyTimes.append(1)  // discrete mode wants values.count + 1 key times
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.values = image.frames
        anim.keyTimes = keyTimes
        anim.calculationMode = .discrete
        anim.duration = total
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        return anim
    }

    // MARK: Zoom geometry

    private var quarterTurn: Bool { (rotation / 90) % 2 == 1 }

    /// Points per original pixel when zoom == 1: fit, but never blow small images up past 1:1.
    private var fitScale: CGFloat {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        let box = quarterTurn ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        return min(box.width / imageSize.width, box.height / imageSize.height, 1)
    }

    /// Current points per original pixel (1.0 = "actual size").
    var pointsPerPixel: CGFloat { fitScale * zoom }
    var isZoomed: Bool { zoom > 1.001 }
    var hasImage: Bool { imageSize.width > 0 }

    private var maxZoom: CGFloat { max(1, Self.maxPointsPerPixel / fitScale) }

    /// On-screen size of the image (after rotation).
    private var displayedSize: CGSize {
        let w = imageSize.width * pointsPerPixel, h = imageSize.height * pointsPerPixel
        return quarterTurn ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    private func clampPan() {
        let d = displayedSize
        let maxX = max(0, (d.width - bounds.width) / 2)
        let maxY = max(0, (d.height - bounds.height) / 2)
        pan.x = min(max(pan.x, -maxX), maxX)
        pan.y = min(max(pan.y, -maxY), maxY)
    }

    func setZoom(_ newValue: CGFloat, anchor: CGPoint? = nil, animated: Bool = false) {
        guard hasImage else { return }
        animateNextLayout = animated
        let newZoom = min(max(newValue, 1), maxZoom)
        // Keep the image point under the anchor (cursor) fixed on screen.
        let mid = CGPoint(x: bounds.midX, y: bounds.midY)
        let p = anchor ?? mid
        let center = CGPoint(x: mid.x + pan.x, y: mid.y + pan.y)
        let k = newZoom / zoom
        pan = CGPoint(x: p.x - (p.x - center.x) * k - mid.x, y: p.y - (p.y - center.y) * k - mid.y)
        zoom = newZoom
        clampPan()
        zoomDidChange()
    }

    func zoomIn(anchor: CGPoint? = nil) { setZoom(zoom * 1.5, anchor: anchor, animated: true) }
    func zoomOut(anchor: CGPoint? = nil) { setZoom(zoom / 1.5, anchor: anchor, animated: true) }

    func zoomToFit() {
        animateNextLayout = true
        resetZoom()
    }

    func zoomToActualSize(anchor: CGPoint? = nil) {
        let actual = 1 / fitScale
        // Small images are already shown 1:1 when fitted; give them a 2× view instead.
        setZoom(actual > 1.001 ? actual : 2, anchor: anchor, animated: true)
    }

    /// Browser-style smart zoom: zoom in on the tapped spot and bring it to the centre;
    /// tap again to zoom back out. Portrait/panorama images zoom to fill the window.
    func smartZoom(at p: CGPoint) {
        guard hasImage else { return }
        if isZoomed {
            zoomToFit()
            return
        }
        let box = quarterTurn ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        let rw = box.width / imageSize.width, rh = box.height / imageSize.height
        let fill = max(rw, rh) / fitScale
        let target = min(fill >= 1.4 ? fill : 2.5, maxZoom)
        guard target > 1.001 else { return }
        let mid = CGPoint(x: bounds.midX, y: bounds.midY)
        let center = CGPoint(x: mid.x + pan.x, y: mid.y + pan.y)
        let k = target / zoom
        pan = CGPoint(x: -(p.x - center.x) * k, y: -(p.y - center.y) * k)
        zoom = target
        clampPan()
        animateNextLayout = true
        zoomDidChange()
    }

    private func resetZoom() {
        zoom = 1
        pan = .zero
        zoomDidChange()
    }

    private func zoomDidChange() {
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        onZoomChange?()
    }

    override func layout() {
        super.layout()
        clampPan()
        let s = pointsPerPixel
        let size = CGSize(width: (imageSize.width * s).rounded(), height: (imageSize.height * s).rounded())
        CATransaction.begin()
        if animateNextLayout {
            CATransaction.setAnimationDuration(0.28)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        animateNextLayout = false
        imageLayer.bounds = CGRect(origin: .zero, size: size)
        imageLayer.position = CGPoint(x: bounds.midX + pan.x, y: bounds.midY + pan.y)
        imageLayer.setAffineTransform(CGAffineTransform(rotationAngle: -CGFloat(rotation) * .pi / 180))
        // Show crisp pixels when zoomed far in, like other viewers do.
        let backing = window?.backingScaleFactor ?? 2
        imageLayer.magnificationFilter = s * backing >= 4 ? .nearest : .linear
        CATransaction.commit()

        // The decoded bitmap is screen-sized; once we'd be upscaling it, fetch the real thing.
        if !requestedFullResolution, !isAnimated, contentsPixelWidth > 0,
           size.width * backing > contentsPixelWidth * 1.05,
           contentsPixelWidth < imageSize.width {
            requestedFullResolution = true
            onNeedsFullResolution?()
        }
    }

    // MARK: Input

    override func magnify(with event: NSEvent) {
        setZoom(zoom * (1 + event.magnification), anchor: convert(event.locationInWindow, from: nil))
    }

    /// Two-finger double-tap on a trackpad.
    override func smartMagnify(with event: NSEvent) {
        smartZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard hasImage else { return super.scrollWheel(with: event) }
        if event.modifierFlags.contains(.option) {
            // ⌥ + scroll pans instead.
            pan.x += event.scrollingDeltaX
            pan.y -= event.scrollingDeltaY
            clampPan()
            needsLayout = true
            return
        }
        // Zoomed in: sideways scrolling pans horizontally (when not zoomed, the controller
        // turns sideways swipes into previous/next before they get here).
        if isZoomed, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            pan.x += event.scrollingDeltaX
            clampPan()
            needsLayout = true
            return
        }
        // Scroll zooms around the cursor. Ignore the inertia tail so the zoom stops when the fingers do.
        guard event.momentumPhase.isEmpty else { return }
        // Normalise "natural scrolling" so pushing up / wheeling away always zooms in.
        let dy = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
        guard dy != 0 else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1.008 : 1.15
        setZoom(zoom * pow(step, dy), anchor: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        fileDragStart = nil
        if event.clickCount == 2 {
            smartZoom(at: convert(event.locationInWindow, from: nil))
            return
        }
        // Zoomed in, a drag pans the picture; otherwise (or with ⌘) it drags the file out, like Finder.
        isDragging = isZoomed && !event.modifierFlags.contains(.command)
        if isDragging {
            NSCursor.closedHand.push()
        } else if hasImage {
            fileDragStart = event.locationInWindow
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let start = fileDragStart {
            let p = event.locationInWindow
            guard hypot(p.x - start.x, p.y - start.y) > 4 else { return }
            fileDragStart = nil
            beginFileDrag(with: event, from: convert(start, from: nil))
            return
        }
        guard isDragging else { return }
        pan.x += event.deltaX
        pan.y -= event.deltaY
        clampPan()
        needsLayout = true
    }

    override func mouseUp(with event: NSEvent) {
        fileDragStart = nil
        if isDragging {
            NSCursor.pop()
            isDragging = false
        }
    }

    // MARK: Drag the file out (to Finder, Mail, a browser upload, …)

    /// Supplies the file behind the picture on screen.
    var fileURLForDrag: (() -> URL?)?
    private var fileDragStart: NSPoint?

    private func beginFileDrag(with event: NSEvent, from point: CGPoint) {
        guard let url = fileURLForDrag?() else { return }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let preview = dragPreview()
        let size = preview?.size ?? NSSize(width: 64, height: 64)
        item.setDraggingFrame(
            NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: preview ?? NSWorkspace.shared.icon(forFile: url.path))
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    /// A small copy of the picture as it's shown (rotation included) to follow the pointer.
    private func dragPreview() -> NSImage? {
        guard let contents = imageLayer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        let cg = contents as! CGImage
        let quarterTurns = (rotation / 90) % 2
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let shown = quarterTurns == 1 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        let scale = min(1, 200 / max(shown.width, shown.height, 1))
        let size = NSSize(width: (shown.width * scale).rounded(), height: (shown.height * scale).rounded())
        let angle = -CGFloat(rotation) * .pi / 180
        return NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.translateBy(x: rect.midX, y: rect.midY)
            ctx.rotate(by: angle)
            let dw = w * scale, dh = h * scale
            ctx.draw(cg, in: CGRect(x: -dw / 2, y: -dh / 2, width: dw, height: dh))
            return true
        }
    }

    override func resetCursorRects() {
        if isZoomed { addCursorRect(bounds, cursor: .openHand) }
    }
}

extension ImageCanvasView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Always a copy: dragging out of a viewer should never move the original away.
        // Dropping back onto our own window would just reopen the same file, so refuse it.
        context == .outsideApplication ? .copy : []
    }
}

// MARK: - ffmpeg fallback for containers AVFoundation can't play

enum ConversionError: LocalizedError {
    case ffmpegMissing
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .ffmpegMissing:
            return "This video format isn't supported by macOS. Install ffmpeg to play it:\nbrew install ffmpeg"
        case .cancelled:
            return "Cancelled"
        case .failed(let msg):
            return "Couldn't convert this video.\n\(msg)"
        }
    }
}

final class ConversionJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let p: Process? = lock.withLock {
            cancelled = true
            return process
        }
        if let p, p.isRunning { p.terminate() }
    }

    /// Runs ffmpeg synchronously (call off the main thread). Returns nil on success, else an error tail.
    func runFFmpeg(_ ffmpeg: URL, args: [String], duration: Double?, progress: @escaping (Double) -> Void) -> String? {
        let p = Process()
        p.executableURL = ffmpeg
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice

        let startError: String? = lock.withLock {
            if cancelled { return "cancelled" }
            do { try p.run() } catch { return error.localizedDescription }
            process = p
            return nil
        }
        if let startError { return startError }

        // Drain stderr concurrently so a chatty ffmpeg can never block on a full pipe.
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        // -progress pipe:1 writes key=value lines; out_time_us is the current position.
        var pending = Data()
        while true {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let nl = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...nl)
                if let duration, duration > 0, line.hasPrefix("out_time_us="),
                   let us = Double(line.dropFirst("out_time_us=".count)) {
                    progress(min(max(us / 1_000_000 / duration, 0), 1))
                }
            }
        }
        p.waitUntilExit()
        group.wait()
        lock.withLock { process = nil }

        if isCancelled { return "cancelled" }
        if p.terminationStatus == 0 { return nil }
        let tail = String(decoding: errData, as: UTF8.self)
            .split(separator: "\n").suffix(3).joined(separator: "\n")
        return tail.isEmpty ? "ffmpeg exited with status \(p.terminationStatus)" : tail
    }
}

@MainActor
final class VideoConverter {
    let ffmpeg = VideoConverter.findTool("ffmpeg")
    let ffprobe = VideoConverter.findTool("ffprobe")
    private let workDir: URL
    private var converted: [URL: URL] = [:]

    init() {
        let tmp = FileManager.default.temporaryDirectory
        workDir = tmp.appendingPathComponent("SimpleView-\(getpid())", isDirectory: true)
        Self.removeStaleWorkDirs(in: tmp)
    }

    /// Apps launched from Finder don't inherit the shell PATH, so look in the usual places.
    private static func findTool(_ name: String) -> URL? {
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        for dir in dirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private static func removeStaleWorkDirs(in tmp: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: tmp.path) else { return }
        for name in entries where name.hasPrefix("SimpleView-") {
            guard let pid = Int32(name.dropFirst("SimpleView-".count)) else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
            }
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: workDir)
    }

    func alreadyConverted(_ src: URL) -> URL? { converted[src] }

    func isConvertedOutput(_ url: URL) -> Bool { converted.values.contains(url) }

    func convert(
        _ src: URL,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> ConversionJob? {
        guard let ffmpeg else {
            completion(.failure(ConversionError.ffmpegMissing))
            return nil
        }
        let ffprobe = self.ffprobe
        let workDir = self.workDir
        let job = ConversionJob()

        DispatchQueue.global(qos: .userInitiated).async {
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            let out = workDir.appendingPathComponent(UUID().uuidString + ".mov")
            let info = ffprobe.map { Self.probe($0, src) } ?? ProbeInfo()
            let report: (Double) -> Void = { p in DispatchQueue.main.async { progress(p) } }

            var lastError = "unknown error"
            for plan in Self.plans(for: info) {
                let args = Self.arguments(src: src, out: out, plan: plan, info: info)
                if let error = job.runFFmpeg(ffmpeg, args: args, duration: info.duration, progress: report) {
                    lastError = error
                    if job.isCancelled { break }
                    continue
                }
                DispatchQueue.main.async {
                    self.converted[src] = out
                    completion(.success(out))
                }
                return
            }
            try? FileManager.default.removeItem(at: out)
            let error: Error = job.isCancelled ? ConversionError.cancelled : ConversionError.failed(lastError)
            DispatchQueue.main.async { completion(.failure(error)) }
        }
        return job
    }

    // MARK: ffprobe / ffmpeg argument building

    struct ProbeInfo {
        var videoCodec: String?
        var audioCodec: String?
        var duration: Double?
    }

    enum VideoPlan { case copy, videotoolbox, x264 }

    /// Codecs AVFoundation decodes natively (and in hardware for h264/hevc/prores).
    nonisolated private static let copyableVideo: Set<String> = ["h264", "hevc", "prores", "mpeg4", "mjpeg"]
    nonisolated private static let copyableAudio: Set<String> = [
        "aac", "mp3", "alac", "ac3", "eac3", "pcm_s16le", "pcm_s24le", "pcm_f32le",
    ]

    nonisolated private static func plans(for info: ProbeInfo) -> [VideoPlan] {
        // Remuxing is near-instant; re-encoding uses the hardware encoder, with x264 as a last resort.
        if let codec = info.videoCodec, copyableVideo.contains(codec) { return [.copy, .videotoolbox, .x264] }
        return [.videotoolbox, .x264]
    }

    nonisolated private static func arguments(src: URL, out: URL, plan: VideoPlan, info: ProbeInfo) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-v", "error", "-y"]
        if plan != .copy { args += ["-hwaccel", "videotoolbox"] }
        args += ["-i", src.path, "-map", "0:v:0", "-map", "0:a:0?", "-sn", "-dn"]
        switch plan {
        case .copy:
            args += ["-c:v", "copy"]
            if info.videoCodec == "hevc" { args += ["-tag:v", "hvc1"] }  // AVFoundation ignores hev1
        case .videotoolbox:
            args += ["-c:v", "h264_videotoolbox", "-q:v", "65", "-vf", "format=yuv420p"]
        case .x264:
            args += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p"]
        }
        if let a = info.audioCodec, copyableAudio.contains(a) {
            args += ["-c:a", "copy"]
        } else {
            args += ["-c:a", "aac", "-b:a", "192k"]
        }
        args += ["-progress", "pipe:1", "-nostats", out.path]
        return args
    }

    nonisolated private static func probe(_ ffprobe: URL, _ src: URL) -> ProbeInfo {
        let p = Process()
        p.executableURL = ffprobe
        p.arguments = ["-v", "error", "-show_entries", "stream=codec_type,codec_name:format=duration",
                       "-of", "json", src.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return ProbeInfo() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()

        var info = ProbeInfo()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return info }
        for stream in (json["streams"] as? [[String: Any]]) ?? [] {
            let type = stream["codec_type"] as? String
            let name = stream["codec_name"] as? String
            if type == "video", info.videoCodec == nil { info.videoCodec = name }
            if type == "audio", info.audioCodec == nil { info.audioCodec = name }
        }
        if let format = json["format"] as? [String: Any], let d = format["duration"] as? String {
            info.duration = Double(d)
        }
        return info
    }
}

// MARK: - Get Info: file, camera, location and video details

struct InfoRow: Sendable {
    let label: String
    let value: String
}

struct InfoSection: Sendable {
    let title: String
    var rows: [InfoRow] = []

    mutating func add(_ label: String, _ value: String?) {
        guard let value, !value.isEmpty else { return }
        rows.append(InfoRow(label: label, value: value))
    }
}

struct InfoReport: Sendable {
    var sections: [InfoSection] = []
    var latitude: Double?
    var longitude: Double?

    mutating func add(_ section: InfoSection) {
        if !section.rows.isEmpty { sections.append(section) }
    }
}

/// Reads everything worth showing about a file. Runs off the main thread; reads metadata only.
enum MediaInfo {
    nonisolated static func gather(_ url: URL, kind: MediaKind, ffprobe: URL?) async -> InfoReport {
        var report = InfoReport()
        report.add(fileSection(url))
        switch kind {
        case .image: imageSections(url, into: &report)
        case .video: await videoSections(url, ffprobe: ffprobe, into: &report)
        }
        return report
    }

    // MARK: File

    nonisolated private static func fileSection(_ url: URL) -> InfoSection {
        var s = InfoSection(title: "File")
        let keys: Set<URLResourceKey> = [.localizedTypeDescriptionKey, .fileSizeKey, .creationDateKey,
                                         .contentModificationDateKey]
        let rv = try? url.resourceValues(forKeys: keys)
        s.add("Name", url.lastPathComponent)
        s.add("Kind", rv?.localizedTypeDescription)
        if let size = rv?.fileSize {
            let bytes = size.formatted(.number)
            s.add("Size", "\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) (\(bytes) bytes)")
        }
        s.add("Created", rv?.creationDate.map(format))
        s.add("Modified", rv?.contentModificationDate.map(format))
        s.add("Where", (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
        return s
    }

    // MARK: Images (ImageIO properties: EXIF, TIFF, GPS)

    nonisolated private static func imageSections(_ url: URL, into report: inout InfoReport) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil)
                as? [CFString: Any]
        else { return }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]

        var image = InfoSection(title: "Image")
        if let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            let rotated = ((props[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
            let (dw, dh) = rotated ? (h, w) : (w, h)
            let mp = Double(w * h) / 1_000_000
            image.add("Dimensions", "\(dw) × \(dh)" + (mp >= 0.1 ? String(format: " (%.1f MP)", mp) : ""))
        }
        if let type = CGImageSourceGetType(src) as String? {
            image.add("Format", UTType(type)?.localizedDescription ?? type)
        }
        let frames = CGImageSourceGetCount(src)
        if frames > 1 { image.add("Frames", "\(frames)") }
        var color = props[kCGImagePropertyColorModel] as? String
        if let depth = props[kCGImagePropertyDepth] as? Int { color = [color, "\(depth)-bit"].compactMap { $0 }.joined(separator: ", ") }
        image.add("Color", color)
        image.add("Color profile", props[kCGImagePropertyProfileName] as? String)
        if let dpi = props[kCGImagePropertyDPIWidth] as? Double { image.add("Resolution", "\(Int(dpi.rounded())) dpi") }
        report.add(image)

        var camera = InfoSection(title: "Camera")
        if let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            camera.add("Taken", exifDate(taken, offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String))
        }
        let make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        if let model, let make, !model.lowercased().hasPrefix(make.lowercased()) {
            camera.add("Camera", "\(make) \(model)")
        } else {
            camera.add("Camera", model ?? make)
        }
        camera.add("Lens", exif[kCGImagePropertyExifLensModel] as? String)
        var exposure: [String] = []
        if let t = exif[kCGImagePropertyExifExposureTime] as? Double, t > 0 {
            exposure.append(t < 1 ? "1/\(Int((1 / t).rounded())) s" : String(format: "%g s", t))
        }
        if let f = exif[kCGImagePropertyExifFNumber] as? Double { exposure.append(String(format: "ƒ/%g", f)) }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { exposure.append("ISO \(iso)") }
        camera.add("Exposure", exposure.isEmpty ? nil : exposure.joined(separator: "  ·  "))
        if let focal = exif[kCGImagePropertyExifFocalLength] as? Double {
            var text = String(format: "%g mm", focal)
            if let eq = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int, eq > 0 { text += " (\(eq) mm equivalent)" }
            camera.add("Focal length", text)
        }
        if let flash = exif[kCGImagePropertyExifFlash] as? Int { camera.add("Flash", flash & 1 == 1 ? "Fired" : "Off") }
        camera.add("Software", tiff[kCGImagePropertyTIFFSoftware] as? String)
        report.add(camera)

        var location = InfoSection(title: "Location")
        if var lat = gps[kCGImagePropertyGPSLatitude] as? Double, var lon = gps[kCGImagePropertyGPSLongitude] as? Double {
            if (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" { lat = -lat }
            if (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" { lon = -lon }
            location.add("Coordinates", coordinates(lat, lon))
            report.latitude = lat
            report.longitude = lon
        }
        if var alt = gps[kCGImagePropertyGPSAltitude] as? Double {
            if (gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 1 { alt = -alt }
            location.add("Altitude", "\(Int(alt.rounded())) m")
        }
        if let dir = gps[kCGImagePropertyGPSImgDirection] as? Double {
            location.add("Facing", "\(Int(dir.rounded()))° \(compass(dir))")
        }
        report.add(location)
    }

    // MARK: Videos (AVFoundation, with ffprobe for formats macOS can't open)

    nonisolated private static func videoSections(_ url: URL, ffprobe: URL?, into report: inout InfoReport) async {
        let asset = AVURLAsset(url: url)
        let tracks = (try? await asset.load(.tracks)) ?? []
        guard tracks.contains(where: { $0.mediaType == .video }) else {
            if let ffprobe { probeSections(url, ffprobe: ffprobe, into: &report) }
            return
        }
        var video = InfoSection(title: "Video")
        if let d = try? await asset.load(.duration), d.isNumeric, d.seconds > 0 { video.add("Duration", duration(d.seconds)) }
        if let track = tracks.first(where: { $0.mediaType == .video }) {
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let s = size.applying(transform)
                video.add("Dimensions", "\(Int(abs(s.width))) × \(Int(abs(s.height)))")
            }
            if let formats = try? await track.load(.formatDescriptions), let f = formats.first {
                video.add("Codec", codecName(CMFormatDescriptionGetMediaSubType(f)))
            }
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 { video.add("Frame rate", String(format: "%.3g fps", fps)) }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 { video.add("Bit rate", bitRate(Double(rate))) }
        }
        if let track = tracks.first(where: { $0.mediaType == .audio }),
           let formats = try? await track.load(.formatDescriptions), let f = formats.first {
            var parts = [codecName(CMFormatDescriptionGetMediaSubType(f))]
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee {
                parts.append(channels(Int(asbd.mChannelsPerFrame)))
                parts.append(String(format: "%g kHz", asbd.mSampleRate / 1000))
            }
            video.add("Audio", parts.joined(separator: ", "))
        }
        report.add(video)

        let metadata = (try? await asset.load(.metadata)) ?? []
        func first(_ ids: [AVMetadataIdentifier]) async -> AVMetadataItem? {
            for id in ids {
                if let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: id).first { return item }
            }
            return nil
        }
        var recording = InfoSection(title: "Recording")
        if let item = await first([.quickTimeMetadataCreationDate, .commonIdentifierCreationDate]) {
            if let date = try? await item.load(.dateValue) {
                recording.add("Recorded", format(date))
            } else {
                recording.add("Recorded", try? await item.load(.stringValue))
            }
        }
        let make = try? await first([.quickTimeMetadataMake, .commonIdentifierMake])?.load(.stringValue)
        let model = try? await first([.quickTimeMetadataModel, .commonIdentifierModel])?.load(.stringValue)
        recording.add("Camera", [make ?? nil, model ?? nil].compactMap { $0 }.joined(separator: " "))
        recording.add("Software", (try? await first([.quickTimeMetadataSoftware, .commonIdentifierSoftware])?.load(.stringValue)) ?? nil)
        report.add(recording)

        if let iso = (try? await first([.quickTimeMetadataLocationISO6709, .commonIdentifierLocation])?.load(.stringValue)) ?? nil {
            addLocation(iso6709: iso, into: &report)
        }
    }

    nonisolated private static func probeSections(_ url: URL, ffprobe: URL, into report: inout InfoReport) {
        let p = Process()
        p.executableURL = ffprobe
        p.arguments = ["-v", "error", "-show_entries",
                       "stream=codec_type,codec_name,width,height,avg_frame_rate,channels,sample_rate"
                       + ":format=duration,bit_rate:format_tags=creation_time,location,com.apple.quicktime.location.ISO6709",
                       "-of", "json", url.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let streams = json["streams"] as? [[String: Any]] ?? []
        let container = json["format"] as? [String: Any] ?? [:]
        let tags = container["tags"] as? [String: Any] ?? [:]

        var video = InfoSection(title: "Video")
        if let d = (container["duration"] as? String).flatMap(Double.init) { video.add("Duration", duration(d)) }
        if let v = streams.first(where: { $0["codec_type"] as? String == "video" }) {
            if let w = v["width"] as? Int, let h = v["height"] as? Int { video.add("Dimensions", "\(w) × \(h)") }
            video.add("Codec", (v["codec_name"] as? String).map(ffmpegCodecName))
            if let r = v["avg_frame_rate"] as? String {
                let parts = r.split(separator: "/").compactMap { Double($0) }
                if parts.count == 2, parts[1] > 0, parts[0] > 0 { video.add("Frame rate", String(format: "%.3g fps", parts[0] / parts[1])) }
            }
        }
        if let b = (container["bit_rate"] as? String).flatMap(Double.init) { video.add("Bit rate", bitRate(b)) }
        if let a = streams.first(where: { $0["codec_type"] as? String == "audio" }) {
            var parts = [(a["codec_name"] as? String).map(ffmpegCodecName) ?? "Audio"]
            if let c = a["channels"] as? Int { parts.append(channels(c)) }
            if let sr = (a["sample_rate"] as? String).flatMap(Double.init) { parts.append(String(format: "%g kHz", sr / 1000)) }
            video.add("Audio", parts.joined(separator: ", "))
        }
        video.add("Container", url.pathExtension.uppercased())
        report.add(video)

        var recording = InfoSection(title: "Recording")
        if let created = tags["creation_time"] as? String {
            recording.add("Recorded", ISO8601DateFormatter().date(from: created.replacingOccurrences(
                of: "\\.\\d+", with: "", options: .regularExpression)).map(format) ?? created)
        }
        report.add(recording)
        if let iso = (tags["com.apple.quicktime.location.ISO6709"] ?? tags["location"]) as? String {
            addLocation(iso6709: iso, into: &report)
        }
    }

    /// "+47.3769+008.5417+408.000/" → coordinates and altitude.
    nonisolated private static func addLocation(iso6709: String, into report: inout InfoReport) {
        var numbers: [Double] = []
        var current = ""
        for ch in iso6709 {
            if ch == "+" || ch == "-" || ch == "/" {
                if let n = Double(current) { numbers.append(n) }
                current = ch == "/" ? "" : String(ch)
            } else {
                current.append(ch)
            }
        }
        if let n = Double(current) { numbers.append(n) }
        guard numbers.count >= 2, abs(numbers[0]) <= 90, abs(numbers[1]) <= 180 else { return }
        var location = InfoSection(title: "Location")
        location.add("Coordinates", coordinates(numbers[0], numbers[1]))
        if numbers.count >= 3 { location.add("Altitude", "\(Int(numbers[2].rounded())) m") }
        report.latitude = numbers[0]
        report.longitude = numbers[1]
        report.add(location)
    }

    // MARK: Formatting

    nonisolated static func format(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }

    /// EXIF dates are wall-clock time where the photo was taken ("2024:06:01 12:34:56").
    nonisolated static func exifDate(_ text: String, offset: String?) -> String {
        let n = text.split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
        guard n.count >= 6, let utc = TimeZone(secondsFromGMT: 0) else { return text }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        guard let date = calendar.date(from: DateComponents(year: n[0], month: n[1], day: n[2],
                                                            hour: n[3], minute: n[4], second: n[5]))
        else { return text }
        var style = Date.FormatStyle(date: .abbreviated, time: .standard)
        style.timeZone = utc
        return date.formatted(style) + (offset.map { " (UTC\($0))" } ?? "")
    }

    nonisolated static func coordinates(_ lat: Double, _ lon: Double) -> String {
        String(format: "%.5f° %@, %.5f° %@", abs(lat), lat < 0 ? "S" : "N", abs(lon), lon < 0 ? "W" : "E")
    }

    nonisolated private static func compass(_ degrees: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return names[Int(((degrees.truncatingRemainder(dividingBy: 360) + 360 + 22.5) / 45)) % 8]
    }

    nonisolated private static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    nonisolated private static func bitRate(_ bps: Double) -> String {
        bps >= 1_000_000 ? String(format: "%.1f Mbit/s", bps / 1_000_000) : String(format: "%.0f kbit/s", bps / 1000)
    }

    nonisolated private static func channels(_ n: Int) -> String {
        switch n {
        case 1: return "mono"
        case 2: return "stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(n) channels"
        }
    }

    nonisolated private static func codecName(_ code: FourCharCode) -> String {
        let fourCC = String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .macOSRoman) ?? "?"
        let names: [String: String] = [
            "avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC (H.265)", "hev1": "HEVC (H.265)",
            "vp09": "VP9", "av01": "AV1", "mp4v": "MPEG-4", "jpeg": "Motion JPEG",
            "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ", "apch": "ProRes 422 HQ", "apcn": "ProRes 422",
            "apcs": "ProRes 422 LT", "apco": "ProRes 422 Proxy",
            "aac ": "AAC", ".mp3": "MP3", "alac": "Apple Lossless", "ac-3": "Dolby Digital",
            "ec-3": "Dolby Digital Plus", "lpcm": "PCM", "opus": "Opus", "fLaC": "FLAC",
        ]
        return names[fourCC] ?? fourCC.trimmingCharacters(in: .whitespaces)
    }

    nonisolated private static func ffmpegCodecName(_ name: String) -> String {
        let names = ["h264": "H.264", "hevc": "HEVC (H.265)", "vp8": "VP8", "vp9": "VP9", "av1": "AV1",
                     "mpeg4": "MPEG-4", "mpeg2video": "MPEG-2", "wmv3": "Windows Media Video 9",
                     "aac": "AAC", "mp3": "MP3", "opus": "Opus", "vorbis": "Vorbis", "flac": "FLAC",
                     "ac3": "Dolby Digital", "eac3": "Dolby Digital Plus", "wmav2": "Windows Media Audio"]
        return names[name] ?? name.uppercased()
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Floating Get Info panel. Follows the picture on screen while it's open.
@MainActor
final class InfoPanel: NSObject {
    private let panel: NSPanel
    private let stack = NSStackView()
    private var token = 0
    private var report = InfoReport()
    private(set) var shownURL: URL?
    var ffprobe: URL?
    var isVisible: Bool { panel.isVisible }

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 540),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow],
                        backing: .buffered, defer: true)
        super.init()
        panel.title = "Info"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true  // arrow keys keep going to the viewer
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 380, height: 240)
        panel.maxSize = NSSize(width: 380, height: 4000)
        panel.center()
        panel.setFrameAutosaveName("SimpleViewInfoPanel")

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = doc
        panel.contentView = scroll
        NSLayoutConstraint.activate([
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
    }

    func show(_ item: MediaItem) {
        shownURL = nil  // always re-read: the file may have changed
        update(item)
        panel.orderFront(nil)
    }

    func close() { panel.orderOut(nil) }

    /// Shows `item` if it isn't already shown.
    func update(_ item: MediaItem) {
        guard item.url != shownURL else { return }
        shownURL = item.url
        token += 1
        let t = token
        panel.title = "Info – \(item.url.lastPathComponent)"
        let ffprobe = self.ffprobe
        Task { [weak self] in
            let report = await MediaInfo.gather(item.url, kind: item.kind, ffprobe: ffprobe)
            guard let self, t == self.token else { return }
            self.render(report)
        }
    }

    /// Flattened "Label=Value" text of what's on screen (self-test).
    var renderedText: String {
        report.sections.flatMap { s in s.rows.map { "\($0.label)=\($0.value)" } }.joined(separator: "; ")
    }

    private func render(_ report: InfoReport) {
        self.report = report
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for section in report.sections {
            let title = NSTextField(labelWithString: section.title.uppercased())
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
            let grid = NSGridView(numberOfColumns: 2, rows: 0)
            grid.columnSpacing = 10
            grid.rowSpacing = 5
            grid.rowAlignment = .firstBaseline
            for row in section.rows {
                let label = NSTextField(labelWithString: row.label)
                label.font = .systemFont(ofSize: 12)
                label.textColor = .secondaryLabelColor
                let value = NSTextField(wrappingLabelWithString: row.value)
                value.font = .systemFont(ofSize: 12)
                value.isSelectable = true
                value.preferredMaxLayoutWidth = 240
                grid.addRow(with: [label, value])
            }
            grid.column(at: 0).xPlacement = .trailing
            grid.column(at: 0).width = 90
            stack.addArrangedSubview(title)
            stack.addArrangedSubview(grid)
            stack.setCustomSpacing(18, after: grid)
        }
        if report.latitude != nil {
            let maps = NSButton(title: "Show in Maps", target: self, action: #selector(showInMaps(_:)))
            maps.bezelStyle = .rounded
            stack.addArrangedSubview(maps)
        }
    }

    @objc private func showInMaps(_ sender: Any?) {
        guard let lat = report.latitude, let lon = report.longitude,
              let url = URL(string: "https://maps.apple.com/?ll=\(lat),\(lon)&q=\(lat),\(lon)") else { return }
        NSWorkspace.shared.open(url)  // opens the Maps app
    }
}

// MARK: - Small views

final class StatusOverlay: NSVisualEffectView {
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        spinner.style = .spinning
        spinner.controlSize = .small
        label.isSelectable = true
        label.alignment = .center
        label.preferredMaxLayoutWidth = 420
        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, spinning: Bool) {
        label.stringValue = text
        spinner.isHidden = !spinning
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        isHidden = false
    }

    func hide() {
        spinner.stopAnimation(nil)
        isHidden = true
    }
}

final class ThumbItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("ThumbItem")
    private(set) var url: URL?
    private let badge = NSImageView()

    override func loadView() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.cornerRadius = 5
        v.layer?.borderColor = NSColor.controlAccentColor.cgColor
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        badge.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "Video")
        badge.contentTintColor = .white
        badge.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        badge.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(iv)
        v.addSubview(badge)
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
            iv.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4),
            iv.topAnchor.constraint(equalTo: v.topAnchor, constant: 4),
            iv.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -4),
            badge.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            badge.centerYAnchor.constraint(equalTo: v.centerYAnchor),
        ])
        view = v
        imageView = iv
    }

    func configure(_ item: MediaItem, thumbnail: NSImage?) {
        url = item.url
        badge.isHidden = item.kind != .video
        imageView?.image = thumbnail
        view.toolTip = item.url.lastPathComponent
    }

    func setThumbnail(_ image: NSImage) { imageView?.image = image }

    override var isSelected: Bool {
        didSet {
            view.layer?.borderWidth = isSelected ? 2 : 0
            view.layer?.backgroundColor = isSelected ? NSColor.white.withAlphaComponent(0.08).cgColor : nil
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        url = nil
        imageView?.image = nil
    }
}

/// Reports pointer activity anywhere over it, including over the video player.
final class HoverView: NSView {
    var onMouseActivity: (() -> Void)?
    var onMouseExit: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onMouseActivity?() }
    override func mouseMoved(with event: NSEvent) { onMouseActivity?() }
    override func mouseExited(with event: NSEvent) { onMouseExit?() }
}

/// Round translucent ‹ › button floating over the picture.
final class NavButton: NSButton {
    private let normal = NSColor.black.withAlphaComponent(0.45).cgColor
    private let hover = NSColor.black.withAlphaComponent(0.7).cgColor

    convenience init(symbol: String, label: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        symbolConfiguration = .init(pointSize: 22, weight: .semibold)
        contentTintColor = .white
        refusesFirstResponder = true
        toolTip = label
        wantsLayer = true
        layer?.backgroundColor = normal
        layer?.cornerRadius = 26
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 52),
            heightAnchor.constraint(equalToConstant: 52),
        ])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = hover }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = normal }
}

/// Root view: accepts files/folders dropped anywhere on the window.
final class DropView: NSView {
    var onDrop: ((URL) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func firstURL(_ info: NSDraggingInfo) -> URL? {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: opts) as? [URL])?.first
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        firstURL(sender) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = firstURL(sender) else { return false }
        onDrop?(url)
        return true
    }
}

// MARK: - Viewer controller

private enum ToolbarID {
    static let open = NSToolbarItem.Identifier("open")
    static let prev = NSToolbarItem.Identifier("prev")
    static let next = NSToolbarItem.Identifier("next")
    static let rotate = NSToolbarItem.Identifier("rotate")
    static let thumbs = NSToolbarItem.Identifier("thumbs")
    static let fullScreen = NSToolbarItem.Identifier("fullScreen")
    static let trash = NSToolbarItem.Identifier("trash")
    static let slideshow = NSToolbarItem.Identifier("slideshow")
}

@MainActor
final class ViewerController: NSObject, NSWindowDelegate, NSToolbarDelegate,
    NSCollectionViewDataSource, NSCollectionViewDelegate, NSUserInterfaceValidations
{
    let window: NSWindow
    private var items: [MediaItem] = []
    private var index = 0
    private var loadToken = 0
    private var currentImage: DecodedImage?

    private let imagePipeline = ImagePipeline()
    private let converter = VideoConverter()
    private var conversionJob: ConversionJob?
    private var itemStatusObservation: NSKeyValueObservation?

    private let root = DropView()
    private let mediaArea = HoverView()
    private lazy var prevButton = NavButton(
        symbol: "chevron.left", label: "Previous", target: self, action: #selector(showPrevious(_:)))
    private lazy var nextButton = NavButton(
        symbol: "chevron.right", label: "Next", target: self, action: #selector(showNext(_:)))
    private var navHideWork: DispatchWorkItem?
    private var navVisible = false
    private let imageView = ImageCanvasView()
    private let playerView = AVPlayerView()
    private let status = StatusOverlay()
    private let emptyState = NSStackView()
    private let thumbScroll = NSScrollView()
    private let thumbCollection = NSCollectionView()
    private var thumbHeight: NSLayoutConstraint!
    private let thumbCache = NSCache<NSURL, NSImage>()
    private var pendingThumbs = Set<URL>()
    private var thumbsBeforeFullScreen = false
    private var keyMonitor: Any?
    private var scrollMonitor: Any?
    private var contextMonitor: Any?
    private let infoPanel = InfoPanel()
    /// Where Copy / Copy Path / Copy Image write (a private pasteboard in the self-test).
    var pasteboard = NSPasteboard.general

    // Horizontal-swipe navigation state (one swipe = one step).
    private enum SwipeAxis { case horizontal, vertical }
    private var swipeAxis: SwipeAxis?
    private var swipeAccumulated: CGFloat = 0
    private var swipeFired = false
    private var lastWheelNavigation = Date.distantPast

    // Folder watching.
    private var currentDirectory: URL?
    private var directoryWatcher: DispatchSourceFileSystemObject?
    private var rescanTimer: Timer?
    private var pendingRescan: DispatchWorkItem?
    private let scanQueue = DispatchQueue(label: "simpleview.scan", qos: .utility)

    // Slideshow.
    static let slideshowIntervals = [2, 3, 5, 10, 20]
    private var slideshowTimer: Timer?
    private var slideshowPaused = false
    private var slideshowEnteredFullScreen = false
    private var slideStartedAt = Date()
    /// True once the current picture is on screen (or failed to load), so its time starts then.
    private var imageSettled = false
    var slideshowIntervalOverride: Double?  // self-test only
    private var isSlideshowRunning: Bool { slideshowTimer != nil }
    private var slideshowInterval: Double {
        if let slideshowIntervalOverride { return slideshowIntervalOverride }
        let v = UserDefaults.standard.integer(forKey: "SlideshowInterval")
        return Double(Self.slideshowIntervals.contains(v) ? v : 5)
    }

    private var showThumbnails: Bool {
        get { UserDefaults.standard.bool(forKey: "ShowThumbnails") }
        set { UserDefaults.standard.set(newValue, forKey: "ShowThumbnails") }
    }

    private var currentItem: MediaItem? { items.indices.contains(index) ? items[index] : nil }
    private var isFullScreen: Bool { window.styleMask.contains(.fullScreen) }

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()
        thumbCache.countLimit = 3000
        buildUI()
        installKeyMonitor()
        installScrollMonitor()
        installContextMenuMonitor()
        infoPanel.ffprobe = converter.ffprobe
    }

    // MARK: UI construction

    private func buildUI() {
        window.title = "SimpleView"
        window.minSize = NSSize(width: 480, height: 320)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("SimpleViewMainWindow")

        let toolbar = NSToolbar(identifier: "SimpleViewToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        root.onDrop = { [weak self] url in self?.open(url) }
        window.contentView = root

        mediaArea.wantsLayer = true
        mediaArea.layer?.backgroundColor = NSColor.black.cgColor

        imageView.onZoomChange = { [weak self] in self?.updateTitle() }
        imageView.onNeedsFullResolution = { [weak self] in self?.loadFullResolution() }
        imageView.fileURLForDrag = { [weak self] in self?.currentItem?.url }

        playerView.controlsStyle = .floating
        playerView.videoGravity = .resizeAspect
        playerView.showsFullScreenToggleButton = false
        playerView.allowsPictureInPicturePlayback = true
        playerView.isHidden = true

        let title = NSTextField(labelWithString: "Drop an image, video or folder here")
        title.textColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 15)
        let openButton = NSButton(title: "Open…", target: self, action: #selector(openDocument(_:)))
        openButton.bezelStyle = .rounded
        openButton.keyEquivalent = "\r"
        emptyState.setViews([title, openButton], in: .center)
        emptyState.orientation = .vertical
        emptyState.spacing = 12

        let layout: [NSView] = [mediaArea, imageView, playerView, status, emptyState, thumbScroll]
        layout.forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        root.addSubview(mediaArea)
        root.addSubview(thumbScroll)
        mediaArea.addSubview(imageView)
        mediaArea.addSubview(playerView)
        mediaArea.addSubview(prevButton)
        mediaArea.addSubview(nextButton)
        mediaArea.addSubview(emptyState)
        mediaArea.addSubview(status)
        prevButton.alphaValue = 0
        nextButton.alphaValue = 0
        mediaArea.onMouseActivity = { [weak self] in self?.showNavButtons() }
        mediaArea.onMouseExit = { [weak self] in self?.hideNavButtons(force: true) }

        let flow = NSCollectionViewFlowLayout()
        flow.scrollDirection = .horizontal
        flow.itemSize = NSSize(width: 92, height: 92)
        flow.minimumLineSpacing = 4
        flow.minimumInteritemSpacing = 4
        flow.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        thumbCollection.collectionViewLayout = flow
        thumbCollection.register(ThumbItem.self, forItemWithIdentifier: ThumbItem.identifier)
        thumbCollection.dataSource = self
        thumbCollection.delegate = self
        thumbCollection.isSelectable = true
        thumbCollection.allowsEmptySelection = true
        thumbCollection.backgroundColors = [NSColor.windowBackgroundColor]
        // Thumbnails can be dragged out as files (copied), like in Finder.
        thumbCollection.setDraggingSourceOperationMask(.copy, forLocal: false)
        thumbCollection.setDraggingSourceOperationMask([], forLocal: true)
        thumbScroll.documentView = thumbCollection
        thumbScroll.hasHorizontalScroller = true
        thumbScroll.hasVerticalScroller = false
        thumbScroll.autohidesScrollers = true

        thumbHeight = thumbScroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            mediaArea.topAnchor.constraint(equalTo: root.topAnchor),
            mediaArea.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mediaArea.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mediaArea.bottomAnchor.constraint(equalTo: thumbScroll.topAnchor),
            thumbScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            thumbScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            thumbScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            thumbHeight,

            imageView.topAnchor.constraint(equalTo: mediaArea.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: mediaArea.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: mediaArea.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: mediaArea.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: mediaArea.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: mediaArea.bottomAnchor),
            playerView.leadingAnchor.constraint(equalTo: mediaArea.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: mediaArea.trailingAnchor),

            emptyState.centerXAnchor.constraint(equalTo: mediaArea.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: mediaArea.centerYAnchor),
            status.centerXAnchor.constraint(equalTo: mediaArea.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: mediaArea.centerYAnchor),
            status.widthAnchor.constraint(lessThanOrEqualTo: mediaArea.widthAnchor, constant: -40),
            prevButton.leadingAnchor.constraint(equalTo: mediaArea.leadingAnchor, constant: 16),
            prevButton.centerYAnchor.constraint(equalTo: mediaArea.centerYAnchor),
            nextButton.trailingAnchor.constraint(equalTo: mediaArea.trailingAnchor, constant: -16),
            nextButton.centerYAnchor.constraint(equalTo: mediaArea.centerYAnchor),
        ])
        applyThumbnailVisibility(showThumbnails && !items.isEmpty)
        updateTitle()
    }

    private func installScrollMonitor() {
        // Sideways scroll over the picture (or video) flips to the previous/next item.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window, !self.items.isEmpty,
                  self.mediaArea.bounds.contains(self.mediaArea.convert(event.locationInWindow, from: nil))
            else { return event }
            return self.handleHorizontalScroll(event) ? nil : event
        }
    }

    /// Returns true if the event was used for navigation (and should be swallowed).
    private func handleHorizontalScroll(_ event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.option) { return false }  // ⌥-scroll pans
        if currentItem?.kind == .image, imageView.isZoomed { return false }  // image view pans instead
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY

        if event.hasPreciseScrollingDeltas {
            // Trackpad / Magic Mouse: decide the axis once per gesture, fire once per swipe.
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                swipeAxis = nil
                swipeAccumulated = 0
                swipeFired = false
            }
            if !event.momentumPhase.isEmpty { return swipeAxis == .horizontal }  // eat the inertia tail
            if swipeAxis == nil, dx != 0 || dy != 0 {
                swipeAxis = abs(dx) > abs(dy) ? .horizontal : .vertical
            }
            guard swipeAxis == .horizontal else { return false }
            swipeAccumulated += dx
            if !swipeFired, abs(swipeAccumulated) > 40 {
                swipeFired = true
                // Content follows the fingers, like turning pages: swipe left → next.
                if swipeAccumulated < 0 { showNext(nil) } else { showPrevious(nil) }
            }
            return true
        }

        // Mouse with a tilt wheel, or Shift + wheel: one step per click, lightly throttled.
        guard dx != 0, abs(dx) > abs(dy) else { return false }
        if Date().timeIntervalSince(lastWheelNavigation) > 0.2 {
            lastWheelNavigation = Date()
            if dx < 0 { showNext(nil) } else { showPrevious(nil) }
        }
        return true
    }

    // MARK: Context menu

    private func installContextMenuMonitor() {
        // One monitor covers the picture, the video player (which has its own mouse handling)
        // and the thumbnails. Control-click counts as a right-click, as everywhere on macOS.
        contextMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .leftMouseDown && !event.modifierFlags.contains(.control) { return event }
            guard let (item, view) = self.contextTarget(at: event.locationInWindow) else { return event }
            NSMenu.popUpContextMenu(self.contextMenu(for: item), with: event, for: view)
            return nil
        }
    }

    /// The item under a point in window coordinates: a thumbnail, or the picture/video on screen.
    func contextTarget(at point: NSPoint) -> (MediaItem, NSView)? {
        if !thumbScroll.isHidden, thumbScroll.bounds.contains(thumbScroll.convert(point, from: nil)) {
            guard let path = thumbCollection.indexPathForItem(at: thumbCollection.convert(point, from: nil)),
                  items.indices.contains(path.item) else { return nil }
            return (items[path.item], thumbCollection)
        }
        if let item = currentItem, mediaArea.bounds.contains(mediaArea.convert(point, from: nil)) {
            return (item, mediaArea)
        }
        return nil
    }

    func contextMenu(for item: MediaItem) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
            mi.target = self
            mi.representedObject = item.url
            menu.addItem(mi)
        }
        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        openWith.submenu = openWithMenu(for: item.url)
        menu.addItem(openWith)
        menu.addItem(.separator())
        add("Get Info", #selector(getInfo(_:)))
        menu.addItem(.separator())
        add("Copy", #selector(copyFile(_:)))
        if item.kind == .image { add("Copy Image", #selector(copyImage(_:))) }
        add("Copy Path", #selector(copyPath(_:)))
        menu.addItem(.separator())
        add("Show in Finder", #selector(showInFinder(_:)))
        menu.addItem(.separator())
        add("Move to Trash", #selector(moveToTrash(_:)))
        return menu
    }

    /// Apps that can open the file, the default one first (as in Finder), not counting SimpleView.
    private func openWithMenu(for url: URL) -> NSMenu {
        let menu = NSMenu()
        let me = Bundle.main.bundleURL.standardizedFileURL
        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)?.standardizedFileURL
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: url).map(\.standardizedFileURL)
        var seen = Set<String>()
        apps = apps.filter { $0 != me && seen.insert($0.path).inserted }
        let name = { (app: URL) in FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "") }
        apps.sort { a, b in
            if a == defaultApp { return true }
            if b == defaultApp { return false }
            return name(a).localizedStandardCompare(name(b)) == .orderedAscending
        }
        for app in apps {
            let mi = NSMenuItem(title: name(app) + (app == defaultApp ? " (default)" : ""),
                                action: #selector(openWithApp(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = [url, app]
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            mi.image = icon
            menu.addItem(mi)
        }
        if !apps.isEmpty { menu.addItem(.separator()) }
        let other = NSMenuItem(title: "Other…", action: #selector(openWithOther(_:)), keyEquivalent: "")
        other.target = self
        other.representedObject = url
        menu.addItem(other)
        return menu
    }

    /// The item a menu command is about: the one right-clicked, else the one on screen.
    private func targetItem(_ sender: Any?) -> MediaItem? {
        if let url = (sender as? NSMenuItem)?.representedObject as? URL {
            return items.first { $0.url == url } ?? MediaScanner.kind(for: url).map { MediaItem(url: url, kind: $0) }
        }
        return currentItem
    }

    @objc func openWithApp(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [URL], pair.count == 2 else { return }
        NSWorkspace.shared.open([pair[0]], withApplicationAt: pair[1], configuration: NSWorkspace.OpenConfiguration()) {
            [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                NSAlert(error: error).beginSheetModal(for: self.window)
            }
        }
    }

    @objc func openWithOther(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = "Choose an app to open “\(url.lastPathComponent)”"
        panel.prompt = "Open"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let app = panel.url else { return }
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Like Finder's Copy: the file itself, so it can be pasted into Finder, Mail, chats, …
    @objc(copy:) func copyFile(_ sender: Any?) {
        guard let item = targetItem(sender) else { return }
        pasteboard.clearContents()
        pasteboard.writeObjects([item.url as NSURL])
    }

    /// The picture's pixels, for apps that take an image but not a file.
    @objc func copyImage(_ sender: Any?) {
        guard let item = targetItem(sender), item.kind == .image else { return }
        let url = item.url
        Task { [weak self] in
            // Full resolution, camera rotation applied; decoded off the main thread.
            let decoded = await Task.detached(priority: .userInitiated) {
                ImageDecoder.decode(url: url, maxPixel: 16384)
            }.value
            guard let self, let cg = decoded?.frames.first else { return NSSound.beep() }
            let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            self.pasteboard.clearContents()
            self.pasteboard.writeObjects([image])
        }
    }

    @objc func copyPath(_ sender: Any?) {
        guard let item = targetItem(sender) else { return }
        pasteboard.clearContents()
        pasteboard.setString(item.url.path, forType: .string)
    }

    @objc func showInFinder(_ sender: Any?) {
        guard let item = targetItem(sender) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    @objc func getInfo(_ sender: Any?) {
        guard let item = targetItem(sender) else { return }
        // From the menu bar (⌘I) it toggles, like Preview's inspector.
        if !(sender is NSMenuItem && (sender as? NSMenuItem)?.representedObject != nil),
           infoPanel.isVisible, infoPanel.shownURL == item.url {
            infoPanel.close()
            return
        }
        infoPanel.show(item)
    }

    private func installKeyMonitor() {
        // A local monitor sees keys before AVPlayerView / the collection view can swallow them.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.intersection([.command, .control]).isEmpty
            else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let option = event.modifierFlags.contains(.option)
        switch event.keyCode {
        case 123:  // ←
            if option { seekVideo(by: -5) } else { showPrevious(nil) }
            return true
        case 124:  // →
            if option { seekVideo(by: 5) } else { showNext(nil) }
            return true
        case 115:  // Home
            show(index: 0)
            return true
        case 119:  // End
            show(index: items.count - 1)
            return true
        case 49:  // Space: play/pause the video, or pause/resume the slideshow on a picture
            if isSlideshowRunning, currentItem?.kind != .video {
                setSlideshowPaused(!slideshowPaused)
            } else {
                togglePlayback(nil)
            }
            return true
        case 53:  // Esc: slideshow → stop, zoomed → fit, full screen → window
            if isSlideshowRunning {
                stopSlideshow()
                return true
            }
            if imageView.isZoomed {
                imageView.zoomToFit()
                return true
            }
            if isFullScreen {
                window.toggleFullScreen(nil)
                return true
            }
            return false
        case 51, 117:  // Delete, Forward Delete
            moveToTrash(nil)
            return true
        default:
            break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "r": rotate(nil)
        case "t": toggleThumbnails(nil)
        case "f": window.toggleFullScreen(nil)
        case "s": toggleSlideshow(nil)
        case "=", "+": zoomIn(nil)
        case "-": zoomOut(nil)
        case "0": zoomToFit(nil)
        case "1": zoomToActualSize(nil)
        default: return false
        }
        return true
    }

    // MARK: Opening

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose an image, video, or folder"
        if let dir = currentItem?.url.deletingLastPathComponent() { panel.directoryURL = dir }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.open(url)
        }
    }

    func open(_ url: URL) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        let directory = isDir.boolValue ? url : url.deletingLastPathComponent()
        let list = MediaScanner.scan(directory: directory)

        stopVideo()
        imagePipeline.removeAll()
        items = list
        var target = 0
        if !isDir.boolValue {
            let name = url.lastPathComponent
            if let i = list.firstIndex(where: { $0.url.lastPathComponent == name }) {
                target = i
            } else {
                // Opened a file whose extension we don't list (or a hidden one): try it anyway.
                items.insert(MediaItem(url: url, kind: MediaScanner.kind(for: url) ?? .image), at: 0)
            }
        }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        watchDirectory(directory)
        thumbCollection.reloadData()
        applyThumbnailVisibility(showThumbnails && !items.isEmpty)
        if items.isEmpty {
            showEmptyState()
            NSSound.beep()
            return
        }
        show(index: target)
    }

    // MARK: Folder watching

    /// Re-read the folder when it changes (kqueue), plus a slow periodic rescan as a fallback for
    /// network/external volumes that don't deliver change events.
    private func watchDirectory(_ directory: URL) {
        directoryWatcher?.cancel()
        directoryWatcher = nil
        rescanTimer?.invalidate()
        currentDirectory = directory

        let fd = Darwin.open(directory.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .link], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.scheduleRescan(after: 0.5) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            directoryWatcher = source
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRescan(after: 0) }
        }
        timer.tolerance = 3
        rescanTimer = timer
    }

    private func scheduleRescan(after delay: Double) {
        // Debounce: a file copy fires several events; wait for things to settle.
        pendingRescan?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rescan() }
        pendingRescan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func rescan() {
        guard let directory = currentDirectory else { return }
        scanQueue.async { [weak self] in
            let list = MediaScanner.scan(directory: directory)
            DispatchQueue.main.async {
                guard let self, self.currentDirectory == directory else { return }
                self.apply(rescanned: list)
            }
        }
    }

    /// Merge a fresh folder listing without disturbing what's on screen (zoom, playing video, …).
    private func apply(rescanned fresh: [MediaItem]) {
        var list = fresh
        let current = currentItem
        // Keep a file that was opened explicitly but isn't part of the listing (e.g. hidden).
        if let current, !list.contains(current), FileManager.default.fileExists(atPath: current.url.path) {
            list.insert(current, at: 0)
        }
        guard list != items else { return }

        let removed = Set(items.map(\.url)).subtracting(list.map(\.url))
        for url in removed {
            imagePipeline.remove(url)
            thumbCache.removeObject(forKey: url as NSURL)
        }
        let wasEmpty = items.isEmpty
        let oldIndex = index
        items = list
        thumbCollection.reloadData()

        if items.isEmpty {
            showEmptyState()
        } else if let current, let newIndex = items.firstIndex(of: current) {
            index = newIndex  // same item stays on screen; only its position changed
            updateTitle()
            syncThumbnailSelection()
            window.toolbar?.validateVisibleItems()
        } else {
            // Current file vanished (or the folder was empty): show the nearest remaining one.
            if wasEmpty { applyThumbnailVisibility(showThumbnails) }
            show(index: min(oldIndex, items.count - 1))
        }
    }

    private func showEmptyState() {
        stopSlideshow()
        stopVideo()
        loadToken += 1
        index = 0
        currentImage = nil
        imageView.show(nil)
        imageView.isHidden = false
        playerView.isHidden = true
        status.hide()
        applyThumbnailVisibility(false)
        updateTitle()
        emptyState.isHidden = false
        window.toolbar?.validateVisibleItems()
    }

    // MARK: Display

    private func show(index newIndex: Int) {
        guard items.indices.contains(newIndex) else { return }
        index = newIndex
        loadToken += 1
        let token = loadToken
        let item = items[newIndex]

        stopVideo()
        status.hide()
        emptyState.isHidden = true
        if infoPanel.isVisible { infoPanel.update(item) }
        currentImage = nil
        imageSettled = false
        slideStartedAt = Date()
        imageView.rotation = 0
        updateTitle()
        syncThumbnailSelection()

        switch item.kind {
        case .image:
            playerView.isHidden = true
            imageView.isHidden = false
            imagePipeline.maxPixel = maxDisplayPixels()
            if let cached = imagePipeline.cached(item.url) {
                currentImage = cached
                imageSettled = true
                imageView.show(cached)
            } else {
                // Keep the previous picture up while decoding; only show a spinner if it's slow.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, token == self.loadToken, self.imagePipeline.cached(item.url) == nil else { return }
                    self.status.show("Loading…", spinning: true)
                }
                imagePipeline.load(item.url) { [weak self] image in
                    guard let self, token == self.loadToken else { return }
                    self.status.hide()
                    self.currentImage = image
                    self.imageSettled = true
                    self.imageView.show(image)
                    if image == nil { self.status.show("Can't display “\(item.url.lastPathComponent)”", spinning: false) }
                }
            }
            prefetchNeighbors(of: newIndex)
        case .video:
            imageView.show(nil)
            imageView.isHidden = true
            playerView.isHidden = false
            openVideo(item.url, token: token)
        }
        window.toolbar?.validateVisibleItems()
    }

    private func prefetchNeighbors(of i: Int) {
        guard items.count > 1 else { return }
        // Wrap so the first picture is already decoded when you scroll past the last one (and vice versa).
        let neighbors = Set([i + 1, i - 1, i + 2].map { ($0 + items.count) % items.count }).subtracting([i])
        for j in neighbors where items[j].kind == .image {
            imagePipeline.load(items[j].url)
        }
    }

    /// Largest size an image can be drawn at on any attached screen, in pixels.
    private func maxDisplayPixels() -> Int {
        let screens = NSScreen.screens.isEmpty ? [window.screen].compactMap { $0 } : NSScreen.screens
        let px = screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }.max() ?? 4096
        return max(Int(px), 1024)
    }

    private func loadFullResolution() {
        guard let item = currentItem, item.kind == .image, let image = currentImage else { return }
        let token = loadToken
        // 16384 px is the GPU texture limit on Apple silicon.
        let longest = Int(max(image.originalSize.width, image.originalSize.height))
        guard longest > 0 else { return }
        imagePipeline.loadFullResolution(item.url, maxPixel: min(longest, 16384)) { [weak self] full in
            guard let self, token == self.loadToken, let full else { return }
            self.imageView.upgradeContents(full)
        }
    }

    // MARK: On-screen navigation buttons

    private func updateNavButtons() {
        prevButton.isHidden = items.count <= 1
        nextButton.isHidden = items.count <= 1
    }

    /// Fade the ‹ › buttons in on pointer movement; fade out after a moment of stillness.
    private func showNavButtons() {
        guard !items.isEmpty else { return }
        updateNavButtons()
        if !navVisible {
            navVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                prevButton.animator().alphaValue = 1
                nextButton.animator().alphaValue = 1
            }
        }
        navHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideNavButtons(force: false) }
        navHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func hideNavButtons(force: Bool) {
        guard navVisible else { return }
        let pointer = window.mouseLocationOutsideOfEventStream
        let overButton = [prevButton, nextButton].contains {
            !$0.isHidden && $0.convert($0.bounds, to: nil).contains(pointer)
        }
        if overButton && !force {
            showNavButtons()  // keep them up while hovering a button
            return
        }
        navHideWork?.cancel()
        navVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.3
            prevButton.animator().alphaValue = 0
            nextButton.animator().alphaValue = 0
        }
    }

    private func updateTitle() {
        updateNavButtons()
        let image = currentImage
        guard let item = currentItem else {
            window.title = "SimpleView"
            window.subtitle = ""
            return
        }
        window.title = item.url.lastPathComponent
        window.representedURL = item.url
        var subtitle = "\(index + 1) of \(items.count)"
        if let image, image.originalSize.width > 0 {
            subtitle += "  ·  \(Int(image.originalSize.width)) × \(Int(image.originalSize.height))"
        }
        if imageView.isZoomed {
            subtitle += "  ·  \(Int((imageView.pointsPerPixel * 100).rounded()))%"
        }
        if isSlideshowRunning {
            subtitle += slideshowPaused ? "  ·  Slideshow paused" : "  ·  Slideshow"
        }
        window.subtitle = subtitle
    }

    // MARK: Video

    private func openVideo(_ url: URL, token: Int) {
        if let converted = converter.alreadyConverted(url) {
            play(converted, original: url, token: token)
            return
        }
        Task { @MainActor [weak self] in
            let asset = AVURLAsset(url: url)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            guard let self, token == self.loadToken else { return }
            if playable {
                self.play(asset, original: url, token: token)
            } else {
                self.convertAndPlay(url, token: token)
            }
        }
    }

    private func play(_ url: URL, original: URL, token: Int) {
        play(AVURLAsset(url: url), original: original, token: token)
    }

    private func play(_ asset: AVURLAsset, original: URL, token: Int) {
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.preventsDisplaySleepDuringVideoPlayback = true
        playerView.player = player
        status.hide()
        if isSlideshowRunning && !slideshowPaused { player.play() }

        let fromConversion = converter.isConvertedOutput(asset.url)
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "Playback failed"
            DispatchQueue.main.async {
                guard let self, token == self.loadToken else { return }
                // "Playable" container with a codec AVFoundation can't actually decode: convert it.
                if fromConversion {
                    self.status.show(message, spinning: false)
                } else {
                    self.stopVideo()
                    self.convertAndPlay(original, token: token)
                }
            }
        }
    }

    private func convertAndPlay(_ url: URL, token: Int) {
        status.show("Preparing video…", spinning: true)
        conversionJob = converter.convert(
            url,
            progress: { [weak self] p in
                guard let self, token == self.loadToken else { return }
                self.status.show("Converting for playback… \(Int(p * 100))%", spinning: true)
            },
            completion: { [weak self] result in
                guard let self, token == self.loadToken else { return }
                self.conversionJob = nil
                switch result {
                case .success(let out):
                    self.play(out, original: url, token: token)
                case .failure(let error):
                    self.status.show(error.localizedDescription, spinning: false)
                }
            })
    }

    private func stopVideo() {
        conversionJob?.cancel()
        conversionJob = nil
        itemStatusObservation = nil
        playerView.player?.pause()
        playerView.player = nil
    }

    private func seekVideo(by seconds: Double) {
        guard let player = playerView.player else { return }
        let target = CMTimeAdd(player.currentTime(), CMTime(seconds: seconds, preferredTimescale: 600))
        player.seek(to: CMTimeMaximum(target, .zero))
    }

    // MARK: Actions

    // Previous/next wrap around, so scrolling past the last picture carries straight on to the first.
    @objc func showPrevious(_ sender: Any?) {
        guard items.count > 1 else { return }
        show(index: (index - 1 + items.count) % items.count)
    }

    @objc func showNext(_ sender: Any?) {
        guard items.count > 1 else { return }
        show(index: (index + 1) % items.count)
    }

    @objc func rotate(_ sender: Any?) {
        guard currentItem?.kind == .image else { return }
        imageView.rotation = (imageView.rotation + 90) % 360
    }

    @objc func zoomIn(_ sender: Any?) {
        if currentItem?.kind == .image { imageView.zoomIn() }
    }

    @objc func zoomOut(_ sender: Any?) {
        if currentItem?.kind == .image { imageView.zoomOut() }
    }

    @objc func zoomToFit(_ sender: Any?) {
        if currentItem?.kind == .image { imageView.zoomToFit() }
    }

    @objc func zoomToActualSize(_ sender: Any?) {
        if currentItem?.kind == .image { imageView.zoomToActualSize() }
    }

    // MARK: Slideshow

    @objc func toggleSlideshow(_ sender: Any?) {
        if isSlideshowRunning { stopSlideshow() } else { startSlideshow(fullScreen: true) }
    }

    @objc func setSlideshowInterval(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "SlideshowInterval")
        slideStartedAt = Date()
    }

    /// Steps through the folder (looping), full screen. Pictures stay up for the chosen interval;
    /// videos play to the end before moving on.
    func startSlideshow(fullScreen: Bool) {
        guard items.count > 1, !isSlideshowRunning else { return }
        slideshowPaused = false
        slideStartedAt = Date()
        if imageView.isZoomed { imageView.zoomToFit() }
        if fullScreen && !isFullScreen {
            slideshowEnteredFullScreen = true
            window.toggleFullScreen(nil)
        }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.slideshowTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        slideshowTimer = timer
        if currentItem?.kind == .video { playerView.player?.play() }
        NSCursor.setHiddenUntilMouseMoves(true)
        slideshowStateChanged()
    }

    func stopSlideshow() {
        guard let timer = slideshowTimer else { return }
        timer.invalidate()
        slideshowTimer = nil
        setSlideshowPaused(false)
        if slideshowEnteredFullScreen {
            slideshowEnteredFullScreen = false
            if isFullScreen { window.toggleFullScreen(nil) }
        }
        slideshowStateChanged()
    }

    private func setSlideshowPaused(_ paused: Bool) {
        guard paused != slideshowPaused else { return }
        slideshowPaused = paused
        if paused {
            status.show("Slideshow paused — press Space to continue", spinning: false)
        } else {
            status.hide()
            slideStartedAt = Date()  // give the current picture its full time again
        }
        updateTitle()
    }

    private func slideshowStateChanged() {
        updateTitle()
        if let item = window.toolbar?.items.first(where: { $0.itemIdentifier == ToolbarID.slideshow }) {
            let running = isSlideshowRunning
            item.image = NSImage(systemSymbolName: running ? "stop.circle" : "play.rectangle",
                                 accessibilityDescription: running ? "Stop Slideshow" : "Slideshow")
            item.toolTip = running ? "Stop Slideshow (Esc)" : "Slideshow (S)"
        }
        window.toolbar?.validateVisibleItems()
    }

    private func slideshowTick() {
        guard !slideshowPaused, let item = currentItem else { return }
        guard items.count > 1 else { return stopSlideshow() }
        let elapsed = Date().timeIntervalSince(slideStartedAt)
        switch item.kind {
        case .image:
            // Time a picture from when it appears, not from when it started loading.
            guard imageSettled else {
                slideStartedAt = Date()
                return
            }
            if elapsed >= slideshowInterval { advanceSlide() }
        case .video:
            if let player = playerView.player, let playing = player.currentItem {
                // Wait for the end; a video the user paused stays until they resume it.
                if playing.status == .failed {
                    if elapsed >= slideshowInterval { advanceSlide() }
                } else if playing.duration.isNumeric, playing.duration.seconds > 0,
                          player.currentTime().seconds >= playing.duration.seconds - 0.05 {
                    advanceSlide()
                }
            } else if conversionJob == nil, elapsed >= slideshowInterval {
                advanceSlide()  // couldn't be played (the error is on screen): move on
            }
        }
    }

    private func advanceSlide() {
        showNext(nil)
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    // MARK: Trash (with undo)

    @objc func moveToTrash(_ sender: Any?) {
        guard let item = targetItem(sender) else { return }
        if UserDefaults.standard.bool(forKey: "SkipTrashConfirmation") {
            trash(item)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Move “\(item.url.lastPathComponent)” to the Trash?"
        alert.informativeText = "You can undo this with ⌘Z."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: "SkipTrashConfirmation")
            }
            self?.trash(item)
        }
    }

    private func trash(_ item: MediaItem) {
        guard let i = items.firstIndex(of: item) else { return }
        if i == index { stopVideo() }
        var resulting: NSURL?
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: &resulting)
        } catch {
            NSAlert(error: error).beginSheetModal(for: window)
            return
        }
        removeItem(at: i)
        if let trashed = resulting as URL? {
            window.undoManager?.registerUndo(withTarget: self) { target in
                MainActor.assumeIsolated { target.restore(trashed, to: item) }
            }
            window.undoManager?.setActionName("Move to Trash")
        }
    }

    private func restore(_ trashed: URL, to item: MediaItem) {
        do {
            try FileManager.default.moveItem(at: trashed, to: item.url)
        } catch {
            NSAlert(error: error).beginSheetModal(for: window)
            return
        }
        window.undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.trash(item) }
        }
        window.undoManager?.setActionName("Move to Trash")
        open(item.url)
    }

    private func removeItem(at i: Int) {
        let url = items[i].url
        items.remove(at: i)
        thumbCache.removeObject(forKey: url as NSURL)
        imagePipeline.remove(url)
        thumbCollection.deleteItems(at: [IndexPath(item: i, section: 0)])
        if items.isEmpty {
            showEmptyState()
        } else if i == index {
            show(index: min(i, items.count - 1))
        } else {
            if i < index { index -= 1 }
            updateTitle()
            syncThumbnailSelection()
        }
    }

    @objc func togglePlayback(_ sender: Any?) {
        guard let player = playerView.player else { return }
        if player.timeControlStatus == .paused {
            if let item = player.currentItem, item.duration.isNumeric,
               player.currentTime() >= item.duration {
                player.seek(to: .zero)
            }
            player.play()
        } else {
            player.pause()
        }
    }

    @objc func toggleThumbnails(_ sender: Any?) {
        guard !items.isEmpty else { return }
        showThumbnails.toggle()
        applyThumbnailVisibility(showThumbnails)
    }

    @objc func toggleFullScreenAction(_ sender: Any?) {
        window.toggleFullScreen(sender)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        let isMain = NSApp.keyWindow === window || NSApp.keyWindow == nil
        switch item.action {
        case #selector(showPrevious(_:)), #selector(showNext(_:)): return isMain && items.count > 1
        case #selector(rotate(_:)), #selector(zoomIn(_:)), #selector(zoomOut(_:)),
             #selector(zoomToFit(_:)), #selector(zoomToActualSize(_:)):
            return isMain && currentItem?.kind == .image && imageView.hasImage
        case #selector(moveToTrash(_:)): return targetItem(item) != nil && (isMain || item is NSMenuItem)
        case #selector(copyFile(_:)), #selector(copyPath(_:)), #selector(showInFinder(_:)), #selector(getInfo(_:)):
            return targetItem(item) != nil
        case #selector(copyImage(_:)): return targetItem(item)?.kind == .image
        case #selector(togglePlayback(_:)): return isMain && playerView.player != nil
        case #selector(toggleSlideshow(_:)):
            if let menuItem = item as? NSMenuItem {
                menuItem.title = isSlideshowRunning ? "Stop Slideshow" : "Start Slideshow"
            }
            return isMain && (isSlideshowRunning || items.count > 1)
        case #selector(setSlideshowInterval(_:)):
            if let menuItem = item as? NSMenuItem {
                menuItem.state = menuItem.tag == Int(slideshowInterval) ? .on : .off
            }
            return true
        case #selector(toggleThumbnails(_:)):
            if let menuItem = item as? NSMenuItem { menuItem.state = showThumbnails ? .on : .off }
            return isMain && !items.isEmpty
        default: return true
        }
    }

    // MARK: Thumbnails

    private func applyThumbnailVisibility(_ visible: Bool) {
        thumbScroll.isHidden = !visible
        thumbHeight.constant = visible ? 106 : 0
        if visible {
            root.layoutSubtreeIfNeeded()
            syncThumbnailSelection()
        }
    }

    private func syncThumbnailSelection() {
        guard items.indices.contains(index) else { return }
        let path = IndexPath(item: index, section: 0)
        thumbCollection.selectionIndexPaths = [path]
        if !thumbScroll.isHidden {
            thumbCollection.scrollToItems(at: [path], scrollPosition: .centeredHorizontally)
        }
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(
        _ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: ThumbItem.identifier, for: indexPath)
        guard let thumb = cell as? ThumbItem, items.indices.contains(indexPath.item) else { return cell }
        let media = items[indexPath.item]
        let cached = thumbCache.object(forKey: media.url as NSURL)
        thumb.configure(media, thumbnail: cached)
        if cached == nil { requestThumbnail(media.url) }
        return thumb
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let path = indexPaths.first, path.item != index else { return }
        show(index: path.item)
    }

    func collectionView(
        _ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent
    ) -> Bool { true }

    func collectionView(
        _ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath
    ) -> NSPasteboardWriting? {
        items.indices.contains(indexPath.item) ? items[indexPath.item].url as NSURL : nil
    }

    private func requestThumbnail(_ url: URL) {
        guard !pendingThumbs.contains(url) else { return }
        pendingThumbs.insert(url)
        // QuickLook handles images and videos, uses embedded/system-cached thumbnails,
        // and runs out of process — far cheaper than decoding every full-size file.
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: 84, height: 84),
            scale: window.backingScaleFactor, representationTypes: .all)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
            let image = rep?.nsImage
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingThumbs.remove(url)
                guard let image else { return }
                self.thumbCache.setObject(image, forKey: url as NSURL)
                for case let cell as ThumbItem in self.thumbCollection.visibleItems() where cell.url == url {
                    cell.setThumbnail(image)
                }
            }
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarID.open, .flexibleSpace, ToolbarID.prev, ToolbarID.next, .space,
         ToolbarID.rotate, ToolbarID.thumbs, ToolbarID.trash, ToolbarID.slideshow, ToolbarID.fullScreen]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let spec: (String, String, Selector)
        switch id {
        case ToolbarID.open: spec = ("Open", "folder", #selector(openDocument(_:)))
        case ToolbarID.prev: spec = ("Previous", "chevron.left", #selector(showPrevious(_:)))
        case ToolbarID.next: spec = ("Next", "chevron.right", #selector(showNext(_:)))
        case ToolbarID.rotate: spec = ("Rotate", "rotate.right", #selector(rotate(_:)))
        case ToolbarID.thumbs: spec = ("Thumbnails", "rectangle.bottomthird.inset.filled", #selector(toggleThumbnails(_:)))
        case ToolbarID.trash: spec = ("Move to Trash", "trash", #selector(moveToTrash(_:)))
        case ToolbarID.slideshow: spec = ("Slideshow", "play.rectangle", #selector(toggleSlideshow(_:)))
        case ToolbarID.fullScreen: spec = ("Full Screen", "arrow.up.left.and.arrow.down.right", #selector(toggleFullScreenAction(_:)))
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = spec.0
        item.paletteLabel = spec.0
        item.toolTip = spec.0
        item.image = NSImage(systemSymbolName: spec.1, accessibilityDescription: spec.0)
        item.target = self
        item.action = spec.2
        item.isBordered = true
        return item
    }

    // MARK: Window delegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        thumbsBeforeFullScreen = !thumbScroll.isHidden
        applyThumbnailVisibility(false)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        applyThumbnailVisibility(thumbsBeforeFullScreen)
        // Leaving the slideshow's full screen some other way (⌃⌘F, the green button) ends it too.
        if slideshowEnteredFullScreen {
            slideshowEnteredFullScreen = false
            stopSlideshow()
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        imagePipeline.maxPixel = maxDisplayPixels()
    }

    func windowWillClose(_ notification: Notification) {
        stopSlideshow()
        stopVideo()
    }

    func shutdown() {
        slideshowTimer?.invalidate()
        stopVideo()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let contextMonitor { NSEvent.removeMonitor(contextMonitor) }
        directoryWatcher?.cancel()
        rescanTimer?.invalidate()
        converter.cleanup()
    }
}

#if SELFTEST
// Smoke test driven by tests/selftest.sh (built with `-D SELFTEST`, never part of the release build).
// Steps through every item via the real UI paths and logs what it observes.
extension ViewerController {
    func runSelfTest() {
        Task { @MainActor in
            @MainActor func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) -> Bool {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, characters: chars,
                                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
                return handleKey(e)
            }
            func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
            print("items:", items.map { $0.url.lastPathComponent })
            _ = key(115, "")  // Home
            for i in 0..<items.count {
                if i > 0 { _ = key(124, "") }  // →
                let item = items[index]
                let t0 = Date()
                var outcome = "timeout"
                while Date().timeIntervalSince(t0) < 20 {
                    await sleep(0.05)
                    if item.kind == .image, let img = imagePipeline.cached(item.url) {
                        outcome = "image \(img.displaySize.width)x\(img.displaySize.height) frames=\(img.frames.count)"; break
                    }
                    if item.kind == .video, playerView.player?.currentItem?.status == .readyToPlay {
                        outcome = "video ready" + (converter.alreadyConverted(item.url) != nil ? " (converted)" : ""); break
                    }
                    if !status.isHidden, !(status.subviews.first?.subviews.compactMap { $0 as? NSProgressIndicator }.first.map { !$0.isHidden } ?? false) {
                        outcome = "status/error"; break
                    }
                }
                print(String(format: "[%d] %@ -> %@ in %.2fs | title=%@ | %@", index, item.url.lastPathComponent, outcome,
                             Date().timeIntervalSince(t0), window.title, window.subtitle))
                if item.kind == .video, let p = playerView.player {
                    _ = key(49, " ")  // Space → play
                    await sleep(ProcessInfo.processInfo.environment["SV_PLAY"].flatMap(Double.init) ?? 1.5)
                    let tracks = p.currentItem?.tracks.compactMap { $0.assetTrack?.mediaType.rawValue } ?? []
                    print(String(format: "     played to %.2fs, tracks=%@, rate=%.1f", p.currentTime().seconds, tracks, p.rate))
                    _ = key(49, " ")
                }
                if item.kind == .image {
                    _ = key(15, "r")
                    print("     rotate key -> rotation=\(imageView.rotation)")
                }
            }
            // Zoom on the big PNG.
            if let big = items.firstIndex(where: { $0.url.lastPathComponent == "big.png" }) {
                show(index: big)
                await sleep(0.5)
                let before = imageView.contentsPixelWidth
                _ = key(18, "1")
                // The full-resolution decode is asynchronous and slow on CI machines: poll for it.
                let t0 = Date()
                while imageView.contentsPixelWidth <= before, Date().timeIntervalSince(t0) < 15 {
                    await sleep(0.1)
                }
                print("zoom '1': zoomed=\(imageView.isZoomed) ppp=\(imageView.pointsPerPixel) bitmap \(before) -> \(imageView.contentsPixelWidth) | \(window.subtitle)")
                _ = key(24, "=")
                print("zoom '=': ppp=\(imageView.pointsPerPixel) | \(window.subtitle)")
                _ = key(53, "")
                print("Esc: zoomed=\(imageView.isZoomed) | \(window.subtitle)")
                let mid = CGPoint(x: imageView.bounds.midX + 100, y: imageView.bounds.midY)
                imageView.smartZoom(at: mid)
                await sleep(0.5)
                print("smart zoom: zoom=\(imageView.zoom) | \(window.subtitle)")
                imageView.smartZoom(at: mid)
                await sleep(0.5)
                print("smart zoom again: zoomed=\(imageView.isZoomed)")
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0),
                   let ev = NSEvent(cgEvent: cg) {
                    imageView.scrollWheel(with: ev)
                    print("scroll wheel +3 lines: zoom=\(imageView.zoom) (inverted=\(ev.isDirectionInvertedFromDevice))")
                    imageView.zoomToFit()
                }
                await sleep(0.4)
                let before2 = index
                nextButton.performClick(nil)
                let afterNext = index
                prevButton.performClick(nil)
                print("nav buttons: \(before2) -> next \(afterNext) -> prev \(index); prevHidden=\(prevButton.isHidden) nextHidden=\(nextButton.isHidden)")
                show(index: 0)
                print("at first item: prevHidden=\(prevButton.isHidden) nextHidden=\(nextButton.isHidden)")
                _ = key(123, "")
                print("wrap: ← from first -> index \(index) of \(items.count)")
                await sleep(0.3)
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: -1, wheel3: 0) {
                    _ = handleHorizontalScroll(NSEvent(cgEvent: cg)!)
                }
                print("wrap: swipe next from last -> index \(index), first image cached=\(imagePipeline.cached(items[0].url) != nil)")
            }
            // Trash + undo on the first JPEG.
            if let j = items.firstIndex(where: { $0.url.pathExtension == "jpg" }) {
                show(index: j)
                await sleep(0.3)
                let victim = items[j]
                let count = items.count
                trash(victim)
                print("trash: exists=\(FileManager.default.fileExists(atPath: victim.url.path)) items \(count)->\(items.count) now=\(window.title)")
                window.undoManager?.undo()
                await sleep(0.3)
                print("undo: exists=\(FileManager.default.fileExists(atPath: victim.url.path)) items=\(items.count) now=\(window.title)")
            }
            // Horizontal wheel (tilt / Shift+wheel) navigates when not zoomed.
            show(index: 0)
            await sleep(0.3)
            if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: -1, wheel3: 0),
               let ev = NSEvent(cgEvent: cg) {
                let used = handleHorizontalScroll(ev)
                print("h-scroll dx=\(ev.scrollingDeltaX): used=\(used) index 0 -> \(index)")
                await sleep(0.3)
                _ = handleHorizontalScroll(NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 1, wheel3: 0)!)!)
                print("h-scroll back: index=\(index)")
            }
            // Folder watching: add a file and remove another behind the app's back.
            let dir = items[0].url.deletingLastPathComponent()
            let showing = window.title
            let n0 = items.count
            try? FileManager.default.copyItem(at: dir.appendingPathComponent("IMG_2.jpg"), to: dir.appendingPathComponent("IMG_5.jpg"))
            await sleep(1.5)
            print("after external add: items \(n0) -> \(items.count), still showing \(window.title) (was \(showing)), has IMG_5=\(items.contains { $0.url.lastPathComponent == "IMG_5.jpg" })")
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("IMG_10.jpg"))
            await sleep(1.5)
            print("after external delete: items=\(items.map { $0.url.lastPathComponent }) showing=\(window.title) | \(window.subtitle)")
            _ = key(17, "t")
            await sleep(1)
            print("thumbnails visible=\(!thumbScroll.isHidden) cached=\(thumbCache.totalCostLimit >= 0 ? items.filter { thumbCache.object(forKey: $0.url as NSURL) != nil }.count : 0)/\(items.count)")
            _ = key(17, "t")
            // Rapid navigation: stale loads must not overwrite the final item.
            for _ in 0..<items.count { _ = key(123, "") }
            await sleep(2)
            print("after rapid ← : index=\(index) title=\(window.title) player=\(playerView.player != nil)")
            // Slideshow: advances by itself, Space pauses it on a picture, Esc stops it.
            if let start = items.firstIndex(where: { $0.kind == .image }) {
                show(index: start)
                await sleep(0.5)
                slideshowIntervalOverride = 0.6
                startSlideshow(fullScreen: false)
                await sleep(1.8)
                print("slideshow: running=\(isSlideshowRunning) advanced=\(index != start) index \(start) -> \(index) | \(window.subtitle)")
                show(index: start)
                await sleep(0.5)
                _ = key(49, " ")
                await sleep(1.5)
                print("slideshow paused: paused=\(slideshowPaused) stayed=\(index == start) | \(window.subtitle)")
                _ = key(49, " ")
                _ = key(53, "")
                print("slideshow Esc: running=\(isSlideshowRunning) paused=\(slideshowPaused)")
                slideshowIntervalOverride = nil
            }
            // Drag out: the picture and the thumbnails hand over the file itself.
            let canvasURL = imageView.fileURLForDrag?()
            let thumbWriter = collectionView(thumbCollection, pasteboardWriterForItemAt: IndexPath(item: index, section: 0)) as? NSURL
            print("drag: canvas=\(canvasURL?.lastPathComponent ?? "nil") thumb=\(thumbWriter?.lastPathComponent ?? "nil") current=\(items[index].url.lastPathComponent)")
            // Right-click menu, Copy / Copy Path / Copy Image, and Get Info.
            if let i = items.firstIndex(where: { $0.url.lastPathComponent == "photo.heic" }) {
                let target = items[i]
                let menu = contextMenu(for: target)
                print("context menu: \(menu.items.filter { !$0.isSeparatorItem }.map(\.title))")
                pasteboard = NSPasteboard(name: NSPasteboard.Name("SimpleView.selftest"))
                let sender = NSMenuItem()
                sender.representedObject = target.url
                copyFile(sender)
                let copied = (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
                copyPath(sender)
                let path = pasteboard.string(forType: .string)
                print("copy: file=\(copied?.lastPathComponent ?? "nil") path ok=\(path == target.url.path)")
                copyImage(sender)
                let t0 = Date()
                while !pasteboard.canReadObject(forClasses: [NSImage.self]), Date().timeIntervalSince(t0) < 10 { await sleep(0.1) }
                print("copy image: \(pasteboard.canReadObject(forClasses: [NSImage.self]))")
                pasteboard = .general

                show(index: i)
                await sleep(0.3)
                let center = mediaArea.convert(NSPoint(x: mediaArea.bounds.midX, y: mediaArea.bounds.midY), to: nil)
                let onCanvas = contextTarget(at: center)?.0 == target
                _ = key(17, "t")
                await sleep(0.8)
                let other = (i + 1) % items.count
                var onThumb = false
                if let frame = thumbCollection.layoutAttributesForItem(at: IndexPath(item: other, section: 0))?.frame {
                    thumbCollection.scrollToItems(at: [IndexPath(item: other, section: 0)], scrollPosition: .centeredHorizontally)
                    await sleep(0.3)
                    let p = thumbCollection.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
                    onThumb = contextTarget(at: p)?.0 == items[other]
                }
                _ = key(17, "t")
                print("right-click: canvas=\(onCanvas) thumb=\(onThumb)")

                getInfo(sender)
                let t1 = Date()
                while infoPanel.renderedText.isEmpty, Date().timeIntervalSince(t1) < 10 { await sleep(0.1) }
                print("info panel: visible=\(infoPanel.isVisible) | \(infoPanel.renderedText)")
                infoPanel.close()
            }
            // Info for a geotagged photo (EXIF + GPS written here with ImageIO) and for videos.
            let geo = FileManager.default.temporaryDirectory.appendingPathComponent("simpleview-geo-\(getpid()).jpg")
            if let cg = imagePipeline.cached(items[index].url)?.frames.first ?? currentImage?.frames.first,
               let dest = CGImageDestinationCreateWithURL(geo as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                let props: [CFString: Any] = [
                    kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 15 Pro"],
                    kCGImagePropertyExifDictionary: [
                        kCGImagePropertyExifDateTimeOriginal: "2024:06:01 12:34:56",
                        kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
                        kCGImagePropertyExifFNumber: 1.8, kCGImagePropertyExifExposureTime: 1.0 / 120,
                        kCGImagePropertyExifISOSpeedRatings: [50], kCGImagePropertyExifFocalLength: 6.9,
                        kCGImagePropertyExifFocalLenIn35mmFilm: 24,
                    ],
                    kCGImagePropertyGPSDictionary: [
                        kCGImagePropertyGPSLatitude: 47.3769, kCGImagePropertyGPSLatitudeRef: "N",
                        kCGImagePropertyGPSLongitude: 8.5417, kCGImagePropertyGPSLongitudeRef: "E",
                        kCGImagePropertyGPSAltitude: 408.0, kCGImagePropertyGPSAltitudeRef: 0,
                    ],
                ]
                CGImageDestinationAddImage(dest, cg, props as CFDictionary)
                CGImageDestinationFinalize(dest)
                let r = await MediaInfo.gather(geo, kind: .image, ffprobe: converter.ffprobe)
                let text = r.sections.flatMap { s in s.rows.map { "\($0.label)=\($0.value)" } }.joined(separator: "; ")
                print("info geo: \(text) | lat=\(r.latitude ?? 0)")
                try? FileManager.default.removeItem(at: geo)
            }
            for name in ["clip_h264.mp4", "clip_vp9.webm"] {
                guard let v = items.first(where: { $0.url.lastPathComponent == name }) else { continue }
                let r = await MediaInfo.gather(v.url, kind: .video, ffprobe: converter.ffprobe)
                print("info \(v.url.pathExtension): \(r.sections.flatMap { s in s.rows.map { "\($0.label)=\($0.value)" } }.joined(separator: "; "))")
            }
            print("SELFTEST DONE")
            NSApp.terminate(nil)
        }
    }
}
#endif

// MARK: - App delegate & menu

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var viewer: ViewerController!
    private var openedAtLaunch = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.set(false, forKey: "NSFullScreenMenuItemEverywhere")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        viewer = ViewerController()
        NSApp.mainMenu = buildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !openedAtLaunch {
            // Support `SimpleView path/to/file` from a terminal.
            let paths = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
            if let path = paths.first {
                viewer.open(URL(fileURLWithPath: path).standardizedFileURL)
            }
        }
        viewer.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        #if SELFTEST
        viewer.runSelfTest()
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        openedAtLaunch = true
        viewer.open(url)
        viewer.window.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        viewer.shutdown()
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
        }

        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
            mi.keyEquivalentModifierMask = mods
            mi.target = target
            return mi
        }

        let left = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))

        submenu("SimpleView", [
            item("About SimpleView", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Hide SimpleView", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit SimpleView", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("File", [
            item("Open…", #selector(ViewerController.openDocument(_:)), "o", target: viewer),
            .separator(),
            item("Get Info", #selector(ViewerController.getInfo(_:)), "i", target: viewer),
            item("Show in Finder", #selector(ViewerController.showInFinder(_:)), "r", [.command, .shift], target: viewer),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            // Plain "copy:" through the responder chain, so ⌘C still copies selected text in the Info panel.
            item("Copy", #selector(ViewerController.copyFile(_:)), "c"),
            item("Copy Image", #selector(ViewerController.copyImage(_:)), "c", [.command, .shift], target: viewer),
            item("Copy Path", #selector(ViewerController.copyPath(_:)), "c", [.command, .option], target: viewer),
            .separator(),
            item("Move to Trash", #selector(ViewerController.moveToTrash(_:)), "\u{8}", target: viewer),
        ])
        let intervalMenu = NSMenuItem(title: "Slideshow Interval", action: nil, keyEquivalent: "")
        intervalMenu.submenu = NSMenu(title: "Slideshow Interval")
        for seconds in ViewerController.slideshowIntervals {
            let mi = item("\(seconds) Seconds", #selector(ViewerController.setSlideshowInterval(_:)), "", [], target: viewer)
            mi.tag = seconds
            intervalMenu.submenu?.addItem(mi)
        }
        // Bare-key shortcuts are handled by the key monitor; listing them here makes them discoverable.
        submenu("View", [
            item("Previous", #selector(ViewerController.showPrevious(_:)), left, [], target: viewer),
            item("Next", #selector(ViewerController.showNext(_:)), right, [], target: viewer),
            .separator(),
            item("Play / Pause", #selector(ViewerController.togglePlayback(_:)), " ", [], target: viewer),
            item("Rotate Clockwise", #selector(ViewerController.rotate(_:)), "r", [], target: viewer),
            .separator(),
            item("Zoom In", #selector(ViewerController.zoomIn(_:)), "=", target: viewer),
            item("Zoom Out", #selector(ViewerController.zoomOut(_:)), "-", target: viewer),
            item("Actual Size", #selector(ViewerController.zoomToActualSize(_:)), "0", target: viewer),
            item("Zoom to Fit", #selector(ViewerController.zoomToFit(_:)), "9", target: viewer),
            .separator(),
            item("Show Thumbnails", #selector(ViewerController.toggleThumbnails(_:)), "t", [], target: viewer),
            item("Toggle Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            .separator(),
            item("Start Slideshow", #selector(ViewerController.toggleSlideshow(_:)), "s", [], target: viewer),
            intervalMenu,
        ])
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        windowMenu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        let windowHolder = NSMenuItem()
        windowHolder.submenu = windowMenu
        main.addItem(windowHolder)
        NSApp.windowsMenu = windowMenu
        return main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }  // NSApplication.delegate is weak
}
