import AVFoundation
import AppKit
import CoreImage
import QuartzCore

/// Drives the avatar at 30 fps. Each frame it picks the right image (neural clip frame, or the
/// built-in puppet with a mouth opening from the voice envelope), composes it onto a 1280×720 canvas
/// with background and optional "AI stand-in" badge, and hands it to the on-screen preview and the virtual camera.
final class AvatarEngine: @unchecked Sendable {
    struct Segment {
        var start: CFTimeInterval
        var envelope: [Float]          // 30 fps mouth envelope
        var frames: [CIImage]?         // neural clip frames, if rendered
        var clipFPS: Double = 25
        var duration: TimeInterval { Double(envelope.count) / 30 }
    }

    enum Mode { case avatar, passthrough }

    let puppet = PuppetRenderer()
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let renderQueue = DispatchQueue(label: "com.dlundh.DanielAvatar.render", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private let lock = NSLock()

    private var segment: Segment?
    private var idleFrames: [CIImage]?
    private var idleFPS: Double = 25
    private var backgroundStyle = "blur"
    private var badge: CIImage?
    private var cachedBackground: CIImage?
    private var passthroughFrame: CIImage?
    private var mode: Mode = .avatar
    private let t0 = CACurrentMediaTime()

    /// Called on the render queue with each finished frame.
    var frameSinks: [(CVPixelBuffer) -> Void] = []
    private var previewLayers = NSHashTable<CALayer>.weakObjects()

    init() {
        let attrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: Int(AvatarShared.width),
            kCVPixelBufferHeightKey as String: Int(AvatarShared.height),
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
    }

    // MARK: configuration

    @discardableResult
    func setPortrait(_ image: CGImage?, background: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        backgroundStyle = background
        cachedBackground = nil
        idleFrames = nil
        guard let image else { puppet.load(Self.placeholderPortrait()); return false }
        return puppet.load(image)
    }

    func setIdleClip(_ frames: [CIImage]?, fps: Double) {
        lock.lock(); idleFrames = frames; idleFPS = fps; lock.unlock()
    }

    func setBadge(_ text: String?) {
        lock.lock(); defer { lock.unlock() }
        guard let text, !text.isEmpty else { badge = nil; return }
        badge = Self.badgeImage(text)
    }

    func setMode(_ m: Mode) { lock.lock(); mode = m; lock.unlock() }
    func pushPassthrough(_ image: CIImage) { lock.lock(); passthroughFrame = image; lock.unlock() }

    func attachPreview(_ layer: CALayer) { lock.lock(); previewLayers.add(layer); lock.unlock() }

    // MARK: speech segments

    /// Schedules a spoken segment to start `delay` seconds from now.
    func begin(envelope: [Float], frames: [CIImage]?, clipFPS: Double, delay: TimeInterval) {
        lock.lock()
        segment = Segment(start: CACurrentMediaTime() + delay, envelope: envelope, frames: frames, clipFPS: clipFPS)
        lock.unlock()
    }

    func stopSpeaking() { lock.lock(); segment = nil; lock.unlock() }

    // MARK: clock

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(AvatarShared.frameRate), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.renderFrame() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil }

