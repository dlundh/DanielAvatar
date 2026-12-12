import AVFoundation
import AppKit
import SwiftUI
import CoreImage
import Vision

/// Records a short guided webcam session and analyzes every frame to build the best avatar source:
/// the best still (for the built-in avatar) and the best few seconds of natural, front-facing video
/// (for the neural talking head, which animates from video for more lifelike motion).
@MainActor
final class FaceLab: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    @Published private(set) var isRecording = false
    /// The camera is running and the preview is showing (before and during recording).
    @Published private(set) var cameraLive = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var prompt = ""
    @Published private(set) var status = ""
    @Published private(set) var analyzing = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var report: FaceReport?

    let session = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var timer: Timer?
    private var startedAt = Date()
    private var finished: ((URL?) -> Void)?
    static let duration: TimeInterval = 22

    /// What the person is asked to do, second by second.
    static let script: [(at: TimeInterval, text: String)] = [
        (0, "Look straight at the camera and relax your face. Mouth closed."),
        (5, "Keep looking at the camera. Blink naturally."),
        (9, "Slowly turn your head a little left… then a little right."),
        (13, "Back to center. Give a small, natural smile."),
        (17, "Relax again, mouth closed, as if you're listening in a meeting."),
    ]

    /// How far the owner naturally turned, tilted and nodded during the session (degrees from their resting pose).
    struct PoseRange: Codable, Equatable {
        var yaw: Double
        var yawLeft: Double? = nil
        var yawRight: Double? = nil
        var pitchUp: Double
        var pitchDown: Double
        var roll: Double
        var frames: Int
        static var file: URL { Paths.avatar.appendingPathComponent("pose-range.json") }
        static func load() -> PoseRange? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(PoseRange.self, from: $0) } }
        func save() { if let d = try? JSONEncoder().encode(self) { try? d.write(to: Self.file) } }
        var description: String {
            String(format: "turns %.0f° left / %.0f° right, looks up %.0f° / down %.0f°, tilts ±%.0f°",
                   yawLeft ?? yaw, yawRight ?? yaw, pitchUp, pitchDown, roll)
        }
    }

    struct FaceReport: Equatable {
        var framesAnalyzed: Int
        var faceFound: Double            // share of frames with a face
        var bestStill: String
        var bestStillScore: Double
        var clip: String?
        var clipSeconds: Double
        var lighting: String
        var sharpness: String
        var tips: [String]
        var pose: PoseRange?
    }

    func prepareCamera() -> Bool {
        if !session.inputs.isEmpty {
            let s = session
            if !s.isRunning { CameraControl.start(s) }
            return true
        }
        guard let cam = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
            .devices.first(where: { $0.localizedName != AvatarShared.cameraName && !$0.localizedName.localizedCaseInsensitiveContains("virtual") }),
              let input = try? AVCaptureDeviceInput(device: cam) else {
            status = "No camera found."
            return false
        }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        session.commitConfiguration()
        let s = session
        CameraControl.start(s)
        return true
    }

    func stopCamera() {
        cameraLive = false
        let s = session
        CameraControl.stop(s)
    }

    func record(completion: @escaping (URL?) -> Void) async {
        report = nil
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            fail("Camera access is off. Allow DanielAvatar in System Settings › Privacy & Security › Camera.")
            return
        }
        guard prepareCamera() else { return }
        status = "Starting the camera…"
        // Recording only works once the capture session is actually running.
        for _ in 0..<60 where !session.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        guard session.isRunning, movieOutput.connection(with: .video)?.isActive == true else {
            fail("The camera didn't start. Close other apps using it (Teams, Zoom, FaceTime) and try again.")
            stopCamera()
            return
        }
        // Show the live preview first: attaching it reconfigures the camera, which would end a recording
        // already in progress. Then give exposure and focus a moment to settle.
        cameraLive = true
        status = "Get comfortable. Recording starts in a moment…"
        try? await Task.sleep(for: .milliseconds(1800))
        guard session.isRunning else {
            fail("The camera stopped before recording could start. Try again.")
            stopCamera()
            return
        }
        let url = Paths.avatar.appendingPathComponent("face-session-\(Int(Date().timeIntervalSince1970)).mov")
        finished = completion
        log("Recording to \(url.path)")
        movieOutput.startRecording(to: url, recordingDelegate: self)
        isRecording = true
        startedAt = Date()
        status = ""
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(self.startedAt)
                self.prompt = Self.script.last(where: { $0.at <= self.elapsed })?.text ?? ""
                if self.elapsed >= Self.duration { self.stopRecording() }
            }
        }
    }

    func stopRecording() {
        timer?.invalidate()
        timer = nil
        if movieOutput.isRecording { movieOutput.stopRecording() }
        isRecording = false
        prompt = ""
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        Task { @MainActor in self.log("Recording started") }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        Task { @MainActor in
            self.stopCamera()
            self.timer?.invalidate()
            self.isRecording = false
            let ok = error == nil || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
            let exists = FileManager.default.fileExists(atPath: url.path)
            self.log("Finished: ok=\(ok) exists=\(exists) error=\(error.map { String(describing: $0) } ?? "none")")
            if ok && exists {
                self.status = "Recorded. Analyzing…"
                self.finished?(url)
            } else {
                self.fail("Recording failed: \(error?.localizedDescription ?? "no video was saved").")
                self.finished?(nil)
            }
            self.finished = nil
        }
    }

    private func fail(_ message: String) {
        status = message
        log("ERROR: \(message)")
    }

    private func log(_ message: String) {
        let line = "\(Date()) \(message)\n"
        let url = Paths.support.appendingPathComponent("facelab.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    // MARK: analysis

    private struct FrameScore {
        var time: Double
        var face = false
        var quality: Double = 0      // Vision's face capture quality
        var frontal: Double = 0      // 1 = facing the camera
        var eyesOpen = false
        var mouthClosed = false
        var brightness: Double = 0
        var sharpness: Double = 0
        var centered: Double = 0
        var faceRect = CGRect.zero
        var yawDeg: Double = 0, pitchDeg: Double = 0, rollDeg: Double = 0
        var total: Double {
            guard face else { return 0 }
            let light = 1 - min(1, abs(brightness - 0.5) * 2.2)
            return quality * 0.35 + frontal * 0.25 + (eyesOpen ? 0.12 : 0) + (mouthClosed ? 0.1 : 0) + light * 0.08 + min(1, sharpness) * 0.06 + centered * 0.04
        }
    }

    func analyze(_ url: URL) async -> FaceReport? {
        analyzing = true
        progress = 0
        status = "Analyzing your face session…"
        defer { analyzing = false }

        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { fail("Couldn't read the recording."); return nil }
        let total = (try? await asset.load(.duration).seconds) ?? Self.duration
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()

        let ci = CIContext()
        var scores: [FrameScore] = []
        var bestImage: CGImage?
        var bestScore = -1.0
        var n = 0
        while let sb = output.copyNextSampleBuffer() {
            n += 1
            guard n % 3 == 0, let pb = sb.imageBuffer else { continue }    // ~10 analyzed frames per second
            let t = sb.presentationTimeStamp.seconds
            let s = Self.score(pb, time: t, context: ci)
            scores.append(s)
            if s.total > bestScore, let cg = ci.createCGImage(CIImage(cvPixelBuffer: pb), from: CIImage(cvPixelBuffer: pb).extent) {
                bestScore = s.total
                bestImage = cg
            }
            progress = min(1, t / max(total, 1))
        }
        log("Analyzed \(scores.count) frames, faces in \(scores.filter(\.face).count), best score \(bestScore)")
        guard let bestImage, !scores.isEmpty, bestScore > 0 else { fail("No face found. Try better light and sit facing the camera."); return nil }

        // Best still → portrait.
        let stillURL = Paths.avatar.appendingPathComponent("portrait-best.jpg")
        let rep = NSBitmapImageRep(cgImage: bestImage)
        try? rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92])?.write(to: stillURL)

        // Best 4–6 s window of calm, front-facing frames → video source for the neural avatar.
        let fps = 10.0
        var best: (start: Double, end: Double, score: Double)?
        for windowSeconds in [6.0, 5.0, 4.0] {
            let w = Int(windowSeconds * fps)
            guard scores.count >= w else { continue }
            for i in 0...(scores.count - w) {
                let slice = scores[i..<(i + w)]
                guard slice.allSatisfy({ $0.face && $0.frontal > 0.6 }) else { continue }
                let closed = Double(slice.filter(\.mouthClosed).count) / Double(w)
                guard closed > 0.8 else { continue }
                let avg = slice.map(\.total).reduce(0, +) / Double(w)
                if best == nil || avg > best!.score { best = (slice.first!.time, slice.last!.time, avg) }
            }
            if best != nil { break }
        }
        var clipPath: String?
        if let best {
            status = "Cutting the best \(Int(best.end - best.start)) seconds…"
            let faces = scores.filter { $0.time >= best.start && $0.time <= best.end && $0.face }.map(\.faceRect)
            clipPath = await Self.exportClip(asset: asset, track: track, start: best.start, end: best.end, faces: faces)
        }

        let faceShare = Double(scores.filter(\.face).count) / Double(scores.count)
        let bright = scores.filter(\.face).map(\.brightness).reduce(0, +) / Double(max(1, scores.filter(\.face).count))
        let sharp = scores.filter(\.face).map(\.sharpness).reduce(0, +) / Double(max(1, scores.filter(\.face).count))
        var tips: [String] = []
        if bright < 0.32 { tips.append("Your face is underexposed. Face a window or a lamp.") }
        if bright > 0.72 { tips.append("Your face is overexposed. Soften the light or move back a little.") }
        if sharp < 0.35 { tips.append("The image is soft. Clean the lens or add light so the camera can use a faster shutter.") }
        if clipPath == nil { tips.append("No calm, front-facing stretch of 4+ seconds was found; the neural avatar will use the best still instead.") }
        if faceShare < 0.8 { tips.append("Your face left the frame at times. Sit centered, about an arm's length away.") }

        let r = FaceReport(framesAnalyzed: scores.count, faceFound: faceShare, bestStill: stillURL.path, bestStillScore: bestScore,
                           clip: clipPath, clipSeconds: best.map { $0.end - $0.start } ?? 0,
                           lighting: bright < 0.32 ? "dim" : bright > 0.72 ? "bright" : "good",
                           sharpness: sharp < 0.35 ? "soft" : sharp < 0.6 ? "fair" : "sharp", tips: tips, pose: nil)
        report = r
        log("Best still \(stillURL.path), clip \(clipPath ?? "none")")
        status = "Done. Your avatar now uses this session."
        return r
    }

    /// Measures how far the owner naturally turns, nods and tilts in a session video, using the avatar model's
    /// own pose estimator (exact degrees, same units the avatar moves in).
    func measurePose(_ url: URL, engine: LocalEngine) async -> PoseRange? {
        guard let r = try? await engine.measurePose(video: url) else { log("Pose measurement failed"); return nil }
        let pose = PoseRange(yaw: r["yaw"] ?? 0, yawLeft: r["yaw_left"], yawRight: r["yaw_right"],
                             pitchUp: r["pitch_up"] ?? 0, pitchDown: r["pitch_down"] ?? 0, roll: r["roll"] ?? 0,
                             frames: Int(r["frames"] ?? 0))
        pose.save()
        log("Pose range (from \(url.lastPathComponent)): \(pose.description)")
        report?.pose = pose
        return pose
    }

    private nonisolated static func score(_ pb: CVPixelBuffer, time: Double, context: CIContext) -> FrameScore {
        var s = FrameScore(time: time)
        let landmarks = VNDetectFaceLandmarksRequest()
        let quality = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
        try? handler.perform([landmarks, quality])
        guard let face = landmarks.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return s }
        s.face = true
        s.faceRect = face.boundingBox
        s.quality = Double(quality.results?.first?.faceCaptureQuality ?? 0.5)
        s.yawDeg = (face.yaw?.doubleValue ?? 0) * 180 / .pi
        s.pitchDeg = (face.pitch?.doubleValue ?? 0) * 180 / .pi
        s.rollDeg = (face.roll?.doubleValue ?? 0) * 180 / .pi
        let yaw = abs(face.yaw?.doubleValue ?? 0), pitch = abs(face.pitch?.doubleValue ?? 0), roll = abs(face.roll?.doubleValue ?? 0)
        s.frontal = max(0, 1 - (yaw / 0.5 + pitch / 0.5 + roll / 0.6) / 1.5)
        s.centered = max(0, 1 - abs(face.boundingBox.midX - 0.5) * 3)
        if let lm = face.landmarks {
            func openness(_ r: VNFaceLandmarkRegion2D?) -> Double {
                guard let p = r?.normalizedPoints, !p.isEmpty else { return 0 }
                let w = (p.map(\.x).max()! - p.map(\.x).min()!), h = (p.map(\.y).max()! - p.map(\.y).min()!)
                return w > 0 ? Double(h / w) : 0
            }
            s.eyesOpen = openness(lm.leftEye) > 0.18 && openness(lm.rightEye) > 0.18
            if let inner = lm.innerLips?.normalizedPoints, let outer = lm.outerLips?.normalizedPoints, !inner.isEmpty, !outer.isEmpty {
                let gap = inner.map(\.y).max()! - inner.map(\.y).min()!
                let mouthW = outer.map(\.x).max()! - outer.map(\.x).min()!
                s.mouthClosed = mouthW > 0 && gap / mouthW < 0.12
            }
        }
        // Brightness and sharpness of the face area.
        let img = CIImage(cvPixelBuffer: pb)
        let rect = VNImageRectForNormalizedRect(face.boundingBox, Int(img.extent.width), Int(img.extent.height)).intersection(img.extent)
        if !rect.isEmpty {
            var px = [UInt8](repeating: 0, count: 4)
            let avg = img.cropped(to: rect).applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
            context.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            s.brightness = (0.299 * Double(px[0]) + 0.587 * Double(px[1]) + 0.114 * Double(px[2])) / 255
            let edges = img.cropped(to: rect).applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 4.0])
                .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
            context.render(edges, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            s.sharpness = Double(max(px[0], px[1], px[2])) / 60
        }
        return s
    }

    /// Exports the chosen stretch, cropped to a square around the face at 25 fps (what the talking-head model expects).
    private static func exportClip(asset: AVURLAsset, track: AVAssetTrack, start: Double, end: Double, faces: [CGRect]) async -> String? {
        guard let size = try? await track.load(.naturalSize), !faces.isEmpty else { return nil }
        let union = faces.reduce(faces[0]) { $0.union($1) }
        let side = min(size.height, max(union.width * size.width, union.height * size.height) * 2.2)
        let cx = union.midX * size.width, cy = (1 - union.midY) * size.height
        let x = min(max(0, cx - side / 2), size.width - side), y = min(max(0, cy - side * 0.45), size.height - side)

        let comp = AVMutableVideoComposition()
        comp.renderSize = CGSize(width: 720, height: 720)
        comp.frameDuration = CMTime(value: 1, timescale: 25)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try! await asset.load(.duration))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let scale = 720 / side
        layer.setTransform(CGAffineTransform(translationX: -x, y: -y).concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        instruction.layerInstructions = [layer]
        comp.instructions = [instruction]

        let out = Paths.avatar.appendingPathComponent("portrait-video.mp4")
        try? FileManager.default.removeItem(at: out)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else { return nil }
        export.videoComposition = comp
        export.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
        do {
            try await export.export(to: out, as: .mp4)
            return out.path
        } catch {
            return nil
        }
    }
}

/// Live camera preview for the Face Lab and Training.
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    @MainActor static var onScreen = 0

    func makeNSView(context: Context) -> NSView {
        Self.onScreen += 1
        let v = NSView()
        v.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.cornerRadius = 12
        layer.masksToBounds = true
        v.layer = layer
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView.layer as? AVCaptureVideoPreviewLayer)?.session = nil
        onScreen = max(0, onScreen - 1)
    }
}

/// Starts and stops capture sessions safely.
///
/// Stopping a session while its preview layer is being torn down on the main thread deadlocks AVFoundation:
/// the movie output waits for the main thread, which waits for the session. So the preview is always removed
/// first, and the session is stopped on its own queue only once no preview is on screen.
enum CameraControl {
    static let queue = DispatchQueue(label: "DanielAvatar.camera")

    static func start(_ session: AVCaptureSession) {
        queue.async { if !session.isRunning { session.startRunning() } }
    }

    @MainActor static func stop(_ session: AVCaptureSession) {
        Task { @MainActor in
            for _ in 0..<40 where CameraPreview.onScreen > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(150))
            queue.async { if session.isRunning { session.stopRunning() } }
        }
    }
}
