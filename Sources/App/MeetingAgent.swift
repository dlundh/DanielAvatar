import AppKit
import AVFoundation
import CoreAudio

struct TranscriptLine: Identifiable, Equatable {
    enum Speaker: Equatable { case participants, avatar, owner, system }
    let id = UUID()
    let time = Date()
    let speaker: Speaker
    var text: String
}

/// Runs the avatar inside a live meeting: joins it, listens to the other participants, decides when
/// to speak, answers through Claude in the owner's voice and face, and takes the owner's live corrections.
@MainActor
final class MeetingAgent: ObservableObject {
    enum Phase: Equatable { case idle, preparing, joining, live, ending, ended }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var meeting: UpcomingMeeting?
    @Published private(set) var transcript: [TranscriptLine] = []
    @Published private(set) var monitorImage: CGImage?
    @Published private(set) var thinking = ""
    @Published private(set) var activity = ""
    @Published private(set) var brief = ""
    @Published private(set) var summary = ""
    @Published private(set) var drafts: [String] = []
    @Published private(set) var takenOver = false
    @Published var holdForApproval = false
    @Published var paused = false
    @Published private(set) var disclose = true
    @Published private(set) var warnings: [String] = []
    /// Why the avatar is (or isn't) speaking up right now, in plain words.
    @Published private(set) var turnStatus = "Listening. It speaks only when someone addresses you."
    /// A remark that used only your first name while someone else shares it, waiting for you to decide.
    @Published private(set) var ambiguousRemark: String?

    /// Reads the shared screen (boards, names) for context about whose turn it is.
    let watcher = ScreenWatcher()
    private var lastAvatarTurn = Date.distantPast
    private var platform: MeetingPlatform?
    private var muteTask: Task<Void, Never>?

    private unowned let app: AppModel
    private var claude: ClaudeSession?
    private let capture = MeetingCapture()
    private let passthrough = Passthrough()
    private var previousInput: AudioDeviceID?
    private var unsent: [String] = []
    private var ownerNotes: [String] = []
    private var answering: Task<Void, Never>?
    private var summaryFile: URL?

    init(app: AppModel) {
        self.app = app
        passthrough.avatar = app.avatar
    }

    var isActive: Bool { [.preparing, .joining, .live, .ending].contains(phase) }

    // MARK: lifecycle

