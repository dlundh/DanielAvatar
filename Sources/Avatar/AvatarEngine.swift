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

    enum Mode { case avatar, passthrough, work }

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
    /// Work view (a task's editor window or activity log), with the avatar as a small picture-in-picture.
    private var workFrame: CIImage?
    private var workCaption: CIImage?
    private let t0 = CACurrentMediaTime()
    private var hasPortrait = false
    private var initials = "D"
    private var placeholderBackground: CIImage?
    private var placeholderDisc: CIImage?
    private var level: CGFloat = 0
    private var live: LiveStream?
    /// While the realistic avatar starts up: a calm, softly blurred still (no fake blinking), then a crossfade
    /// into the live face the moment it's ready.
    private var waking = false
    private var wakingImage: CIImage?
    private var liveSince: CFTimeInterval = 0

    /// Display statistics since the last `takeStats()` (for the resources overlay and the performance governor).
    struct DisplayStats { var frames = 0; var renderMs = 0.0; var late = 0; var since = CACurrentMediaTime() }
    private var dstats = DisplayStats()
    private var lastFrameAt: CFTimeInterval = 0
    func takeStats() -> DisplayStats {
        lock.lock(); defer { lock.unlock() }
        let s = dstats
        dstats = DisplayStats()
        return s
    }
    var liveStream: LiveStream? { lock.lock(); defer { lock.unlock() }; return live }

    /// When set, frames come from the live neural talking-head stream.
    func setLive(_ stream: LiveStream?) {
        lock.lock()
        live?.stop()
        live = stream
        if stream != nil { liveSince = CACurrentMediaTime(); waking = false }
        lock.unlock()
    }

    func setWaking(_ on: Bool) {
        lock.lock()
        waking = on
        lock.unlock()
    }

    var isLive: Bool { lock.lock(); defer { lock.unlock() }; return live != nil }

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
        hasPortrait = image != nil
        wakingImage = nil
        guard let image else { return false }
        let still = CIImage(cgImage: image)
        wakingImage = still.clampedToExtent().applyingGaussianBlur(sigma: 5).cropped(to: still.extent)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.06, kCIInputSaturationKey: 0.85])
        return puppet.load(image)
    }

    /// Initials shown on the placeholder until a face is set up.
    func setInitials(from name: String) {
        let letters = name.split(separator: " ").prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
        lock.lock()
        initials = letters.isEmpty ? "?" : letters
        placeholderDisc = nil
        lock.unlock()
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
    func setWork(frame: CIImage?) { lock.lock(); workFrame = frame; lock.unlock() }
    func setWork(frame: CIImage?, caption: String?) {
        let cap = caption.flatMap { Self.badgeImage($0) }
        lock.lock(); workFrame = frame; workCaption = cap; lock.unlock()
    }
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
        defer {
            let ms = (CACurrentMediaTime() - now) * 1000
            lock.lock()
            dstats.frames += 1
            dstats.renderMs += ms
            if lastFrameAt > 0, now - lastFrameAt > 1.6 / Double(AvatarShared.frameRate) { dstats.late += 1 }
            lastFrameAt = now
            lock.unlock()
        }
        lock.lock()
        let seg = segment
        let idle = idleFrames, idleRate = idleFPS
        let currentMode = mode, pass = passthroughFrame
        let work = workFrame, workCap = workCaption
        let badgeImage = badge
        let portraitSet = hasPortrait
        let liveStream = live
        let isWaking = waking, wakeImage = wakingImage, sinceLive = now - liveSince
        lock.unlock()

        var subject: CIImage?
        if currentMode == .passthrough, let pass {
            subject = pass
        } else if let liveStream {
            // Realistic mode: show the stream; until frames arrive, show your still photo — never the
            // simple built-in jaw animation.
            if !liveStream.hasFrames, let wakeImage {
                // Connected, first frames still on their way: keep the waiting still.
                subject = wakeImage
                lock.lock(); liveSince = now; lock.unlock()
            } else {
                subject = liveStream.image(at: Date().timeIntervalSince1970)
            }
            // Fade in from the waiting still instead of cutting.
            if liveStream.hasFrames, sinceLive < 0.8, let wakeImage, let live = subject {
                let p = Float(max(0, min(1, sinceLive / 0.8)))
                subject = wakeImage.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: live, kCIInputTimeKey: p])
            }
        } else if isWaking, portraitSet, let wakeImage {
            subject = wakeImage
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
            if subject == nil, !portraitSet {
                renderCanvas(placeholderCanvas(t: t, mouth: mouth, speaking: speaking), badge: badgeImage)
                return
            }
            if subject == nil { subject = puppet.frame(at: t, mouth: mouth, speaking: speaking) }
        }
        guard let subject else { return }
        if currentMode == .work {
            renderCanvas(composeWork(work, caption: workCap, face: compose(subject, badge: nil, fill: false)), badge: badgeImage)
            return
        }
        renderCanvas(compose(subject, badge: nil, fill: currentMode == .passthrough), badge: badgeImage)
    }

    /// The shared work fills the frame; the avatar stays visible in the bottom-right corner.
    private func composeWork(_ work: CIImage?, caption: CIImage?, face: CIImage) -> CIImage {
        let W = CGFloat(AvatarShared.width), H = CGFloat(AvatarShared.height)
        let canvasRect = CGRect(x: 0, y: 0, width: W, height: H)
        var out = CIImage(color: CIColor(red: 0.07, green: 0.08, blue: 0.10)).cropped(to: canvasRect)
        if let work {
            let ext = work.extent
            let scale = min(W / ext.width, H / ext.height)
            let fitted = work.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            out = fitted.transformed(by: CGAffineTransform(translationX: (W - fitted.extent.width) / 2, y: (H - fitted.extent.height) / 2))
                .composited(over: out).cropped(to: canvasRect)
        }
        // Picture-in-picture: the centre square of the avatar frame.
        let side: CGFloat = 220, margin: CGFloat = 20
        let square = face.cropped(to: CGRect(x: (W - H) / 2, y: 0, width: H, height: H))
        let pip = square.transformed(by: CGAffineTransform(translationX: -(W - H) / 2, y: 0).concatenating(CGAffineTransform(scaleX: side / H, y: side / H)))
        let origin = CGPoint(x: W - side - margin, y: margin)
        let frame = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: 0.55)).cropped(to: CGRect(x: origin.x - 2, y: origin.y - 2, width: side + 4, height: side + 4))
        out = pip.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y)).composited(over: frame.composited(over: out))
        if let caption {
            out = caption.transformed(by: CGAffineTransform(translationX: 24, y: H - caption.extent.height - 20)).composited(over: out)
        }
        return out.cropped(to: canvasRect)
    }

    private func renderCanvas(_ image: CIImage, badge: CIImage?) {
        guard let pool else { return }
        var canvas = image
        if let badge { canvas = badge.transformed(by: CGAffineTransform(translationX: 24, y: 24)).composited(over: canvas) }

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

    // MARK: placeholder

    /// Full-frame placeholder: soft lit backdrop, gradient badge with initials, and a halo that breathes
    /// when idle and ripples with the voice when speaking.
    private func placeholderCanvas(t: Double, mouth: Float, speaking: Bool) -> CIImage {
        let W = CGFloat(AvatarShared.width), H = CGFloat(AvatarShared.height)
        let center = CGPoint(x: W / 2, y: H / 2)
        let radius: CGFloat = 150
        if placeholderBackground == nil { placeholderBackground = Self.placeholderBackdrop(size: CGSize(width: W, height: H), center: center) }
        lock.lock()
        if placeholderDisc == nil { placeholderDisc = Self.placeholderDisc(initials: initials, radius: radius) }
        let disc = placeholderDisc
        lock.unlock()

        // Smooth the voice level so the halo glides rather than flickers.
        let target = speaking ? CGFloat(mouth) : 0
        level += (target - level) * (target > level ? 0.45 : 0.15)
        let breathe = CGFloat(0.5 + 0.5 * sin(t * 1.25))

        var out = placeholderBackground!
        let halo = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: center.x, y: center.y),
            "inputRadius0": radius * 0.9,
            "inputRadius1": radius + 55 + 10 * breathe + 70 * level,
            "inputColor0": CIColor(red: 0.30, green: 0.85, blue: 0.82, alpha: 0.20 + 0.06 * breathe + 0.35 * level),
            "inputColor1": CIColor(red: 0.30, green: 0.85, blue: 0.82, alpha: 0),
        ])!.outputImage!
        out = halo.composited(over: out)

        if speaking || level > 0.02 {
            for k in 0..<3 {
                let phase = CGFloat((t * 0.7 + Double(k) / 3).truncatingRemainder(dividingBy: 1))
                let r = radius + 12 + phase * 190
                let a = (1 - phase) * (0.12 + 0.45 * min(1, level * 1.6))
                out = Self.ring(center: center, radius: r, width: 3 + 3 * (1 - phase), alpha: a).composited(over: out)
            }
        }
        if let disc {
            let scale = 1 + 0.012 * breathe + 0.05 * level
            let tf = CGAffineTransform(translationX: center.x, y: center.y).scaledBy(x: scale, y: scale)
                .translatedBy(x: -disc.extent.width / 2, y: -disc.extent.height / 2)
            out = disc.transformed(by: tf).composited(over: out)
        }
        return out.cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
    }

    private static func ring(center: CGPoint, radius: CGFloat, width: CGFloat, alpha: CGFloat) -> CIImage {
        let color = CIColor(red: 0.45, green: 0.92, blue: 0.88, alpha: alpha)
        let clear = CIColor(red: 0.45, green: 0.92, blue: 0.88, alpha: 0)
        let inner = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: center.x, y: center.y), "inputRadius0": radius - width, "inputRadius1": radius,
            "inputColor0": clear, "inputColor1": color,
        ])!.outputImage!
        let outerMask = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: center.x, y: center.y), "inputRadius0": radius, "inputRadius1": radius + width,
            "inputColor0": CIColor.white, "inputColor1": CIColor.black,
        ])!.outputImage!
        return inner.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.clear, kCIInputMaskImageKey: outerMask,
        ])
    }

    private static func placeholderBackdrop(size: CGSize, center: CGPoint) -> CIImage {
        let image = NSImage(size: size, flipped: false) { r in
            NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.17, alpha: 1),
                                NSColor(calibratedRed: 0.035, green: 0.045, blue: 0.07, alpha: 1)])!.draw(in: r, angle: -90)
            // Soft key light behind the badge.
            NSGradient(colors: [NSColor(calibratedRed: 0.16, green: 0.32, blue: 0.40, alpha: 0.55),
                                NSColor(calibratedRed: 0.16, green: 0.32, blue: 0.40, alpha: 0)])!
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: 470, options: [])
            // Floor line, like a desk edge, to ground the composition.
            NSGradient(colors: [NSColor(calibratedWhite: 1, alpha: 0), NSColor(calibratedWhite: 1, alpha: 0.05), NSColor(calibratedWhite: 1, alpha: 0)])!
                .draw(in: NSRect(x: 0, y: 118, width: r.width, height: 1.5), angle: 0)
            // Vignette.
            NSGradient(colors: [NSColor(calibratedWhite: 0, alpha: 0), NSColor(calibratedWhite: 0, alpha: 0.45)])!
                .draw(fromCenter: center, radius: 380, toCenter: center, radius: 820, options: [])
            return true
        }
        return CIImage(cgImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
    }

    private static func placeholderDisc(initials: String, radius: CGFloat) -> CIImage {
        let side = radius * 2
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            let circle = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
            NSGradient(colors: [NSColor(calibratedRed: 0.22, green: 0.70, blue: 0.72, alpha: 1),
                                NSColor(calibratedRed: 0.20, green: 0.30, blue: 0.62, alpha: 1)])!.draw(in: circle, angle: -50)
            // Glossy top highlight.
            NSGraphicsContext.current?.saveGraphicsState()
            circle.addClip()
            NSGradient(colors: [NSColor(calibratedWhite: 1, alpha: 0.22), NSColor(calibratedWhite: 1, alpha: 0)])!
                .draw(in: NSRect(x: 0, y: r.height * 0.45, width: r.width, height: r.height * 0.55), angle: -90)
            NSGraphicsContext.current?.restoreGraphicsState()
            NSColor(calibratedWhite: 1, alpha: 0.18).setStroke()
            circle.lineWidth = 2
            circle.stroke()

            let base = NSFont.systemFont(ofSize: initials.count > 1 ? 104 : 128, weight: .semibold)
            let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: base.pointSize) } ?? base
            let shadow = NSShadow()
            shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.25)
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            let text = NSAttributedString(string: initials, attributes: [.font: font, .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.96), .shadow: shadow])
            let ts = text.size()
            text.draw(at: NSPoint(x: (r.width - ts.width) / 2, y: (r.height - ts.height) / 2 + 2))
            return true
        }
        return CIImage(cgImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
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
