import AppKit
import CoreImage
import ScreenCaptureKit
import UserNotifications

/// Shows one task's work in the avatar's camera feed — and nothing else.
///
/// Code work appears in a dedicated VS Code window: its own profile (no extensions, none of your open files),
/// a single tab, only that task's repository, files read-only. That one window is captured on its own with
/// ScreenCaptureKit, so other apps, windows, tabs, notifications and the desktop can never appear.
/// When the task isn't in a file (running tests, reading tickets), the view shows the task's own activity log.
@MainActor
final class WorkShare: ObservableObject {
    @Published private(set) var taskID: UUID?
    @Published private(set) var taskTitle = ""
    @Published private(set) var showing = ""          // "Sources/Foo.swift" or "Activity log"
    weak var avatar: AvatarEngine?
    weak var tasks: WorkTasks?
    var ownerFirstName = "Daniel"

    static let marker = "DanielAvatar work view"
    private var capture: WindowCapture?
    private var cardTimer: Timer?
    private var openedRoot: String?
    private var openedFile: String?
    private var editorReady = false

    var isSharing: Bool { taskID != nil }

    // MARK: start / follow / stop

    func start(_ item: WorkTasks.Item, approvedBy approver: String) async {
        stop()
        taskID = item.id
        taskTitle = item.title
        avatar?.setWork(frame: nil, caption: "Sharing: \(item.title) · \(approver)")
        avatar?.setMode(.work)
        Diagnostics.log("[share] Started sharing “\(item.title)” (\(approver))")
        if let file = item.currentFile, Self.codeCLI != nil {
            await showFile(item, file: file, line: item.currentLine)
        } else {
            showCard()
        }
    }

    /// The task moved to another file: bring it up in the shared editor.
    func follow(_ item: WorkTasks.Item) {
        guard item.id == taskID, let file = item.currentFile, Self.codeCLI != nil else { return }
        Task { await showFile(item, file: file, line: item.currentLine) }
    }

    func stop() {
        guard taskID != nil else { return }
        Diagnostics.log("[share] Stopped sharing “\(taskTitle)”")
        taskID = nil
        showing = ""
        cardTimer?.invalidate(); cardTimer = nil
        let c = capture; capture = nil
        Task { await c?.stop() }
        avatar?.setMode(.avatar)
        avatar?.setWork(frame: nil, caption: nil)
    }

    // MARK: code view (VS Code, dedicated profile)

    private func showFile(_ item: WorkTasks.Item, file: String, line: Int?) async {
        guard let cli = Self.codeCLI else { showCard(); return }
        let root = Self.repoRoot(for: file, hint: item.repoPath ?? item.workingDirectory)
        // Only files inside the task's repository are shown.
        guard file.hasPrefix(root + "/") || file == root else { showCard(); return }
        Self.writeProfileSettings()
        var args = ["--user-data-dir", Self.profileDir.appendingPathComponent("data").path,
                    "--extensions-dir", Self.profileDir.appendingPathComponent("extensions").path]
        if openedRoot != root { args += ["--new-window", root] } else { args += ["--reuse-window"] }
        args += ["--goto", line.map { "\(file):\($0)" } ?? file]
        Self.run(cli, args)
        openedRoot = root
        openedFile = file
        showing = (file as NSString).lastPathComponent
        cardTimer?.invalidate(); cardTimer = nil

        if capture == nil {
            // Wait for the window to appear, then capture just that window.
            for _ in 0..<30 {
                if let window = await Self.findWorkWindow() {
                    let c = WindowCapture()
                    c.onFrame = { [weak avatar] image in avatar?.setWork(frame: image) }
                    c.onStopped = { [weak self] in Task { @MainActor in self?.windowClosed() } }
                    do { try await c.start(window); capture = c } catch {
                        Diagnostics.log("[share] Couldn't capture the editor window: \(error.localizedDescription)")
                    }
                    break
                }
                try? await Task.sleep(for: .milliseconds(500))
                if taskID != item.id { return }
            }
            if capture == nil { showCard() }
        }
    }

    private func windowClosed() {
        capture = nil
        openedRoot = nil
        if isSharing { showCard() }
    }

    // MARK: activity card (no file in play)

