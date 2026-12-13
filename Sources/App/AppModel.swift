import AppKit
import AVFoundation
import Combine
import EventKit
import Speech
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings { didSet { if settings != oldValue { settings.save(); settingsChanged(from: oldValue) } } }
    @Published var autoJoin: Set<String> = []        // meeting ids the avatar will join
    @Published var discloseOverride: [String: Bool] = [:]
    @Published private(set) var portraitImage: NSImage?
    @Published private(set) var faceFound = false
    @Published var neuralStatus = ""
    @Published private(set) var claudeStatus = "Checking…"
    /// Avatar level, XP and unlocks (see AvatarProgress), and the latest improvement to celebrate.
    @Published private(set) var progress = AvatarProgress(xp: 0, level: 1, levelFloor: 0, nextLevelAt: 100, unlocks: [], version: 1)
    @Published var levelUp: LevelUp?
    /// True while the realistic avatar is starting (the Talk view shows a calm "waking up" state).
    @Published private(set) var avatarWaking = false
    private var progressWatch: AnyCancellable?

    let engine = LocalEngine()
    let voice = VoiceSynth()
    let voiceLab = VoiceLab()
    let faceLab = FaceLab()
    let training = TrainingStudio()
    let performance = PerformanceMonitor()
    let tasks = WorkTasks()
    let memory = AvatarMemory()
    let workShare = WorkShare()
    let shareNotifications = ShareNotifications()
    let history = MeetingHistory()
    let avatar = AvatarEngine()
    let camera = VirtualCameraFeeder()
    let cameraInstaller = CameraExtensionInstaller()
    let calendar = CalendarService()
    let knowledge = KnowledgeManager()
    let listener = SpeechListener()
    lazy var pipeline = SpeechPipeline(voice: voice, avatar: avatar, engine: engine) { [unowned self] in self.settings }
    lazy var talk = TalkSession(app: self)
    lazy var meetingAgent = MeetingAgent(app: self)

    private var scheduler: Timer?
    private let autoJoinFile = Paths.support.appendingPathComponent("auto-join.json")

    init() {
        settings = AppSettings.load()
        AudioDevices.repairDefaultMicIfStuck(virtualName: settings.virtualMicName)
        // Chatterbox Turbo is 2-3x faster than the original model at the same quality.
        if settings.cloneModel == "mlx-community/chatterbox-fp16" { settings.cloneModel = "mlx-community/chatterbox-turbo-8bit" }
        voice.engine = engine
        let eng = engine
        let perf = performance
        knowledge.store.batchEmbed = { texts in
            // Indexing batches wait while the avatar needs the Mac's full attention (see PerformanceMonitor).
            // A single text is a search for a question being answered right now: never hold that back.
            if texts.count > 1 {
                for _ in 0..<600 { if await MainActor.run(body: { perf.holdBackground }) { try? await Task.sleep(for: .seconds(1)) } else { break } }
            }
            return await eng.embed(texts)
        }
        knowledge.claudePath = { [unowned self] in ClaudeSession.locateCLI(preferred: self.settings.claudePath) }
        knowledge.onConnectorsChanged = { [unowned self] in
            Diagnostics.log("Connectors for the avatar: \(self.knowledge.usableServers.filter { self.mcpAllowed($0) }.map(\.name))")
            self.talk.restartQuietly()
        }
        if let data = try? Data(contentsOf: autoJoinFile), let saved = try? JSONDecoder().decode(AutoJoinState.self, from: data) {
            autoJoin = saved.ids
            discloseOverride = saved.disclose
        }
        let feeder = camera
        avatar.frameSinks.append { pb in feeder.push(pb) }
        avatar.setInitials(from: settings.ownerName)
        loadPortrait()
        // The realistic avatar takes a little while to start: show the calm waiting state from the first frame.
        if settings.renderer == .neural, !settings.portraitPath.isEmpty { avatar.setWaking(true); avatarWaking = true }
        avatar.start()
        training.engine = engine
        performance.app = self
        performance.start()
        tasks.app = self
        tasks.onFinished = { [weak self] t in self?.meetingAgent.taskFinished(t) }
        workShare.avatar = avatar
        workShare.tasks = tasks
        tasks.onFocus = { [weak self] t in self?.workShare.follow(t) }
        memory.onChange = { [weak self] note in
            self?.talk.memoryNotes.append(note)
            self?.meetingAgent.memoryChanged(note)
        }
        shareNotifications.install()
        shareNotifications.onAnswer = { [weak self] ok in
            guard let self else { return }
            if ok { self.meetingAgent.approveShare() } else { self.meetingAgent.declineShare() }
        }
        // Every time the motion library is rebuilt (new recordings learned), see what improved.
        progressWatch = training.$library.dropFirst().removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshProgress() }
        }
        refreshProgress(announce: false)
        training.ownerName = settings.ownerName
        // A guided reading session exists to improve the voice; other recordings only if there's no voice yet.
        training.onVoiceMaterial = { [unowned self] s in
            guard s.kind == .reading || self.settings.voiceProfile == nil else { return }
            Task { @MainActor in await self.useForVoice(s) }
        }
    }

    /// Switches the voice clone to another reference clip (chosen in Avatar & Voice).
    func useReference(_ file: URL, text: String) async {
        guard var p = settings.voiceProfile else { return }
        p.referenceFile = file.path
        p.referenceText = text
        applyVoiceProfile(p)
        if settings.voiceEngine == .cloned {
            await engine.warmVoice(model: settings.cloneModel, reference: p.referenceFile, referenceText: p.referenceText)
        }
    }

    /// Re-clones the voice from a training session's speech.
    func useForVoice(_ s: TrainingStudio.Session) async {
        guard s.hasVoice, let p = await voiceLab.analyze(s.voiceFile) else { return }
        applyVoiceProfile(p)
        training.markUsedForVoice(s)
        training.status = "Your cloned voice now uses \"\(s.title)\"."
        if settings.voiceEngine == .cloned {
            await engine.warmVoice(model: settings.cloneModel, reference: p.referenceFile, referenceText: p.referenceText)
        }
    }

    func onLaunch() async {
        await checkClaude()
        if CGPreflightScreenCaptureAccess() { await MeetingCapture.verifyPermission() }
        calendar.scheduledLinks = { [unowned self] in self.settings.scheduledLinks }
        calendar.scanMail = { [unowned self] in self.settings.findInvitesInMail }
        await calendar.refresh(icsFeeds: settings.icsFeeds)
        calendar.startAutoRefresh { [unowned self] in self.settings.icsFeeds }
        await knowledge.refreshMCP()
        await refreshGitHub()
        // An older DanielAvatar Camera can't tell when a meeting is showing it: update it (no approval needed).
        if VirtualCameraFeeder.isInstalled, VirtualCameraFeeder.viewers == nil, Bundle.main.bundlePath.hasPrefix("/Applications") {
            Diagnostics.log("Updating DanielAvatar Camera")
            // This app still holds the old camera until it restarts: no picture in meetings, no "camera chosen" signal.
            cameraInstaller.onCompleted = { [weak self] in
                guard let self, !self.meetingAgent.isActive else { return }
                Diagnostics.log("DanielAvatar Camera updated; restarting to connect to it")
                self.relaunch()
            }
            cameraInstaller.activate()
        }
        if engine.isInstalled {
            await engine.start()
            if settings.voiceEngine == .cloned, let p = settings.voiceProfile {
                await engine.warmVoice(model: settings.cloneModel, reference: p.referenceFile, referenceText: p.referenceText)
            }
            if settings.renderer == .neural { await prepareNeural() }
            training.processPending()   // recordings added while the engine was off
        }
        talk.prewarm()
        pipeline.warmFillers()
        // Catch up on knowledge sources: finishes interrupted indexing and picks up changed files (only those are read).
        Task { @MainActor in
            if self.engine.isInstalled { _ = await self.engine.ensureRunning() }
            await self.knowledge.reindexAll()
        }
        scheduler = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkAutoJoin() }
        }
        // The camera switch should feel immediate.
        cameraWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkAvatarCamera() }
        }
    }

    // MARK: Claude

    /// Re-runs the checks that need a real test (used by Re-check and when returning to the app).
    func recheck() async {
        await checkClaude()
        await MeetingCapture.verifyPermission()
        objectWillChange.send()
    }

    func checkClaude() async {
        guard let path = ClaudeSession.locateCLI(preferred: settings.claudePath) else {
            claudeStatus = "Claude Code CLI not found. Install it (curl -fsSL https://claude.ai/install.sh | bash) and sign in with your Claude plan."
            return
        }
        let r = await Shell.run(path, ["--version"])
        claudeStatus = r.status == 0 ? "Found \(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) at \(path)" : "Claude CLI at \(path) didn't run: \(r.output.prefix(200))"
    }

    func claudeOptions(model: String, prompt: String) -> ClaudeSession.Options {
        var tools = ["Read", "Grep", "Glob", "LS", "TodoWrite"]
        if settings.allowWebSearch { tools += ["WebSearch", "WebFetch"] }
        // Connector tools are allowed one by one, read-only ones only (learned from the session's own tool list),
        // so the avatar can look things up in Jira, GitHub, Drive... but never create, edit, send or delete.
        let known = UserDefaults.standard.stringArray(forKey: "mcpTools") ?? []
        let readOnly = Self.readOnlyTools(known, allowedPrefixes: allowedToolPrefixes)
        tools += readOnly
        // Hide everything else from the model: other connectors (e.g. developer tools with hundreds of tools)
        // slow every reply down and make Claude search for tools first; write tools aren't allowed anyway.
        let allowedServers = Set(allowedToolPrefixes)
        let otherServers = knowledge.mcpServers.map { $0.toolPrefix }.filter { !allowedServers.contains($0 + "__") }
        let writeTools = known.filter { name in allowedToolPrefixes.contains(where: { name.hasPrefix($0) }) && !readOnly.contains(name) }
        return ClaudeSession.Options(executable: ClaudeSession.locateCLI(preferred: settings.claudePath) ?? "/usr/local/bin/claude",
                                     model: model, systemPrompt: prompt, addDirs: knowledge.readableDirectories, allowedTools: tools,
                                     disallowedTools: otherServers + writeTools)
    }

    var knowledgeSummary: String {
        let servers = knowledge.usableServers.filter { mcpAllowed($0) }.map(\.label)
        var text = Persona.knowledgeSection(sources: knowledge.sources, mcpServers: servers)
        // Facts learned from earlier lookups that save a round trip every time.
        if let id = UserDefaults.standard.string(forKey: "atlassianCloudId") {
            let site = UserDefaults.standard.string(forKey: "atlassianSite").map { " (\($0))" } ?? ""
            text += "\nJira/Confluence: use cloudId \(id)\(site) directly; there's no need to look up accessible resources first."
        }
        return text
    }

    /// Picks up reusable facts from tool results (currently the Atlassian site id).
    func learnFromToolResult(_ text: String) {
        guard UserDefaults.standard.string(forKey: "atlassianCloudId") == nil,
              let r = text.range(of: #""cloudId"\s*:\s*"([0-9a-f-]{36})""#, options: .regularExpression) else { return }
        let id = String(text[r]).components(separatedBy: "\"").dropLast().last ?? ""
        guard id.count == 36 else { return }
        UserDefaults.standard.set(id, forKey: "atlassianCloudId")
        if let u = text.range(of: #"https://[a-z0-9-]+\.atlassian\.net"#, options: .regularExpression) {
            UserDefaults.standard.set(String(text[u]), forKey: "atlassianSite")
        }
        Diagnostics.log("Learned the Atlassian site id; future Jira lookups skip a step")
    }

    /// Whether the avatar may use a connector: your choice if you've set one, else knowledge connectors only.
    /// Prefixes of connector tools the avatar may use: your chosen (or knowledge-type) connectors, including the
    /// ones connected to your Claude account.
    var allowedToolPrefixes: [String] {
        let local = knowledge.usableServers.filter { mcpAllowed($0) }.map { $0.toolPrefix + "__" }
        let account = knowledge.mcpServers.filter { $0.accountOnly && mcpAllowed($0) }.map { $0.toolPrefix + "__" }
        return local + account
    }

    static func readOnlyTools(_ all: [String], allowedPrefixes: [String]) -> [String] {
        let write = #"(create|update|edit|delete|remove|send|post|add|transition|write|upload|move|rename|share|trash|untrash|destructive|executewrite|comment|reply|publish|modify|batch|forward|respond|set|merge|close|assign|approve|request|invite|schedule|draft|label|archive|import|copy|fork|push|dispatch|rerun|cancel|enable|disable)"#
        return all.filter { name in
            guard name.hasPrefix("mcp__"), allowedPrefixes.contains(where: { name.hasPrefix($0) }) else { return false }
            let tool = (name.components(separatedBy: "__").last ?? name).lowercased()
            return tool.range(of: write, options: .regularExpression) == nil
        }
    }

    /// Records the tools a session reported. Returns true if the allowed set changed (restart to apply).
    func learnTools(_ tools: [String]) -> Bool {
        let mcp = tools.filter { $0.hasPrefix("mcp__") }.sorted()
        let old = UserDefaults.standard.stringArray(forKey: "mcpTools") ?? []
        guard mcp != old else { return false }
        UserDefaults.standard.set(mcp, forKey: "mcpTools")
        return Self.readOnlyTools(mcp, allowedPrefixes: allowedToolPrefixes) != Self.readOnlyTools(old, allowedPrefixes: allowedToolPrefixes)
    }

    func mcpAllowed(_ s: KnowledgeManager.MCPServer) -> Bool {
        if settings.enabledMCPServers.isEmpty { return s.isKnowledgeSource }
        return settings.enabledMCPServers.contains(s.name)
    }

    static func describeTool(_ name: String) -> String {
        switch name {
        case "Read": return "Reading files…"
        case "Grep", "Glob", "LS": return "Searching the code and documents…"
        case "WebSearch", "WebFetch": return "Checking the web…"
        default:
            if name.hasPrefix("mcp__") {
                let server = name.components(separatedBy: "__").dropFirst().first?.split(separator: "_").last.map(String.init) ?? "a connector"
                return "Looking it up in \(server.capitalized)…"
            }
            return "Working…"
        }
    }

    // MARK: Audio routing

    func useSpeakers() {
        guard !meetingAgent.isActive else { return }
        pipeline.primary.setDevice(nil)
        pipeline.monitorEnabled = false
    }

    // MARK: Avatar

    func setPortrait(_ url: URL) {
        let dest = Paths.avatar.appendingPathComponent("portrait.\(url.pathExtension.isEmpty ? "jpg" : url.pathExtension)")
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: url, to: dest)
        settings.portraitPath = dest.path
        settings.portraitVideoPath = ""
        loadPortrait()
        if settings.renderer == .neural { Task { await prepareNeural(restart: true) } }
    }

    /// Uses the Face Lab's results: the best still drives the built-in avatar, the best clip the neural one.
    func applyFaceReport(_ r: FaceLab.FaceReport) {
        try? FileManager.default.removeItem(at: FaceLab.PoseRange.file)   // re-measured from the new session
        settings.portraitPath = r.bestStill
        settings.portraitVideoPath = r.clip ?? ""
        loadPortrait()
        if settings.renderer == .neural { Task { await prepareNeural(restart: true) } }
    }

    func loadPortrait() {
        let img = settings.portraitPath.isEmpty ? nil : NSImage(contentsOfFile: settings.portraitPath)
        portraitImage = img
        let cg = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        faceFound = avatar.setPortrait(cg, background: settings.background)
    }

    /// Starts the live neural talking head: one continuous stream from your best Face Lab still (or photo),
    /// with natural idle motion between sentences and speech spliced in as it's spoken.
    func prepareNeural(restart: Bool = false) async {
        guard !settings.portraitPath.isEmpty else { neuralStatus = "Choose a photo or record a Face Lab session first."; return }
        if !avatar.isLive { avatar.setWaking(true); avatarWaking = true }
        defer { if !avatar.isLive { avatar.setWaking(false) }; avatarWaking = false }
        guard await engine.ensureRunning(), engine.avatarAvailable else {
            neuralStatus = "Install the local AI engine below to use the realistic avatar."
            return
        }
        neuralStatus = "Starting the live avatar…"
        do {
            let info = try await engine.liveStart(photo: settings.portraitPath, restart: restart)
            guard let stream = LiveStream(info: info) else { neuralStatus = "Couldn't open the live stream."; return }
            avatar.setLive(stream)
            neuralStatus = "Live avatar running."
            // Head movements use the owner's own range, measured from the latest Face Lab session.
            if FaceLab.PoseRange.load() == nil, let session = latestFaceSession {
                neuralStatus = "Measuring your natural head movement from the Face Lab session…"
                if await faceLab.measurePose(session, engine: engine) != nil {
                    await prepareNeural(restart: true)   // restart with your measured angles
                    return
                }
            }
            Diagnostics.log("Live avatar started (t0 \(info.t0))")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                let st = await self.engine.liveStatus()
                if let ms = st["ms_per_frame"] as? Double, ms > 0 {
                    self.neuralStatus = "Live avatar running · \(Int(1000 / ms)) rendered fps, smoothed to 25"
                }
            }
        } catch {
            neuralStatus = "Live avatar: \(error.localizedDescription)"
            Diagnostics.log("Live avatar failed: \(error.localizedDescription)")
        }
    }

    var latestFaceSession: URL? {
        (try? FileManager.default.contentsOfDirectory(at: Paths.avatar, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix("face-session-") }.sorted { $0.path > $1.path }.first
    }

    func updateLivePause(visible: Bool) {
        guard avatar.isLive else { return }
        engine.livePause(!visible && !meetingAgent.isActive)
    }

    func stopNeural() {
        avatar.setLive(nil)
        Task { await engine.liveStop() }
        neuralStatus = ""
    }

    /// Recomputes the avatar's level and, if it improved, raises a celebration and bumps its version.
    func refreshProgress(announce: Bool = true) {
        let d = UserDefaults.standard
        var p = AvatarProgress.compute(app: self)
        let seen = Set(d.stringArray(forKey: "seenUnlocks") ?? [])
        let now = Set(p.unlocks.filter(\.unlocked).map(\.id))
        let seenLevel = d.integer(forKey: "seenLevel")
        let seenXP = d.integer(forKey: "seenXP")
        var version = d.integer(forKey: "avatarVersion")
        if version == 0 {
            // First run of the progress system: start from what's already been learned.
            version = 1 + training.sessions.filter { $0.state == "done" }.count
            d.set(version, forKey: "avatarVersion")
        }
        let fresh = now.subtracting(seen)
        let improved = !fresh.isEmpty || p.xp >= seenXP + 20 || p.level > seenLevel
        if improved && seenLevel > 0 { version += 1; d.set(version, forKey: "avatarVersion") }
        p.version = version
        progress = p
        if improved {
            let abilities = p.unlocks.filter { fresh.contains($0.id) }.map { "\($0.title): \($0.detail)" }
            if announce || seenLevel == 0 {
                levelUp = LevelUp(level: p.level, title: p.title, leveledUp: p.level > seenLevel, version: version,
                                  newAbilities: seenLevel == 0 ? p.unlocks.filter(\.unlocked).map(\.title) : abilities)
                Diagnostics.log("Avatar improved: level \(p.level), v\(version), new: \(fresh.sorted())")
            }
            d.set(Array(now), forKey: "seenUnlocks")
            d.set(p.level, forKey: "seenLevel")
            d.set(p.xp, forKey: "seenXP")
        }
    }

    private func settingsChanged(from old: AppSettings) {
        if old.voiceProfile != settings.voiceProfile || old.portraitPath != settings.portraitPath
            || old.portraitVideoPath != settings.portraitVideoPath { refreshProgress() }
        if old.voiceEngine != settings.voiceEngine || old.systemVoiceID != settings.systemVoiceID || old.speechRate != settings.speechRate
            || old.voiceProfile != settings.voiceProfile || old.cloneSpeed != settings.cloneSpeed { pipeline.warmFillers() }
        if old.chatModel != settings.chatModel || old.ownerName != settings.ownerName || old.speakingStyle != settings.speakingStyle {
            talk.restartQuietly()
        }
        if old.background != settings.background { loadPortrait() }
        if old.ownerName != settings.ownerName { avatar.setInitials(from: settings.ownerName) }
        if old.renderer != settings.renderer {
            if settings.renderer == .neural { Task { await prepareNeural() } } else { stopNeural() }
        }
        if old.icsFeeds != settings.icsFeeds || old.scheduledLinks != settings.scheduledLinks || old.findInvitesInMail != settings.findInvitesInMail { Task { await calendar.refresh(icsFeeds: settings.icsFeeds) } }
    }

    // MARK: Voice Lab

    func applyVoiceProfile(_ p: VoiceProfile) {
        settings.voiceProfile = p
        settings.speechRate = p.suggestedSystemRate
        settings.cloneSpeed = p.suggestedCloneSpeed
    }

    func preview(_ text: String) {
        useSpeakers()
        pipeline.silence()
        var splitter = SentenceSplitter()
        for s in splitter.push(text + " ") { pipeline.say(s) }
        if let rest = splitter.flush() { pipeline.say(rest) }
    }

    // MARK: Meetings

    struct AutoJoinState: Codable { var ids: Set<String>; var disclose: [String: Bool] }

    func setAutoJoin(_ id: String, _ on: Bool) {
        if on { autoJoin.insert(id) } else { autoJoin.remove(id) }
        saveAutoJoin()
    }

    func disclose(for id: String) -> Bool { discloseOverride[id] ?? settings.discloseByDefault }
    func setDisclose(_ id: String, _ on: Bool) { discloseOverride[id] = on; saveAutoJoin() }

    private func saveAutoJoin() {
        if let data = try? JSONEncoder().encode(AutoJoinState(ids: autoJoin, disclose: discloseOverride)) { try? data.write(to: autoJoinFile) }
    }

    func isAutoJoin(_ m: UpcomingMeeting) -> Bool {
        // Meetings you added by link are there for the avatar to join.
        m.source == "Link" || autoJoin.contains(m.id) || (settings.autoJoinByDefault && m.link != nil) || hasAutoJoinKeyword(m)
    }

    /// An invite that mentions the keyword (e.g. "avatar" in the title or description) is joined automatically.
    func hasAutoJoinKeyword(_ m: UpcomingMeeting) -> Bool {
        let k = settings.autoJoinKeyword.trimmingCharacters(in: .whitespaces).lowercased()
        guard !k.isEmpty, m.link != nil else { return false }
        let pattern = "\\b" + NSRegularExpression.escapedPattern(for: k) + "\\b"
        return (m.title + " " + m.notes).lowercased().range(of: pattern, options: .regularExpression) != nil
    }

    /// Takes over a meeting you already started in Teams (or Zoom) on this Mac.
    func joinCurrentMeeting(_ platform: MeetingPlatform = .teams, title: String = "") async {
        let m = UpcomingMeeting(id: "now-\(Int(Date().timeIntervalSince1970))", title: title.isEmpty ? "Meeting started on this Mac" : title,
                                start: Date(), end: Date().addingTimeInterval(3600), calendar: platform.label, attendees: [], notes: "",
                                link: nil, source: "This Mac")
        // If it matches an event on the calendar, use the invite for context.
        let now = Date()
        let event = calendar.meetings.first { $0.start.addingTimeInterval(-600) <= now && now < $0.end && $0.link?.platform == platform }
        await meetingAgent.join(event ?? m, disclose: settings.discloseByDefault, alreadyOpen: platform)
    }

    private var joinedIDs: Set<String> = []

    /// The title of a Teams meeting window that's open on this Mac right now (nil if none).
    /// Teams' own views are titled "Chat | …", "Calendar | …"; a meeting window is titled after the meeting.
    /// `onScreenOnly: false` also finds a minimized meeting window or one on another desktop.
    static func openMeetingWindowTitle(_ platform: MeetingPlatform = .teams, onScreenOnly: Bool = true) -> String? {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        let views: Set<String> = ["chat", "calendar", "activity", "teams", "meet", "calls", "files", "apps", "people", "copilot",
                                  "communities", "onedrive", "microsoft teams", "settings", "assignments", "help", ""]
        let pids = Set(NSWorkspace.shared.runningApplications.filter { platform.bundleIDs.contains($0.bundleIdentifier ?? "") }.map(\.processIdentifier))
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (w[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let title = w[kCGWindowName as String] as? String, !title.isEmpty,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) > 400, (b["Height"] ?? 0) > 300 else { continue }
            let head = title.split(separator: "|").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if !views.contains(head) { return title }
        }
        return nil
    }

    /// A meeting you left: don't take it over again while its window is still open.
    var leftMeetingWindow: String?

    // MARK: You choose the avatar by choosing its camera

    /// The avatar steps into a meeting you're in when you pick "DanielAvatar Camera" in the meeting app,
    /// and steps out when you switch back to your own camera. Nothing happens on its own otherwise.
    private var cameraViewersSince = Date.distantPast
    private var lastViewers = 0
    private(set) var startedByCamera = false

    let micBridge = MicBridge()

    /// Your voice follows the camera: in a meeting where you're on your own camera and the avatar isn't speaking
    /// for you, your real microphone goes into the virtual mic (which the meeting app uses as its microphone).
    private func updateMicBridge(viewers: Int?) {
        // In a call = Teams is recording audio (a meeting window can linger after a call; this can't).
        let inMeeting = AudioDevices.appIsCapturing(bundlePrefix: "com.microsoft.teams")
        let want = settings.voiceFollowsCamera && inMeeting && !meetingAgent.isActive && (viewers ?? 0) == 0
        if want, !micBridge.running, let vmic = AudioDevices.find(settings.virtualMicName, output: true) {
            micBridge.start(virtualMic: vmic.id)
        } else if !want, micBridge.running {
            micBridge.stop()
        }
    }

    /// Reach the avatar from anywhere: a Teams call from you is answered with video, and since Teams uses
    /// DanielAvatar Camera, the avatar steps in. Calls from anyone not on the list are left ringing.
    private var lastCallSeen = Date.distantPast
    private var lastAnswered = Date.distantPast

    private var lastPopupLog = ""

    private func checkIncomingCall() {
        guard settings.answerCalls, !meetingAgent.isActive, Date().timeIntervalSince(lastAnswered) > 20,
              MeetingJoiner.hasAccessibility else { return }
        guard MeetingJoiner.popupShowing(.teams) else { return }
        // Note what Teams shows (call toasts, "meeting started" banners) so the matching can be tuned.
        let popups = MeetingJoiner.teamsPopups(.teams)
        let summary = popups.joined(separator: " | ")
        if !summary.isEmpty, summary != lastPopupLog {
            lastPopupLog = summary
            Diagnostics.log("[meeting] Teams popup: \(summary.prefix(300))")
        }
        guard !popups.isEmpty, let call = MeetingJoiner.incomingCall(.teams) else { return }
        let allowed = (settings.answerCallsFrom.isEmpty ? settings.ownerName : settings.answerCallsFrom)
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { $0.count >= 3 }
        let shown = call.texts.joined(separator: " · ")
        guard allowed.contains(where: { shown.lowercased().contains($0) }) else {
            if Date().timeIntervalSince(lastCallSeen) > 30 {
                lastCallSeen = Date()
                Diagnostics.log("[meeting] Incoming call not on the answer list — left ringing (\(shown.prefix(120)))")
            }
            return
        }
        lastAnswered = Date()
        if MeetingJoiner.press(call.accept) {
            Diagnostics.log("[meeting] \(call.isMeeting ? "Joining a meeting you started" : "Answered a call from you") (“\(call.label)”): the avatar will step in")
            if !call.isMeeting { takeCall() }
            if call.isMeeting {
                // A meeting opens on Teams' pre-join screen first: press "Join now" there.
                Task { @MainActor in
                    for _ in 0..<20 {
                        try? await Task.sleep(for: .seconds(1))
                        if MeetingJoiner.pressJoinNow(.teams) { Diagnostics.log("[meeting] Pressed “Join now”"); break }
                    }
                }
            }
        } else {
            Diagnostics.log("[meeting] Couldn't press “\(call.label)” to answer the call")
        }
    }

    /// Teams' own notifications are drawn where Accessibility can't see them, so they're read from the screen.
    private var readingToasts = false
    private var lastToastRead = Date.distantPast
    private var lastToastLog = ""

    private func checkToasts() {
        guard settings.answerCalls, !meetingAgent.isActive, !readingToasts, Date().timeIntervalSince(lastToastRead) >= 1.5,
              Date().timeIntervalSince(lastAnswered) > 20,
              NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.microsoft.teams2" }) else { return }
        readingToasts = true
        lastToastRead = Date()
        Task { @MainActor in
            defer { self.readingToasts = false }
            let words = await TeamsToasts.read()
            guard !words.isEmpty else { return }
            let text = words.map(\.text).joined(separator: " · ")
            let lower = text.lowercased()
            // A ringing call shows Accept (with video / with audio) and Decline buttons.
            let squashed = lower.replacingOccurrences(of: "8", with: "e").replacingOccurrences(of: "@", with: "e")
            let isCall = ["calling", "incoming", "video call", "audio call", "call from", "decline", "accept", "with video", "with audio"]
                .contains(where: squashed.contains)
            let isMeeting = lower.contains("join") && (lower.contains("meeting") || lower.contains("started"))
            // Only Teams call/meeting notifications are logged (that screen area can show other things too).
            guard isCall || isMeeting else { return }
            if text != self.lastToastLog {
                self.lastToastLog = text
                Diagnostics.log("[meeting] Teams notification: \(text.prefix(240))")
            }
            let allowed = (self.settings.answerCallsFrom.isEmpty ? self.settings.ownerName : self.settings.answerCallsFrom)
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { $0.count >= 3 }
            guard allowed.contains(where: lower.contains) else {
                Diagnostics.log("[meeting] A call or meeting from someone not on the answer list — left alone")
                self.lastAnswered = Date()
                return
            }
            self.lastAnswered = Date()
            if isCall {
                // The left-most Accept is "with video".
                let accepts = words.filter { $0.text.lowercased().replacingOccurrences(of: "8", with: "e").hasPrefix("acc") }
                if let accept = accepts.min(by: { $0.screenRect.minX < $1.screenRect.minX }) {
                    TeamsToasts.click(accept.screenRect)
                    Diagnostics.log("[meeting] Answered your call (clicked “\(accept.text)”): the avatar will step in")
                } else {
                    TeamsToasts.acceptVideoCallShortcut()
                    Diagnostics.log("[meeting] Answered your call (Teams shortcut ⌘⇧A): the avatar will step in")
                }
                self.takeCall()
            } else if let join = words.first(where: { $0.text.lowercased().hasPrefix("join") }) {
                self.startedByCamera = true
                TeamsToasts.click(join.screenRect)
                Diagnostics.log("[meeting] Joining the meeting you started (clicked “\(join.text)”)")
                for _ in 0..<20 {
                    try? await Task.sleep(for: .seconds(1))
                    if MeetingJoiner.pressJoinNow(.teams) { Diagnostics.log("[meeting] Pressed “Join now”"); break }
                }
            }
        }
    }

    /// The avatar takes a call you made to it: it starts listening and talking as soon as the call connects —
    /// whatever camera Teams uses — and the session ends when the call does.
    private func takeCall() {
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(1))
                if AudioDevices.appIsCapturing(bundlePrefix: "com.microsoft.teams") { break }
            }
            guard !self.meetingAgent.isActive else { return }
            self.micBridge.stop()
            self.meetingAgent.isCallSession = true
            await self.joinCurrentMeeting(.teams, title: "Call with \(self.settings.ownerFirstName)")
        }
    }

    private func checkAvatarCamera() {
        checkToasts()
        checkIncomingCall()
        updateMicBridge(viewers: VirtualCameraFeeder.viewers)
        guard settings.autoTakeOverMeetings, let viewers = VirtualCameraFeeder.viewers else { return }
        if viewers != lastViewers { lastViewers = viewers; cameraViewersSince = Date() }
        let steady = Date().timeIntervalSince(cameraViewersSince) >= 1.5
        guard steady else { return }
        if viewers == 0 { leftMeetingWindow = nil }
        // After you press Leave in the avatar app, it stays out of that meeting until you pick the camera again.
        if viewers > 0, !meetingAgent.isActive, let title = Self.openMeetingWindowTitle(), title != leftMeetingWindow {
            Diagnostics.log("[meeting] DanielAvatar Camera chosen in “\(title)”: the avatar steps in")
            startedByCamera = true
            let name = title.split(separator: "|").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            Task { await joinCurrentMeeting(.teams, title: name) }
        } else if viewers == 0, meetingAgent.isActive, startedByCamera, !meetingAgent.isCallSession {
            Diagnostics.log("[meeting] Switched back to your own camera: the avatar steps out")
            startedByCamera = false
            Task { await meetingAgent.leave(pressLeave: false) }
        }
    }

    private var cameraWatch: Timer?

    private func checkAutoJoin() async {
        guard !meetingAgent.isActive else {
            if let m = meetingAgent.meeting, Date() > m.end.addingTimeInterval(120), meetingAgent.phase == .live {
                await meetingAgent.leave()   // the meeting ran long past its end time
            }
            return
        }
        let now = Date()
        for m in calendar.meetings where isAutoJoin(m) && m.link != nil && !joinedIDs.contains(m.id) {
            if m.start.addingTimeInterval(-Double(settings.joinLeadSeconds)) <= now, now < m.end {
                joinedIDs.insert(m.id)
                await meetingAgent.join(m, disclose: disclose(for: m.id))
                return
            }
        }
    }

    func joinNow(_ m: UpcomingMeeting) async {
        joinedIDs.insert(m.id)
        await meetingAgent.join(m, disclose: disclose(for: m.id))
    }

    /// Joins a meeting from a pasted link (no calendar event needed).
    func joinLink(_ text: String, title: String) async {
        guard let link = MeetingLink.find(in: [text]) else { return }
        let m = UpcomingMeeting(id: "adhoc-\(UUID().uuidString)", title: title.isEmpty ? "Ad-hoc meeting" : title, start: Date(),
                                end: Date().addingTimeInterval(3600), calendar: "Link", attendees: [], notes: "", link: link, source: "Link")
        await meetingAgent.join(m, disclose: settings.discloseByDefault)
    }

    // MARK: Setup checklist

    struct Check: Identifiable {
        let id: String
        let title: String
        let ok: Bool
        let detail: String
    }

    var checks: [Check] {
        let speechOK = SFSpeechRecognizer.authorizationStatus() == .authorized && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let vmic = AudioDevices.find(settings.virtualMicName) ?? AudioDevices.find("BlackHole")
        return [
            Check(id: "claude", title: "Claude Code CLI (your subscription)", ok: claudeStatus.hasPrefix("Found"), detail: claudeStatus),
            Check(id: "speech", title: "Microphone & speech recognition", ok: speechOK, detail: speechOK ? "Allowed" : "Needed to talk to the avatar"),
            Check(id: "fast", title: "Apple on-device model", ok: FastBrain.isAvailable, detail: FastBrain.availabilityDescription + " — used for instant meeting decisions"),
            Check(id: "github", title: "GitHub", ok: githubUser != nil && knowledge.mcpServers.contains { $0.name == "github" },
                  detail: githubUser.map { u in knowledge.mcpServers.contains { $0.name == "github" }
                      ? "Signed in as \(u) — the avatar can read your repos, issues and PRs; tasks can publish draft PRs"
                      : "Signed in as \(u) — click to give the avatar read-only access" }
                      ?? "Sign in with your browser so the avatar can read repos and tasks can open draft PRs"),
            Check(id: "calendar", title: "Calendars", ok: EKEventStore.authorizationStatus(for: .event) == .fullAccess, detail: calendar.access),
            Check(id: "screen", title: "Screen & system audio recording", ok: MeetingCapture.hasPermission(),
                  detail: MeetingCapture.hasPermission() ? "Lets the avatar hear and show the meeting"
                      : (screenPermissionRequested ? "Allowed it in System Settings? macOS applies it only after DanielAvatar restarts — click Relaunch."
                                                   : "Lets the avatar hear and show the meeting")),
            Check(id: "ax", title: "Accessibility", ok: MeetingJoiner.hasAccessibility, detail: "Lets it press Join / Leave in meeting apps"),
            Check(id: "camera", title: "DanielAvatar Camera", ok: VirtualCameraFeeder.isInstalled, detail: cameraInstaller.status.isEmpty ? "Virtual webcam for Teams, Zoom and Meet" : cameraInstaller.status),
            Check(id: "mic", title: "Virtual microphone", ok: vmic != nil, detail: vmic?.name ?? "Install BlackHole 2ch (free)"),
            Check(id: "portrait", title: "Avatar photo", ok: !settings.portraitPath.isEmpty, detail: faceFound ? "Face found" : "Choose a front-facing photo"),
            Check(id: "voice", title: "Your voice", ok: settings.voiceProfile != nil || settings.voiceEngine == .personal, detail: settings.voiceProfile.map { "Analyzed: \($0.pitchDescription) pitch, \($0.paceDescription) pace" } ?? "Record a sample in Voice Lab"),
        ]
    }

    func fix(_ id: String) async {
        switch id {
        case "speech": _ = await SpeechListener.requestPermissions()
        case "calendar": await calendar.requestAccess(); await calendar.refresh(icsFeeds: settings.icsFeeds)
        case "screen":
            if await MeetingCapture.verifyPermission() { break }
            if screenPermissionRequested { relaunch() } else {
                // A switch left over from an earlier build (different signature) shows as "on" but doesn't
                // apply to this one. Clear DanielAvatar's entry so this build registers itself fresh.
                _ = await Shell.run("/usr/bin/tccutil", ["reset", "ScreenCapture", Bundle.main.bundleIdentifier ?? "com.dlundh.DanielAvatar"])
                Diagnostics.log("Reset Screen Recording entry for DanielAvatar; requesting again")
                MeetingCapture.requestPermission()
                screenPermissionRequested = true
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        case "ax":
            guard !MeetingJoiner.hasAccessibility else { break }
            // Same as Screen Recording: a switch left over from an earlier build looks "on" in System Settings
            // but doesn't apply to this build. Clear DanielAvatar's entry, then ask again so it re-registers.
            _ = await Shell.run("/usr/bin/tccutil", ["reset", "Accessibility", Bundle.main.bundleIdentifier ?? "com.dlundh.DanielAvatar"])
            Diagnostics.log("Reset Accessibility entry for DanielAvatar; requesting again")
            MeetingJoiner.requestAccessibility()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            // The switch takes effect without a relaunch; re-check for a minute so the checklist turns green.
            Task { @MainActor in
                for _ in 0..<30 where !MeetingJoiner.hasAccessibility { try? await Task.sleep(for: .seconds(2)) }
                self.objectWillChange.send()
            }
        case "github": await connectGitHub()
        case "camera": cameraInstaller.activate()
        case "mic": runInTerminal("brew install --cask blackhole-2ch")
        case "claude": runInTerminal("curl -fsSL https://claude.ai/install.sh | bash && ~/.local/bin/claude")
        default: break
        }
        objectWillChange.send()
    }

    @Published var screenPermissionRequested = false

    // MARK: GitHub

    /// The GitHub account the `gh` CLI is signed in to (the token stays in gh's keychain entry; the app never reads it).
    @Published private(set) var githubUser: String?

    func refreshGitHub() async {
        guard let gh = Shell.which("gh") else { githubUser = nil; return }
        let r = await Shell.run(gh, ["api", "user", "--jq", ".login"])
        let login = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        githubUser = r.status == 0 && !login.isEmpty && !login.contains(" ") ? login : nil
    }

    /// Browser sign-in through GitHub's own CLI, then the read-only connector for the avatar.
    func connectGitHub() async {
        await refreshGitHub()
        if githubUser == nil {
            let login = "gh auth login --hostname github.com --web --git-protocol https"
            runInTerminal(Shell.which("gh") == nil ? "brew install gh && \(login)" : login)
            // Wait (up to 5 minutes) for the browser sign-in to finish.
            for _ in 0..<100 where githubUser == nil {
                try? await Task.sleep(for: .seconds(3))
                await refreshGitHub()
            }
            guard githubUser != nil else { return }
        }
        await knowledge.refreshMCP()
        if !knowledge.mcpServers.contains(where: { $0.name == "github" }),
           let preset = KnowledgeManager.presets.first(where: { $0.name == "github" }) {
            await knowledge.addPreset(preset)
        }
        objectWillChange.send()
    }

    /// Quits and reopens the app (macOS applies Screen Recording permission only to a fresh launch).
    func relaunch() {
        engine.stop()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"\(Bundle.main.bundlePath)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    func runInTerminal(_ command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        NSAppleScript(source: "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell")?.executeAndReturnError(nil)
    }
}
