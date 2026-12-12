import AppKit
import AVFoundation
import ScreenCaptureKit

/// Captures the meeting app's audio (what other participants say) and a low-frame-rate view of its
/// window for the monitor console, using ScreenCaptureKit. No loopback driver is needed for listening.
final class MeetingCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let audioQueue = DispatchQueue(label: "com.dlundh.DanielAvatar.capture.audio")
    private let videoQueue = DispatchQueue(label: "com.dlundh.DanielAvatar.capture.video")
    var onAudio: ((AVAudioPCMBuffer) -> Void)?
    var onFrame: ((CGImage) -> Void)?
    var onError: ((String) -> Void)?
    private let ciContext = CIContext()
    private var lastFrame = Date.distantPast

    /// Last result of a real capture test (the quick preflight check can be stale on recent macOS).
    nonisolated(unsafe) static var verified: Bool?
    static func hasPermission() -> Bool { verified ?? CGPreflightScreenCaptureAccess() }

    /// Checks permission for real by asking ScreenCaptureKit for shareable content.
    @discardableResult
    static func verifyPermission() async -> Bool {
        let preflight = CGPreflightScreenCaptureAccess()
        var ok = false
        var detail = ""
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            ok = !content.displays.isEmpty
            detail = "displays=\(content.displays.count) windows=\(content.windows.count)"
        } catch {
            detail = "error: \(error.localizedDescription)"
        }
        verified = ok
        Diagnostics.log("Screen recording check: preflight=\(preflight) screenCaptureKit=\(ok) \(detail)")
        return ok
    }
    static func requestPermission() { CGRequestScreenCaptureAccess() }

    func start(bundleIDs: [String]) async throws -> String {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        guard let app = content.applications.first(where: { bundleIDs.contains($0.bundleIdentifier) && running.contains($0.bundleIdentifier) })
            ?? content.applications.first(where: { bundleIDs.contains($0.bundleIdentifier) }),
            let display = content.displays.first else {
            throw NSError(domain: "DanielAvatar", code: 10, userInfo: [NSLocalizedDescriptionKey: "The meeting app isn't running yet."])
        }
        // Prefer the app's biggest window for the monitor view; audio comes from the whole app either way.
        let windows = content.windows.filter { $0.owningApplication?.bundleIdentifier == app.bundleIdentifier && $0.frame.width > 300 }
        let filter: SCContentFilter
        if let main = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            filter = SCContentFilter(desktopIndependentWindow: main)
        } else {
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        }
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        config.excludesCurrentProcessAudio = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: 6)
        config.width = 1280
        config.height = 800
        config.queueDepth = 4
        config.showsCursor = false

        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await s.startCapture()
        stream = s
        return app.applicationName
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio:
            if let pcm = PCM.from(sampleBuffer: sampleBuffer) { onAudio?(pcm) }
        case .screen:
            guard Date().timeIntervalSince(lastFrame) > 0.15, let pb = sampleBuffer.imageBuffer else { return }
            lastFrame = Date()
            let ci = CIImage(cvPixelBuffer: pb)
            if let cg = ciContext.createCGImage(ci, from: ci.extent) { onFrame?(cg) }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error.localizedDescription)
    }
}

enum Diagnostics {
    static func log(_ message: String) {
        let line = "\(Date()) \(message)\n"
        let url = Paths.support.appendingPathComponent("diagnostics.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}

/// Timestamps for one conversational turn, written to diagnostics.log ("[turn] +1.23s what").
enum TurnClock {
    nonisolated(unsafe) static var start = Date()
    static func begin(_ what: String) { start = Date(); Diagnostics.log("[turn] +0.00s \(what)") }
    static func mark(_ what: String) { Diagnostics.log(String(format: "[turn] +%.2fs ", Date().timeIntervalSince(start)) + what) }
}
