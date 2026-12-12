import CoreImage
import Vision

/// The built-in avatar: animates a single photo with no downloads at all.
/// It finds the face with Vision, then each frame drops the jaw in time with the voice,
/// opens the mouth, blinks now and then, and adds a gentle head sway and breathing motion.
final class PuppetRenderer {
    private(set) var portrait: CIImage?
    private var face = FaceGeometry.empty
    private var nextBlink: TimeInterval = 2
    private var blinkStart: TimeInterval = -10
    var hasFace: Bool { face.found }

    struct FaceGeometry {
        var found = false
        var faceRect = CGRect.zero
        var mouthCenter = CGPoint.zero
        var mouthWidth: CGFloat = 0
        var chinY: CGFloat = 0
        var eyes: [CGRect] = []
        static let empty = FaceGeometry()
    }

    /// Loads a portrait and locates the face. Returns false if no face was found (the photo still animates gently).
    @discardableResult
    func load(_ cgImage: CGImage) -> Bool {
        // Normalize to 720 px tall so the motion amounts below are in a known scale.
        let scale = 720 / CGFloat(cgImage.height)
        let image = CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        portrait = image
        face = .empty

        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])
        guard let obs = (request.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }),
              let lm = obs.landmarks else { return false }
        let size = CGSize(width: CGFloat(cgImage.width) * scale, height: CGFloat(cgImage.height) * scale)
        func pts(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint] { r?.pointsInImage(imageSize: size) ?? [] }

        var g = FaceGeometry()
        g.faceRect = VNImageRectForNormalizedRect(obs.boundingBox, Int(size.width), Int(size.height))
        let lips = pts(lm.outerLips)
        if !lips.isEmpty {
            let xs = lips.map(\.x), ys = lips.map(\.y)
            g.mouthCenter = CGPoint(x: (xs.min()! + xs.max()!) / 2, y: (ys.min()! + ys.max()!) / 2)
            g.mouthWidth = xs.max()! - xs.min()!
        } else {
            g.mouthCenter = CGPoint(x: g.faceRect.midX, y: g.faceRect.minY + g.faceRect.height * 0.25)
            g.mouthWidth = g.faceRect.width * 0.35
        }
        let contour = pts(lm.faceContour)
        g.chinY = contour.map(\.y).min() ?? (g.faceRect.minY)
        for eye in [lm.leftEye, lm.rightEye] {
            let p = pts(eye)
            guard let minX = p.map(\.x).min(), let maxX = p.map(\.x).max(), let minY = p.map(\.y).min(), let maxY = p.map(\.y).max() else { continue }
            let w = maxX - minX, h = max(maxY - minY, w * 0.35)
            g.eyes.append(CGRect(x: minX - w * 0.15, y: minY - h * 0.35, width: w * 1.3, height: h * 1.7))
        }
        g.found = true
        face = g
        return true
    }

    /// Renders the portrait at time `t` with mouth opening `mouth` (0…1).
    func frame(at t: TimeInterval, mouth: Float, speaking: Bool) -> CIImage? {
        guard let base = portrait else { return nil }
        var img = base
        if face.found {
            img = blink(on: img, base: base, t: t)
            if mouth > 0.02 { img = openMouth(on: img, base: base, amount: CGFloat(mouth)) }
        }
        return headMotion(img, t: t, mouth: CGFloat(mouth), speaking: speaking)
    }

    // MARK: effects

    private func openMouth(on img: CIImage, base: CIImage, amount: CGFloat) -> CIImage {
        let m = face.mouthCenter
        let drop = amount * face.mouthWidth * 0.26
        let faceW = face.faceRect.width
        // Region from the lip line down past the chin moves down like a jaw.
        let lower = CGRect(x: m.x - faceW * 0.42, y: face.chinY - face.faceRect.height * 0.12,
                           width: faceW * 0.84, height: m.y - face.chinY + face.faceRect.height * 0.12)
        let shifted = base.cropped(to: lower).transformed(by: CGAffineTransform(translationX: 0, y: -drop))
        let jawMask = ellipseMask(center: CGPoint(x: lower.midX, y: lower.midY - drop * 0.5),
                                  radii: CGSize(width: lower.width * 0.5, height: lower.height * 0.62), softness: 0.35)

        // Dark mouth interior that shows through the gap.
        let interiorColor = CIColor(red: 0.16, green: 0.05, blue: 0.06)
        let w = face.mouthWidth * 0.42, h = max(1, drop * 0.75 + face.mouthWidth * 0.04)
        let interior = ellipse(center: CGPoint(x: m.x, y: m.y - drop * 0.45), radii: CGSize(width: w, height: h),
                               color: interiorColor, softness: 0.3)

        let withInterior = interior.composited(over: img)
        return shifted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: withInterior, kCIInputMaskImageKey: jawMask,
        ]).cropped(to: img.extent)
    }

    private func blink(on img: CIImage, base: CIImage, t: TimeInterval) -> CIImage {
        if t > nextBlink {
            blinkStart = t
            nextBlink = t + Double.random(in: 2.5...6)
        }
        let p = (t - blinkStart) / 0.16
        guard p >= 0, p <= 1 else { return img }
        let closed = CGFloat(sin(p * .pi))
        var out = img
        for eye in face.eyes {
            // Borrow the skin just above the eye as the eyelid, slid down over the eye.
            let lift = eye.height * 1.05
            let lid = base.cropped(to: eye.offsetBy(dx: 0, dy: lift)).transformed(by: CGAffineTransform(translationX: 0, y: -lift))
            let mask = ellipseMask(center: CGPoint(x: eye.midX, y: eye.midY), radii: CGSize(width: eye.width * 0.5, height: eye.height * 0.5 * closed),
                                   softness: 0.45)
            out = lid.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask])
                .cropped(to: img.extent)
        }
        return out
    }

    private func headMotion(_ img: CIImage, t: TimeInterval, mouth: CGFloat, speaking: Bool) -> CIImage {
        let pivot = CGPoint(x: face.found ? face.faceRect.midX : img.extent.midX, y: face.found ? face.chinY : img.extent.minY + img.extent.height * 0.3)
        let sway = 0.010 * sin(t * 0.63) + (speaking ? 0.008 * sin(t * 2.1) : 0)
        let breathe = 1 + 0.004 * sin(t * 1.5)
        let nod = speaking ? mouth * 1.8 : 0
        let tf = CGAffineTransform(translationX: pivot.x, y: pivot.y)
            .rotated(by: sway)
            .scaledBy(x: breathe, y: breathe)
            .translatedBy(x: -pivot.x, y: -pivot.y - nod)
        return img.clampedToExtent().transformed(by: tf).cropped(to: img.extent)
    }

    // MARK: shape helpers

    private func ellipseMask(center: CGPoint, radii: CGSize, softness: CGFloat) -> CIImage {
        ellipse(center: center, radii: radii, color: .white, softness: softness, background: .black)
    }

    private func ellipse(center: CGPoint, radii: CGSize, color: CIColor, softness: CGFloat, background: CIColor? = nil) -> CIImage {
        let r = max(radii.width, 1)
        let clear = background ?? CIColor(red: color.red, green: color.green, blue: color.blue, alpha: 0)
        let gradient = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: 0, y: 0),
            "inputRadius0": r * (1 - softness),
            "inputRadius1": r,
            "inputColor0": color,
            "inputColor1": clear,
        ])!.outputImage!
        let squash = max(radii.height, 0.5) / r
        return gradient.transformed(by: CGAffineTransform(scaleX: 1, y: squash).concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
    }
}