    private func renderFrame() {
        let now = CACurrentMediaTime()
        lock.lock()
        let seg = segment
        let idle = idleFrames, idleRate = idleFPS
        let currentMode = mode, pass = passthroughFrame
        let badgeImage = badge
        lock.unlock()

        var subject: CIImage?
        if currentMode == .passthrough, let pass {
            subject = pass
        } else {
            let t = now - t0
            var mouth: Float = 0
            var speaking = false
            if let seg, now >= seg.start {
                let elapsed = now - seg.start
                if elapsed < seg.duration {
                    speaking = true
                    mouth = seg.envelope[min(seg.envelope.count - 1, Int(elapsed * 30))]
                    if let frames = seg.frames, !frames.isEmpty {
                        subject = frames[min(frames.count - 1, Int(elapsed * seg.clipFPS))]
                    }
                } else {
                    lock.lock(); if segment?.start == seg.start { segment = nil }; lock.unlock()
                }
            }
            if subject == nil, !speaking, let idle, !idle.isEmpty {
                subject = idle[Int(t * idleRate) % idle.count]
            }
            if subject == nil { subject = puppet.frame(at: t, mouth: mouth, speaking: speaking) }
        }
        guard let subject, let pool else { return }
        let canvas = compose(subject, badge: badgeImage, fill: currentMode == .passthrough)

        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard let pb else { return }
        ciContext.render(canvas, to: pb, bounds: CGRect(x: 0, y: 0, width: Int(AvatarShared.width), height: Int(AvatarShared.height)),
                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        for sink in frameSinks { sink(pb) }

        lock.lock()
        let layers = previewLayers.allObjects
        lock.unlock()
        if !layers.isEmpty, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for l in layers { l.contents = surface }
                CATransaction.commit()
            }
        }
    }

    private func compose(_ subject: CIImage, badge: CIImage?, fill: Bool) -> CIImage {
        let W = CGFloat(AvatarShared.width), H = CGFloat(AvatarShared.height)
        let canvasRect = CGRect(x: 0, y: 0, width: W, height: H)
        let ext = subject.extent
        let fitScale = fill ? max(W / ext.width, H / ext.height) : min(W / ext.width, H / ext.height)
        let fitted = subject.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY)
            .concatenating(CGAffineTransform(scaleX: fitScale, y: fitScale)))
        let placed = fitted.transformed(by: CGAffineTransform(translationX: (W - fitted.extent.width) / 2, y: (H - fitted.extent.height) / 2))

        var background: CIImage
        if fill || backgroundStyle == "none" {
            background = CIImage(color: .black).cropped(to: canvasRect)
        } else if let cachedBackground {
            background = cachedBackground
        } else {
            if backgroundStyle == "studio" {
                background = CIFilter(name: "CILinearGradient", parameters: [
                    "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0, y: H),
                    "inputColor0": CIColor(red: 0.10, green: 0.12, blue: 0.16), "inputColor1": CIColor(red: 0.22, green: 0.25, blue: 0.31),
                ])!.outputImage!.cropped(to: canvasRect)
            } else {
                let coverScale = max(W / ext.width, H / ext.height) * 1.1
                let cover = subject.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY)
                    .concatenating(CGAffineTransform(scaleX: coverScale, y: coverScale)))
                let centered = cover.transformed(by: CGAffineTransform(translationX: (W - cover.extent.width) / 2, y: (H - cover.extent.height) / 2))
                background = centered.clampedToExtent()
                    .applyingGaussianBlur(sigma: 28)
                    .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.12, kCIInputSaturationKey: 0.8])
                    .cropped(to: canvasRect)
            }
            cachedBackground = background
        }
        var out = placed.composited(over: background).cropped(to: canvasRect)
        if let badge {
            out = badge.transformed(by: CGAffineTransform(translationX: 24, y: 24)).composited(over: out)
        }
        return out
    }

    // MARK: images

    static func badgeImage(_ text: String) -> CIImage? {
        let attr = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let size = attr.size()
        let pad = CGSize(width: 18, height: 10)
        let rect = CGRect(x: 0, y: 0, width: ceil(size.width + pad.width * 2), height: ceil(size.height + pad.height * 2))
        let image = NSImage(size: rect.size, flipped: false) { r in
            NSColor(calibratedRed: 0.05, green: 0.08, blue: 0.12, alpha: 0.72).setFill()
            NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
            let dot = NSRect(x: pad.width - 4, y: r.midY - 5, width: 10, height: 10)
            NSColor.systemTeal.setFill()
            NSBezierPath(ovalIn: dot).fill()
            attr.draw(at: CGPoint(x: pad.width + 12, y: pad.height))
            return true
        }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return CIImage(cgImage: cg)
    }

    /// Shown until the user picks a photo.
    static func placeholderPortrait() -> CGImage {
        let size = NSSize(width: 720, height: 720)
        let image = NSImage(size: size, flipped: false) { r in
            NSColor(calibratedRed: 0.14, green: 0.17, blue: 0.22, alpha: 1).setFill()
            r.fill()
            NSColor(calibratedWhite: 0.75, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 260, y: 330, width: 200, height: 240)).fill()
            NSBezierPath(roundedRect: NSRect(x: 170, y: 40, width: 380, height: 260), xRadius: 140, yRadius: 140).fill()
            return true
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }
}

/// Reads all frames of a rendered talking-head clip.
enum ClipDecoder {
    static func frames(of url: URL) async -> (frames: [CIImage], fps: Double)? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let fps = Double((try? await track.load(.nominalFrameRate)) ?? 25)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        guard reader.startReading() else { return nil }
        var frames: [CIImage] = []
        while let sb = output.copyNextSampleBuffer() {
            if let pb = CMSampleBufferGetImageBuffer(sb) { frames.append(CIImage(cvPixelBuffer: pb)) }
        }
        return frames.isEmpty ? nil : (frames, fps > 0 ? fps : 25)
    }
}
