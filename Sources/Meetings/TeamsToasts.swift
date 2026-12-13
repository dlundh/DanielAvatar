import AppKit
import ScreenCaptureKit
import Vision

/// Reads Teams' own notifications (incoming calls, "meeting started") the way a person would: by looking at them.
/// New Teams draws them in a transparent window of its "Notification Center" helper whose contents aren't exposed to
/// Accessibility, so the window is captured (on its own, nothing else on screen) and its text recognised on-device.
enum TeamsToasts {
    struct Word { let text: String; let screenRect: CGRect }

    /// The text currently showing in Teams' notification layer, with each line's position on screen. Empty if nothing.
    static func read() async -> [Word] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: {
                  ($0.owningApplication?.bundleIdentifier ?? "").hasSuffix("teams2.notificationcenter") && $0.frame.width > 100
              }) else { return [] }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * 2)
        config.height = Int(window.frame.height * 2)
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                                      configuration: config) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let frame = window.frame   // screen points, top-left origin (same as CGEvent coordinates)
        return (request.results ?? []).compactMap { obs in
            guard let s = obs.topCandidates(1).first?.string, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let b = obs.boundingBox     // normalised, bottom-left origin
            let rect = CGRect(x: frame.minX + b.minX * frame.width, y: frame.minY + (1 - b.maxY) * frame.height,
                              width: b.width * frame.width, height: b.height * frame.height)
            return Word(text: s, screenRect: rect)
        }
    }

    /// Clicks at a point on screen (the centre of a recognised button label).
    static func click(_ rect: CGRect) {
        let p = CGPoint(x: rect.midX, y: rect.midY)
        let src = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
    }

    /// Teams' own shortcut to accept a video call (⌘⇧A), sent to Teams.
    static func acceptVideoCallShortcut() {
        guard let teams = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.microsoft.teams2" }) else { return }
        teams.activate()
        usleep(250_000)
        let src = CGEventSource(stateID: .hidSystemState)
        let a: CGKeyCode = 0x00   // "A"
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: a, keyDown: down)
            e?.flags = [.maskCommand, .maskShift]
            e?.postToPid(teams.processIdentifier)
        }
    }
}