    func join(_ m: UpcomingMeeting, disclose: Bool) async {
        guard !isActive else { return }
        meeting = m
        self.disclose = disclose
        transcript = []
        drafts = []
        brief = ""
        summary = ""
        warnings = []
        unsent = []
        ownerNotes = []
        takenOver = false
        phase = .preparing
        app.talk.stopSpeaking()
        if app.talk.handsFree { app.talk.toggleHandsFree() }
        log("Preparing for “\(m.title)”.")

        // 1. Claude session for this meeting.
        let settings = app.settings
        let s = ClaudeSession()
        s.onToolActivity = { [weak self] name in Task { @MainActor in self?.activity = AppModel.describeTool(name) } }
        do {
            try s.start(app.claudeOptions(model: settings.meetingModel,
                                          prompt: Persona.meetingPrompt(settings, meeting: m.context, knowledge: app.knowledgeSummary)))
            claude = s
        } catch {
            warn("Claude couldn't start: \(error.localizedDescription). The avatar will only listen.")
        }

        // 2. Audio routing: avatar voice → virtual microphone; meeting apps set to "Default" mic hear it.
        if let vmic = AudioDevices.find(settings.virtualMicName, output: true) ?? AudioDevices.find("BlackHole", output: true) {
            previousInput = AudioDevices.defaultInput
            if let inDev = AudioDevices.find(vmic.name, output: false) { AudioDevices.setDefaultInput(inDev.id) }
            app.pipeline.echoOut = nil   // meetings speak through the virtual microphone
            app.pipeline.primary.setDevice(vmic.id)
            app.pipeline.monitor.setDevice(nil)
            app.pipeline.monitorEnabled = settings.monitorLocally
        } else {
            warn("No virtual microphone found (install BlackHole in Setup). The avatar can't be heard in the call.")
            app.pipeline.primary.setDevice(nil)
        }
        if !VirtualCameraFeeder.isInstalled { warn("DanielAvatar Camera isn't installed, so the meeting will show your normal camera.") }
        app.avatar.setBadge(disclose ? "AI stand-in for \(settings.ownerName)" : nil)

        // 3. Brief (in the background; the avatar can join meanwhile).
        if let s = claude {
            Task { @MainActor in
                let text = try? await s.complete("""
                Before the meeting starts: look through the knowledge sources and connected tools for anything relevant to \
                "\(m.title)" and its participants. Reply with a short private brief for yourself (max 8 lines): context, likely topics, \
                open items, and facts you may need. This brief is NOT spoken.
                """)
                if let text, self.isActive { self.brief = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }

        // 3b. Turn awareness: who you are on screen, and which tickets are yours (to recognise your turn on a board).
        watcher.ownerNames = settings.ownerFullNames + [settings.ownerName]
        watcher.colleagueNames = settings.colleaguesWithMyName
        watcher.ownerTickets = []
        watcher.onFocusChange = { [weak self] focus, reading in self?.screenFocusChanged(focus, reading) }
        if let s = claude {
            Task { @MainActor in
                let text = (try? await s.complete("""
                Not spoken: list the keys of the Jira issues assigned to me that aren't done (current sprint first),                 comma-separated, keys only, nothing else. If you can't reach Jira, reply NONE.
                """)) ?? ""
                let keys = text.matches(of: /[A-Z][A-Z0-9]{1,9}-\d{1,6}/).map { String($0.output) }
                if !keys.isEmpty, self.isActive {
                    self.watcher.ownerTickets = Set(keys)
                    self.log("Knows your \(keys.count) open tickets, to recognise your turn on a shared board.")
                }
            }
        }

        // 4. Join.
        phase = .joining
        if let link = m.link {
            platform = link.platform
            await MeetingJoiner.join(link) { [weak self] msg in self?.log(msg) }
            await startCapture(link.platform)
            if settings.muteWhenNotSpeaking { ensureMuted(retries: 10) }
        } else {
            warn("This event has no Teams, Zoom or Meet link.")
        }
        phase = .live
        // Unmute only for as long as the avatar is actually speaking.
        app.pipeline.onSpeakingChanged = { [weak self] speaking in self?.speakingChanged(speaking) }
        app.listener.endpointSilence = 0.8
        app.listener.onUtterance = { [weak self] text in self?.heard(text) }
        app.listener.startExternal()

        if disclose, !settings.disclosureLine.isEmpty {
            try? await Task.sleep(for: .seconds(5))
            speak(settings.disclosureLine, record: true)
        }
    }

    private func startCapture(_ platform: MeetingPlatform) async {
        guard MeetingCapture.hasPermission() else {
            warn("Screen & audio recording permission is off, so the avatar can't hear the meeting. Allow it in Setup.")
            return
        }
        capture.onAudio = { [weak self] pcm in Task { @MainActor in self?.app.listener.feed(pcm) } }
        capture.onFrame = { [weak self] img in Task { @MainActor in self?.monitorImage = img; self?.watcher.consider(img) } }
        capture.onError = { [weak self] msg in Task { @MainActor in self?.warn("Capture stopped: \(msg)") } }
        for attempt in 0..<20 {
            do {
                let name = try await capture.start(bundleIDs: platform.bundleIDs)
                log("Listening to \(name).")
                return
            } catch {
                if attempt == 19 { warn("Couldn't capture the meeting app: \(error.localizedDescription)") }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func leave() async {
        guard isActive else { return }
        phase = .ending
        if let p = meeting?.link?.platform { MeetingJoiner.leave(p) }
        answering?.cancel()
        app.pipeline.silence()
        app.listener.stop()
        await capture.stop()
        if takenOver { passthrough.stop(); takenOver = false }
        restoreAudio()
        app.avatar.setBadge(nil)
        log("Left the meeting.")
        await summarize()
        claude?.stop()
        claude = nil
        phase = .ended
    }

    private func restoreAudio() {
        if let prev = previousInput { AudioDevices.setDefaultInput(prev) }
        previousInput = nil
        app.pipeline.monitorEnabled = false
        app.pipeline.primary.setDevice(nil)
    }

    private func summarize() async {
        guard let claude, let meeting, transcript.contains(where: { $0.speaker == .participants }) else { return }
        thinking = "Writing the meeting summary…"
        let text = (try? await claude.complete("""
        The meeting is over. Write a summary for \(app.settings.ownerName) in markdown: what was discussed, decisions, \
        action items (who / what / when), anything you said or promised on their behalf, and what they should follow up on.
        """)) ?? ""
        thinking = ""
        guard !text.isEmpty else { return }
        summary = text
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        let safe = meeting.title.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
        let url = Paths.meetings.appendingPathComponent("\(f.string(from: meeting.start)) \(safe).md")
        let full = "# \(meeting.title)\n\n\(text)\n\n## Transcript\n\n" + transcript.map { "**\(label($0.speaker))**: \($0.text)" }.joined(separator: "\n\n")
        try? full.write(to: url, atomically: true, encoding: .utf8)
        summaryFile = url
    }

    func openSummary() { if let summaryFile { NSWorkspace.shared.open(summaryFile) } }

    // MARK: listening and answering

    private func heard(_ text: String) {
        guard phase == .live else { return }
        transcript.append(TranscriptLine(speaker: .participants, text: text))
        unsent.append(text)
        // Someone started talking over the avatar: let them have the floor.
        if app.pipeline.isSpeaking, text.split(separator: " ").count >= 4 { app.pipeline.silence() }
        guard !takenOver, !paused, answering == nil else { return }
        answering = Task { @MainActor in
            await self.considerReply(to: text)
            self.answering = nil
        }
    }

    private func considerReply(to latest: String) async {
        let s = app.settings
        guard let claude else { return }
        if !ownerNotes.isEmpty { await answer(with: claude, instruction: nil); return }

        // 1. How (if at all) the remark names you.
        let addressing = Addressing.analyze(latest, firstName: s.ownerFirstName, fullNames: s.ownerFullNames)
        let shared = !s.colleaguesWithMyName.isEmpty || sharesFirstNameWithAttendee
        let screenSaysMe = watcher.ownerFocused(within: 25)
        let screenSaysOther = watcher.otherFocused(within: 25)
        let handsOver = Addressing.handsOverTurn(latest) || latest.contains("?")
        let followUp = Date().timeIntervalSince(lastAvatarTurn) < 40 && latest.contains("?")
        // "Thanks, Daniel" after your update isn't a question to answer.
        let justThanks = !latest.contains("?") && latest.lowercased().range(of: #"^\W*(ok(ay)?|great|perfect|cool|awesome|nice|good|got it|sounds good)?\W*(thanks?|thank you|cheers|appreciate it)\b"#, options: .regularExpression) != nil
        if justThanks, addressing != .byFullName || latest.split(separator: " ").count <= 5 {
            turnStatus = "Just a thank-you: staying quiet."
            return
        }

        // 2. Decide. Silence is the default: it only speaks when it's clearly being spoken to.
        var respond = false
        var standup = false
        switch addressing {
        case .byFullName:
            respond = true
            turnStatus = "Addressed by name: answering."
        case .byFirstName:
            if !shared {
                respond = true
                turnStatus = "Addressed by name: answering."
            } else if screenSaysMe {
                respond = true
                standup = s.standupMode && watcher.reading.boardLike
                turnStatus = "“\(s.ownerFirstName)” plus the shared board showing your tickets: it's your turn."
            } else if screenSaysOther {
                turnStatus = "Heard “\(s.ownerFirstName)”, but the screen shows the other \(s.ownerFirstName)'s tickets: staying quiet."
            } else {
                ambiguousRemark = latest
                turnStatus = "Heard “\(s.ownerFirstName)” but it isn't clear it's you: waiting for you (Answer in the console)."
                log("Someone said “\(s.ownerFirstName)” — not sure it's you, so staying quiet. Press Answer if it is.")
            }
        case .notNamed:
            if s.standupMode, screenSaysMe, handsOver, Date().timeIntervalSince(lastAvatarTurn) > 30 {
                respond = true
                standup = true
                turnStatus = "The board turned to your tickets and the floor was handed over: giving your update."
            } else if followUp {
                respond = true
                turnStatus = "A follow-up question to what you just said: answering."
            } else if s.respondPolicy != .addressed, !screenSaysOther,
                      let d = s.useFastBrain ? await FastBrain.decide(owner: s.ownerName, policy: s.respondPolicy, recent: recentTranscript, latest: latest) : nil {
                respond = d.shouldRespond
                if respond { turnStatus = "Joining the conversation (your “speak up” setting)." }
            }
        }
        guard respond else { return }
        ambiguousRemark = nil
        lastAvatarTurn = Date()
        await answer(with: claude, instruction: standup ? standupInstruction : nil)
    }

    /// You confirmed that an ambiguous "Daniel" was meant for you.
    func answerAmbiguous() {
        guard ambiguousRemark != nil, let claude, answering == nil else { return }
        ambiguousRemark = nil
        lastAvatarTurn = Date()
        turnStatus = "You confirmed it was you: answering."
        answering = Task { @MainActor in
            await self.answer(with: claude, instruction: self.watcher.ownerFocused(within: 60) && self.app.settings.standupMode ? self.standupInstruction : nil)
            self.answering = nil
        }
    }

    func dismissAmbiguous() { ambiguousRemark = nil; turnStatus = "Listening. It speaks only when someone addresses you." }

    private var recentTranscript: String { transcript.suffix(12).map { "\(label($0.speaker)): \($0.text)" }.joined(separator: "\n") }

    /// True if another meeting attendee has the owner's first name.
    private var sharesFirstNameWithAttendee: Bool {
        let first = app.settings.ownerFirstName.lowercased()
        let mine = Set(app.settings.ownerFullNames.map { $0.lowercased() })
        return (meeting?.attendees ?? []).filter { a in
            let l = a.lowercased()
            return (l.hasPrefix(first + " ") || l.hasPrefix(first + ".") || l.hasPrefix(first + "@")) && !mine.contains(where: { l.contains($0) })
        }.count >= 1
    }

    private var standupInstruction: String {
        let r = watcher.reading
        let tickets = r.ownerKeys.isEmpty ? "" : " The shared board is showing your tickets: \(r.ownerKeys.joined(separator: ", "))."
        return """
        It's your turn in the stand-up.\(tickets) Give a short spoken update (about 20–40 seconds): what moved since last time,         what's next, and any blockers, using the tickets and what you know. Then stop and hand back ("That's it from me.").
        """
    }

    private func screenFocusChanged(_ focus: ScreenWatcher.Focus, _ r: ScreenWatcher.Reading) {
        guard phase == .live else { return }
        switch focus {
        case .owner: log("Screen: \(r.summary)")
        case .someoneElse: log("Screen: \(r.summary)")
        case .none: break
        }
    }

    // MARK: microphone

    private func ensureMuted(retries: Int) {
        guard let platform else { return }
        Task { @MainActor in
            for _ in 0..<retries {
                if MeetingJoiner.setMuted(true, platform: platform) {
                    self.log("Your meeting mic is muted until the avatar speaks.")
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
            self.warn("Couldn't find the meeting's mute button; the virtual mic stays silent when the avatar isn't talking.")
        }
    }

    private func speakingChanged(_ speaking: Bool) {
        guard app.settings.muteWhenNotSpeaking, let platform, !takenOver else { return }
        muteTask?.cancel()
        if speaking {
            MeetingJoiner.setMuted(false, platform: platform)
        } else {
            // Stay unmuted through short pauses between sentences.
            muteTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled, !self.app.pipeline.isSpeaking else { return }
                MeetingJoiner.setMuted(true, platform: platform)
            }
        }
    }

    private func answer(with claude: ClaudeSession, instruction: String?) async {
        var prompt = "Transcript since your last turn:\n" + unsent.map { "PARTICIPANT: \($0)" }.joined(separator: "\n")
        unsent.removeAll()
        if !ownerNotes.isEmpty {
            prompt += "\n\n" + ownerNotes.map { "OWNER NOTE: \($0)" }.joined(separator: "\n")
            ownerNotes.removeAll()
        }
        if let instruction { prompt += "\n\n\(instruction)" }
        let hints = await app.knowledge.context(for: transcript.suffix(3).map(\.text).joined(separator: " "))
        if !hints.isEmpty { prompt += "\n\n<knowledge_hints>\n\(hints)\n</knowledge_hints>" }

        thinking = "Thinking…"
        var full = ""
        var splitter = SentenceSplitter()
        var silent = false
        do {
            for try await piece in claude.ask(prompt) {
                if Task.isCancelled { break }
                full += piece
                thinking = full
                if full.trimmingCharacters(in: .whitespaces).hasPrefix("[SILENT") { silent = true; continue }
                if silent || holdForApproval { continue }
                for sentence in splitter.push(piece) { app.pipeline.say(sentence) }
            }
            if !silent, !holdForApproval, !Task.isCancelled, let rest = splitter.flush() { app.pipeline.say(rest) }
        } catch {
            warn("Claude: \(error.localizedDescription)")
        }
        thinking = ""
        activity = ""
        let said = full.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !silent, !said.isEmpty, !said.hasPrefix("[SILENT") else { return }
        if holdForApproval { drafts.append(said) } else { transcript.append(TranscriptLine(speaker: .avatar, text: BodyLanguage.stripForDisplay(said))) }
    }

    // MARK: owner controls

    /// A private note the avatar takes into account on its next turn.
    func addNote(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        // "look at the camera", "nod" etc. from the console move the avatar right away.
        let moves = app.avatar.isLive ? BodyLanguage.directRequest(in: t) : []
        if !moves.isEmpty {
            app.engine.liveGesture(moves)
            transcript.append(TranscriptLine(speaker: .owner, text: "Moved: \(moves.joined(separator: ", "))"))
            if t.split(separator: " ").count <= 6 { return }
        }
        ownerNotes.append(t)
        transcript.append(TranscriptLine(speaker: .owner, text: "Note: \(t)"))
    }

    /// Stops the avatar mid-sentence and has it correct itself using the owner's note.
    func correct(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let claude else { return }
        app.pipeline.silence()
        claude.interrupt()
        answering?.cancel()
        transcript.append(TranscriptLine(speaker: .owner, text: "Correction: \(t)"))
        ownerNotes.append("CORRECTION — \(t)")
        answering = Task { @MainActor in
            await self.answer(with: claude, instruction: "Briefly and naturally correct or adjust what you just said, based on the owner's correction. One or two spoken sentences.")
            self.answering = nil
        }
    }

    /// Says the owner's words exactly, right now.
    func sayVerbatim(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        app.pipeline.silence()
        claude?.interrupt()
        answering?.cancel()
        answering = nil
        speak(t, record: true)
    }

    func approveDraft(_ index: Int, edited: String? = nil) {
        guard drafts.indices.contains(index) else { return }
        let text = edited ?? drafts[index]
        drafts.remove(at: index)
        speak(text, record: true)
    }

    func discardDraft(_ index: Int) { if drafts.indices.contains(index) { drafts.remove(at: index) } }

    func stopTalking() {
        app.pipeline.silence()
        claude?.interrupt()
        answering?.cancel()
        answering = nil
        thinking = ""
    }

    /// Owner steps in: real camera and mic go through the virtual devices; the avatar goes quiet but keeps listening.
    func takeOver() {
        stopTalking()
        takenOver = true
        app.avatar.setBadge(nil)
        let out = app.pipeline.primary
        passthrough.start(realMic: previousInput) { buffer in out.enqueue(buffer) }
        if let platform { MeetingJoiner.setMuted(false, platform: platform) }
        log("You took over. The avatar is listening only.")
    }

    func handBack() {
        passthrough.stop()
        takenOver = false
        if app.settings.muteWhenNotSpeaking, let platform { MeetingJoiner.setMuted(true, platform: platform) }
        if disclose { app.avatar.setBadge("AI stand-in for \(app.settings.ownerName)") }
        log("Handed back to the avatar.")
    }

    private func speak(_ text: String, record: Bool) {
        var splitter = SentenceSplitter()
        for s in splitter.push(text + " ") { app.pipeline.say(s) }
        if let rest = splitter.flush() { app.pipeline.say(rest) }
        if record { transcript.append(TranscriptLine(speaker: .avatar, text: text)) }
    }

    private func log(_ s: String) { transcript.append(TranscriptLine(speaker: .system, text: s)) }
    private func warn(_ s: String) { warnings.append(s); log("⚠️ \(s)") }

    func label(_ s: TranscriptLine.Speaker) -> String {
        switch s {
        case .participants: return "Participants"
        case .avatar: return "Avatar"
        case .owner: return app.settings.ownerName
        case .system: return "Status"
        }
    }
}
