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
    /// An incoming call in the meeting app: its Accept button (video preferred) and every text on that window
    /// (to see who's calling). Nil when nothing is ringing.
    struct IncomingCall { let accept: AXUIElement; let label: String; let texts: [String] }

    static func incomingCall(_ platform: MeetingPlatform) -> IncomingCall? {
        guard smallWindowShowing(platform) else { return nil }
        for running in NSWorkspace.shared.runningApplications where (running.bundleIdentifier ?? "").hasPrefix(platform.bundleIDs.first ?? "-") {
            let app = AXUIElementCreateApplication(running.processIdentifier)
            exposeWebContent(app)
            var windows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
                  let list = windows as? [AXUIElement] else { continue }
            for window in list {
                // A ringing call is a small notification window; skip the big main/meeting windows (cheap).
                var sizeRef: CFTypeRef?
                var size = CGSize.zero
                if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success, let v = sizeRef,
                   CFGetTypeID(v) == AXValueGetTypeID() { AXValueGetValue(v as! AXValue, .cgSize, &size) }
                guard size.width > 0, size.width < 800, size.height < 520 else { continue }
                var texts: [String] = []
                var accepts: [(AXUIElement, String)] = []
                func walk(_ el: AXUIElement, _ depth: Int) {
                    guard depth < 30, texts.count < 120 else { return }
                    let role = attr(el, kAXRoleAttribute) ?? ""
                    let label = [attr(el, kAXTitleAttribute), attr(el, kAXDescriptionAttribute), attr(el, kAXValueAttribute)]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                    if !label.isEmpty { texts.append(label) }
                    if role.contains("Button"), label.lowercased().hasPrefix("accept") || label.lowercased().contains("answer") {
                        accepts.append((el, label))
                    }
                    var children: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
                          let kids = children as? [AXUIElement] else { return }
                    for k in kids { walk(k, depth + 1) }
                }
                walk(window, 0)
                if let best = accepts.first(where: { $0.1.lowercased().contains("video") }) ?? accepts.first {
                    return IncomingCall(accept: best.0, label: best.1, texts: texts)
                }
            }
        }
        return nil
    }

    /// Is any small window of the app on screen (a notification / incoming-call toast)?
    private static func smallWindowShowing(_ platform: MeetingPlatform) -> Bool {
        let prefix = platform.bundleIDs.first ?? "-"
        let pids = Set(NSWorkspace.shared.runningApplications.filter { ($0.bundleIdentifier ?? "").hasPrefix(prefix) }.map(\.processIdentifier))
        guard !pids.isEmpty, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            let width = b["Width"] ?? 0, height = b["Height"] ?? 0
            return width > 200 && width < 800 && height > 60 && height < 520
        }
    }

    static func press(_ el: AXUIElement) -> Bool { AXUIElementPerformAction(el, kAXPressAction as CFString) == .success }

    static func leave(_ platform: MeetingPlatform) {
        for app in NSWorkspace.shared.runningApplications where platform.bundleIDs.contains(app.bundleIdentifier ?? "") {
            _ = pressButton(in: app.processIdentifier, titles: ["Leave", "Leave meeting", "Hang up", "Leave call", "End"])
        }
    }

    // MARK: microphone

    enum MicState { case muted, unmuted, unknown }

    /// Reads the meeting app's own mute button: it says "Unmute…" while muted and "Mute…" while live.
    static func micState(_ platform: MeetingPlatform) -> MicState {
        for app in NSWorkspace.shared.runningApplications where platform.bundleIDs.contains(app.bundleIdentifier ?? "") {
            if let (_, name) = findMicButton(app.processIdentifier) { return isUnmuteLabel(name) ? .muted : .unmuted }
        }
        return .unknown
    }

    /// Mutes or unmutes the avatar in the meeting app by pressing its mic button (only if it's in the other state).
    /// Returns false if the button couldn't be found.
    @discardableResult
    static func setMuted(_ muted: Bool, platform: MeetingPlatform) -> Bool {
        guard hasAccessibility else { return false }
        for app in NSWorkspace.shared.runningApplications where platform.bundleIDs.contains(app.bundleIdentifier ?? "") {
            guard let (el, name) = findMicButton(app.processIdentifier) else { continue }
            let currentlyMuted = isUnmuteLabel(name)
            if currentlyMuted == muted { return true }
            guard AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else {
                Diagnostics.log("[meeting] Mic button “\(name)” didn't respond to a press")
                return false
            }
            // Check it actually changed (the label flips between "Mute…" and "Unmute…").
            usleep(300_000)
            let after = findMicButton(app.processIdentifier)?.1 ?? ""
            let ok = isUnmuteLabel(after) == muted
            Diagnostics.log("[meeting] \(muted ? "Mute" : "Unmute"): pressed “\(name)”, now “\(after)”\(ok ? "" : " — didn't change")")
            return ok
        }
        return false
    }

    private static func isUnmuteLabel(_ name: String) -> Bool {
        let l = name.lowercased().trimmingCharacters(in: .whitespaces)
        // "Unmuted" is Teams' confirmation that the mic is ON — not an "Unmute" button.
        if l.hasPrefix("unmuted") { return false }
        return l.hasPrefix("unmute") || l.contains("turn on microphone")
            || l.hasSuffix(" off") || l.contains("is off") || l.hasSuffix(", muted") || l.hasSuffix(" muted") && !l.hasSuffix("unmuted")
    }

    private static func findMicButton(_ pid: pid_t) -> (AXUIElement, String)? {
        let app = AXUIElementCreateApplication(pid)
        exposeWebContent(app)
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement] else { return nil }
        // Teams: "Mute (⌘+Shift+M)" / "Unmute (⌘+Shift+M)"; Zoom: "Mute audio" / "Unmute audio";
        // Meet: "Turn off microphone (⌘ + d)" / "Turn on microphone (⌘ + d)".
        // New Teams labels it "Mic" with "Mute mic"/"Unmute mic" or "Microphone, on/off" in its description.
        let match: (String) -> Bool = { name in
            let l = name.lowercased().trimmingCharacters(in: .whitespaces)
            return l.hasPrefix("mute") || l.hasPrefix("unmute") || l.hasPrefix("turn off microphone") || l.hasPrefix("turn on microphone")
                || l.hasPrefix("mic") && (l.contains("mute") || l.contains(" on") || l.contains(" off") || l.contains("muted"))
        }
        for window in list { if let hit = findMatching(window, match: match, depth: 0) { return hit } }
        return nil
    }

    private static func findMatching(_ el: AXUIElement, match: (String) -> Bool, depth: Int) -> (AXUIElement, String)? {
        guard depth < 40 else { return nil }
        let role = attr(el, kAXRoleAttribute) ?? ""
        if role == kAXButtonRole as String || role == "AXToggleButton" || role == "AXCheckBox" {
            for name in [attr(el, kAXTitleAttribute), attr(el, kAXDescriptionAttribute), attr(el, kAXHelpAttribute)].compactMap({ $0 }) where match(name) {
                // Skip "Mute all" / "Mute participants" controls meant for organizers.
                if name.lowercased().contains("all") || name.lowercased().contains("participant") { continue }
                return (el, name)
            }
        }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement] else { return nil }
        for k in kids { if let hit = findMatching(k, match: match, depth: depth + 1) { return hit } }
        return nil
    }

    private static func pressButton(in pid: pid_t, titles: [String]) -> String? {
        let app = AXUIElementCreateApplication(pid)
        exposeWebContent(app)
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

    /// Web-based meeting apps (new Teams, Electron, Chromium) only build their accessibility tree when asked.
    private static func exposeWebContent(_ app: AXUIElement) {
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// Writes the meeting app's button labels to the diagnostics log, to fix the mic-button match when it fails.
    static func dumpButtons(_ platform: MeetingPlatform) {
        for running in NSWorkspace.shared.runningApplications where platform.bundleIDs.contains(running.bundleIdentifier ?? "") {
            let app = AXUIElementCreateApplication(running.processIdentifier)
            exposeWebContent(app)
            var windows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
                  let list = windows as? [AXUIElement] else {
                Diagnostics.log("[meeting] \(running.localizedName ?? "app"): no windows readable via Accessibility"); continue
            }
            var labels: [String] = []
            func walk(_ el: AXUIElement, _ depth: Int) {
                guard depth < 45, labels.count < 80 else { return }
                let role = attr(el, kAXRoleAttribute) ?? ""
                if role.contains("Button") || role == "AXCheckBox" {
                    let parts = [attr(el, kAXTitleAttribute), attr(el, kAXDescriptionAttribute), attr(el, kAXHelpAttribute)]
                        .compactMap { $0 }.filter { !$0.isEmpty }
                    if !parts.isEmpty { labels.append("\(role):" + parts.joined(separator: "|")) }
                }
                var children: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
                      let kids = children as? [AXUIElement] else { return }
                for k in kids { walk(k, depth + 1) }
            }
            for w in list { walk(w, 0) }
            Diagnostics.log("[meeting] \(running.localizedName ?? "app") buttons (\(list.count) windows): " + labels.joined(separator: " ; "))
        }
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? String
    }
}
