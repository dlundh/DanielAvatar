import AppKit
import ScreenCaptureKit
import Vision

/// Reads Teams' own notifications (incoming calls, "meeting started") the way a person would: by looking at them.
/// New Teams draws them in a transparent window of its "Notification Center" helper whose contents aren't exposed to
/// Accessibility, so the window is captured (on its own, nothing else on screen) and its text recognised on-device.
enum TeamsToasts {
    struct Word { let text: String; let screenRect: CGRect }

    /// The text currently showing in Teams' notification layer, with each line's position on screen. Empty if nothing.
    private static var reported = false
    private static var lastError = ""
    private static func report(_ s: String) { if !reported { reported = true; Diagnostics.log("[meeting] Teams notification layer: \(s)") } }

    static func read() async -> [Word] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            report("couldn't list windows"); return []
        }
        let candidates = content.windows.filter { ($0.owningApplication?.bundleIdentifier ?? "").hasSuffix("teams2.notificationcenter") }
        guard let window = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              window.frame.width > 100 else {
            report("not found (\(candidates.count) windows)"); return []
        }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * 2)
        config.height = Int(window.frame.height * 2)
        config.showsCursor = false
        var image: CGImage?
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        } catch { lastError = error.localizedDescription }
        if image == nil, let display = content.displays.first(where: { $0.frame.intersects(window.frame) }) {
            // Teams keeps that window out of window captures; read the same area of the screen instead
            // (only Teams' windows, and only for the text — nothing is kept).
            let apps = content.applications.filter { ($0.bundleIdentifier).hasPrefix("com.microsoft.teams2") }
            let area = CGRect(x: window.frame.minX - display.frame.minX, y: window.frame.minY - display.frame.minY,
                              width: window.frame.width, height: window.frame.height)
            config.sourceRect = area
            do {
                image = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(display: display, including: apps, exceptingWindows: []), configuration: config)
            } catch { lastError = error.localizedDescription }
            if image == nil {
                // Last resort: that area of the screen as you see it.
                do {
                    image = try await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
                } catch { lastError = error.localizedDescription }
            }
        }
        guard let image else {
            report("found \(window.frame) but capture failed: \(lastError)"); return []
        }
        report("found \(window.frame), on screen \(window.isOnScreen), capture ok")
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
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
