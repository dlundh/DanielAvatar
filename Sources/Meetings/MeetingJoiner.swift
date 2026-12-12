import AppKit
import ApplicationServices

/// Opens a meeting in its desktop app (or browser for Meet) and presses the "Join" button on the
/// pre-join screen using the Accessibility API, the same way a person would.
@MainActor
enum MeetingJoiner {
    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Opens the link; then for up to `timeout` seconds looks for a join button and presses it.
    @discardableResult
    static func join(_ link: MeetingLink, autoClick: Bool = true, timeout: TimeInterval = 90, log: @escaping (String) -> Void) async -> Bool {
        let opened = NSWorkspace.shared.open(link.launchURL)
        log(opened ? "Opened \(link.platform.label)." : "Couldn't open the meeting link.")
        guard opened, autoClick else { return opened }
        guard hasAccessibility else {
            log("Accessibility permission is off, so press Join yourself (or allow it in Setup).")
            return true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(1.5))
            for app in NSWorkspace.shared.runningApplications where link.platform.bundleIDs.contains(app.bundleIdentifier ?? "") {
                if let title = pressButton(in: app.processIdentifier, titles: link.platform.joinButtonTitles) {
                    log("Pressed “\(title)”.")
                    return true
                }
            }
        }
        log("Didn't find a Join button; the meeting window may need a click.")
        return true
    }

    /// Clicks a "Leave" / "Hang up" control if present.
    static func leave(_ platform: MeetingPlatform) {
        for app in NSWorkspace.shared.runningApplications where platform.bundleIDs.contains(app.bundleIdentifier ?? "") {
            _ = pressButton(in: app.processIdentifier, titles: ["Leave", "Leave meeting", "Hang up", "Leave call", "End"])
        }
    }

    private static func pressButton(in pid: pid_t, titles: [String]) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)   // exposes web content in Chromium
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement] else { return nil }
        let wanted = titles.map { $0.lowercased() }
        for window in list {
            if let (el, title) = findButton(window, wanted: wanted, depth: 0) {
                if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return title }
            }
        }
        return nil
    }

    private static func findButton(_ el: AXUIElement, wanted: [String], depth: Int) -> (AXUIElement, String)? {
        guard depth < 40 else { return nil }
        let role = attr(el, kAXRoleAttribute) ?? ""
        if role == kAXButtonRole as String || role == "AXLink" {
            for name in [attr(el, kAXTitleAttribute), attr(el, kAXDescriptionAttribute), attr(el, "AXValue")].compactMap({ $0 }) {
                let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
                if wanted.contains(lower) { return (el, name) }
            }
        }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement] else { return nil }
        for k in kids { if let hit = findButton(k, wanted: wanted, depth: depth + 1) { return hit } }
        return nil
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? String
    }
}