    private func showCard() {
        showing = "Activity log"
        cardTimer?.invalidate()
        let render = { [weak self] in
            guard let self, let id = self.taskID, let item = self.tasks?.items.first(where: { $0.id == id }) else { return }
            self.avatar?.setWork(frame: Self.card(for: item))
        }
        render()
        cardTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in Task { @MainActor in render() } }
    }

    private static func card(for item: WorkTasks.Item) -> CIImage {
        let W = 1280.0, H = 720.0
        let img = NSImage(size: NSSize(width: W, height: H), flipped: true) { rect in
            NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 1).setFill(); rect.fill()
            let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: NSColor.white]
            let sub: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor(white: 0.65, alpha: 1)]
            let mono: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular), .foregroundColor: NSColor(white: 0.88, alpha: 1)]
            let tool: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 20, weight: .regular),
                                                       .foregroundColor: NSColor(calibratedRed: 0.45, green: 0.85, blue: 0.80, alpha: 1)]
            (item.title as NSString).draw(in: NSRect(x: 60, y: 90, width: W - 120, height: 44), withAttributes: title)
            let state = item.state == .running ? "Working" : item.state.rawValue.capitalized
            ("\(state)\(item.branch.map { " · branch \($0)" } ?? "")" as NSString).draw(at: NSPoint(x: 60, y: 140), withAttributes: sub)
            var y = 200.0
            for line in item.log.suffix(16) {
                let text = String(line.text.replacingOccurrences(of: "\n", with: " ").prefix(95))
                (text as NSString).draw(in: NSRect(x: 60, y: y, width: W - 120, height: 28), withAttributes: line.isTool ? tool : mono)
                y += 30
            }
            return true
        }
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return CIImage(color: .black) }
        return CIImage(cgImage: cg)
    }

    // MARK: helpers

    static var codeCLI: String? {
        ["/opt/homebrew/bin/code", "/usr/local/bin/code",
         "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
         NSHomeDirectory() + "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var profileDir: URL { Paths.support.appendingPathComponent("vscode-work-view") }

    /// A separate VS Code profile: one tab, nothing restored, files read-only, no extensions or prompts.
    private static func writeProfileSettings() {
        let user = profileDir.appendingPathComponent("data/User")
        try? FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: profileDir.appendingPathComponent("extensions"), withIntermediateDirectories: true)
        var settings: [String: Any] = [
            "window.title": "${activeEditorShort} — \(marker)",
            "workbench.editor.showTabs": "single",
            "workbench.startupEditor": "none",
            "window.restoreWindows": "none",
            "files.readonlyInclude": ["**": true],
            "editor.fontSize": 17,
            "editor.minimap.enabled": false,
            "editor.cursorBlinking": "solid",
            "workbench.tips.enabled": false,
            "workbench.enableExperiments": false,
            "workbench.secondarySideBar.defaultVisibility": "hidden",
            "chat.commandCenter.enabled": false,
            "update.mode": "none",
            "extensions.ignoreRecommendations": true,
            "telemetry.telemetryLevel": "off",
            "security.workspace.trust.startupPrompt": "never",
            "security.workspace.trust.banner": "never",
            "git.openRepositoryInParentFolders": "never",
        ]
        // Keep your own colour theme so it looks like your editor.
        let mine = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Code/User/settings.json")
        if let d = try? Data(contentsOf: mine), let text = String(data: d, encoding: .utf8),
           let r = text.range(of: #""workbench\.colorTheme"\s*:\s*"([^"]+)""#, options: .regularExpression) {
            let theme = text[r].split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) ?? ""
            if !theme.isEmpty { settings["workbench.colorTheme"] = theme }
        }
        if let d = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: user.appendingPathComponent("settings.json"))
        }
    }

    private static func repoRoot(for file: String, hint: String?) -> String {
        var dir = (file as NSString).deletingLastPathComponent
        while dir.count > 1 {
            if FileManager.default.fileExists(atPath: dir + "/.git") { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return hint ?? (file as NSString).deletingLastPathComponent
    }

    private static func run(_ cli: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    private static func findWorkWindow() async -> SCWindow? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return nil }
        return content.windows.first { ($0.title ?? "").contains(marker) && $0.frame.width > 300 }
    }
}

/// Captures exactly one window (never the display) and hands out its frames.
final class WindowCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.dlundh.DanielAvatar.workshare")
    var onFrame: ((CIImage) -> Void)?
    var onStopped: (() -> Void)?

    func start(_ window: SCWindow) async throws {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(2, 1920 / max(window.frame.width, 1))
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = sb.imageBuffer else { return }
        onFrame?(CIImage(cvPixelBuffer: pb))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onStopped?() }
}

/// Approve / decline buttons on the "share your work?" notification, so you can answer without switching apps.
final class ShareNotifications: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let category = "SHARE_REQUEST"
    var onAnswer: ((Bool) -> Void)?

    func install() {
        let c = UNUserNotificationCenter.current()
        let approve = UNNotificationAction(identifier: "APPROVE", title: "Share it", options: [])
        let decline = UNNotificationAction(identifier: "DECLINE", title: "Not now", options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [approve, decline], intentIdentifiers: [])])
        c.delegate = self
    }

    func ask(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = Self.category
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "share-request", content: content, trigger: nil))
    }

    func clear() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["share-request"])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.notification.request.content.categoryIdentifier == Self.category else { return }
        let id = response.actionIdentifier
        guard id == "APPROVE" || id == "DECLINE" else { return }   // a plain click just opens the app
        let approved = id == "APPROVE"
        await MainActor.run { onAnswer?(approved) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}
