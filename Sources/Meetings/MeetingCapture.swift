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

    /// Two streams: the meeting app's sound (from the whole app, whichever window plays it) and a picture of
    /// its meeting window. Meeting apps often have several windows open (Chat, Calendar, the meeting itself), and the
    /// meeting window can appear after joining — so the picture is re-aimed at the best window every few seconds.
    func start(bundleIDs: [String], titleHint: String = "") async throws -> String {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        guard let app = content.applications.first(where: { bundleIDs.contains($0.bundleIdentifier) && running.contains($0.bundleIdentifier) })
            ?? content.applications.first(where: { bundleIDs.contains($0.bundleIdentifier) }),
            let display = content.displays.first else {
            throw NSError(domain: "DanielAvatar", code: 10, userInfo: [NSLocalizedDescriptionKey: "The meeting app isn't running yet."])
        }
        self.bundleIDs = bundleIDs
        self.titleHint = titleHint

        // Sound: the whole app.
        let audioConfig = SCStreamConfiguration()
        audioConfig.capturesAudio = true
        audioConfig.sampleRate = 48_000
        audioConfig.channelCount = 1
        audioConfig.excludesCurrentProcessAudio = true
        audioConfig.width = 2
        audioConfig.height = 2
        audioConfig.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let a = SCStream(filter: SCContentFilter(display: display, including: [app], exceptingWindows: []), configuration: audioConfig, delegate: self)
        try a.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await a.startCapture()
        stream = a

        // Picture: the meeting window.
        await aimVideo(content: content)
        watchTask?.cancel()
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { continue }
                await self.aimVideo(content: c)
            }
        }
        return app.applicationName
    }

    private var bundleIDs: [String] = []
    private var titleHint = ""
    private var videoStream: SCStream?
    private var videoWindowID: CGWindowID?
    private var watchTask: Task<Void, Never>?
    /// Title of the window being shown (for diagnostics).
    private(set) var videoWindowTitle = ""

    private static let notMeeting = ["chat", "calendar", "activity", "teams", "calls", "files", "apps", "onedrive", "copilot",
                                     "communities", "assignments", "help", "settings", "zoom workplace", "home"]

    /// Scores a window as "the meeting": titled like a meeting, not a Chat/Calendar view, on screen, big.
    private func score(_ w: SCWindow) -> Double {
        let title = (w.title ?? "").lowercased()
        let head = title.split(separator: "|").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? title
        var s = 0.0
        if Self.notMeeting.contains(head) { s -= 10 }
        if title.contains("meeting") || title.contains("call with") || title.hasPrefix("meet -") { s += 4 }
        if !titleHint.isEmpty, title.contains(titleHint.lowercased()) { s += 5 }
        if w.isOnScreen { s += 1 }
        s += Double(w.frame.width * w.frame.height) / 10_000_000
        return s
    }

    private func aimVideo(content: SCShareableContent) async {
        let windows = content.windows.filter { bundleIDs.contains($0.owningApplication?.bundleIdentifier ?? "") && $0.frame.width > 300 && $0.frame.height > 200 }
        guard let best = windows.max(by: { score($0) < score($1) }), best.windowID != videoWindowID else { return }
        // Don't switch away from the current window to an equally good one.
        if let cur = windows.first(where: { $0.windowID == videoWindowID }), score(cur) >= score(best) - 0.5 { return }
        try? await videoStream?.stopCapture()
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 6)
        config.width = 1280
        config.height = 800
        config.queueDepth = 4
        config.showsCursor = false
        let v = SCStream(filter: SCContentFilter(desktopIndependentWindow: best), configuration: config, delegate: self)
        do {
            try v.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try await v.startCapture()
            videoStream = v
            videoWindowID = best.windowID
            videoWindowTitle = best.title ?? ""
            Diagnostics.log("[meeting] Watching window “\(best.title ?? "untitled")”")
        } catch {
            Diagnostics.log("[meeting] Couldn't watch window “\(best.title ?? "")”: \(error.localizedDescription)")
        }
    }

    func stop() async {
        watchTask?.cancel()
        watchTask = nil
        try? await stream?.stopCapture()
        try? await videoStream?.stopCapture()
        stream = nil
        videoStream = nil
        videoWindowID = nil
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
        if stream === videoStream {
            // The meeting window closed or changed; the watcher picks another one.
            videoStream = nil
            videoWindowID = nil
            return
        }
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
