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
    /// Someone asked to see the work; waiting for the owner to approve (unless auto-approve is on).
    struct ShareRequest: Equatable { var taskID: UUID; var title: String; var asked: String; var at = Date() }
    @Published private(set) var shareRequest: ShareRequest?
    /// Owner's override from the console: true = treat as one-on-one, false = group, nil = work it out from the screen.
    @Published var oneOnOneOverride: Bool?
    /// Just you (the avatar) and one other person: it replies without waiting for your name.
    var isOneOnOne: Bool {
        if isCallSession { return true }   // a direct call from you is always just the two of you
        if let o = oneOnOneOverride { return o }
        return app.settings.replyFreelyOneOnOne && !watcher.inLobby && watcher.othersInCall == 1
    }
    /// Why the avatar is (or isn't) speaking up right now, in plain words.
    @Published private(set) var turnStatus = "Listening. It speaks only when someone addresses you."
    /// A remark that used only your first name while someone else shares it, waiting for you to decide.
    @Published private(set) var ambiguousRemark: String?

    /// Reads the shared screen (boards, names) for context about whose turn it is.
    let watcher = ScreenWatcher()
    /// Notes the avatar takes as the meeting goes (on-device), shown in the console and kept in the history.
    @Published private(set) var liveNotes: [String] = []
    private var notedUpTo = 0
    private var lastNoteAt = Date()
    private var startedAt = Date()
    /// Whether the invite and lookups made the meeting's purpose clear; if not, it asks politely once.
    private var purposeKnown = true
    private var askedForContext = false
    private var lastHeardAt = Date()
    private var openQuestionTask: Task<Void, Never>?
    private var startedTasks: [String] = []
    private var lastAvatarTurn = Date.distantPast
    private var platform: MeetingPlatform?
    private var muteTask: Task<Void, Never>?

    private unowned let app: AppModel
    private var claude: ClaudeSession?
    private let capture = MeetingCapture()
    private let passthrough = Passthrough()
    private var previousInput: AudioDeviceID?
    /// False once the meeting's mic button proved unreachable; the avatar then relies on you leaving the meeting unmuted.
    private var muteControl = true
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

    /// Joins a meeting. With `alreadyOpen`, the meeting is already running in that app on this Mac (you started it):
    /// nothing is opened or clicked, the avatar just takes over the call.
    func join(_ m: UpcomingMeeting, disclose: Bool, alreadyOpen: MeetingPlatform? = nil) async {
        guard !isActive else { return }
        liveNotes = []
        notedUpTo = 0
        lastNoteAt = Date()
        startedAt = Date()
        purposeKnown = true
        askedForContext = false
        startedTasks = []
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
        muteControl = true
        windowMissingSince = nil
        someoneWasHere = false
        aloneSince = nil
        app.talk.stopSpeaking()
        if app.talk.handsFree { app.talk.toggleHandsFree() }
        log("Preparing for “\(m.title)”.")

        // 1. Claude session for this meeting.
        let settings = app.settings
        let s = ClaudeSession()
        s.onToolActivity = { [weak self] name in Task { @MainActor in self?.activity = AppModel.describeTool(name) } }
        do {
            try s.start(app.claudeOptions(model: settings.meetingModel,
                                          prompt: isCallSession
                                            ? Persona.callPrompt(settings, knowledge: app.knowledgeSummary + "\n\n" + app.memory.promptSection(for: .everywhere, owner: settings.ownerName))
                                            : Persona.meetingPrompt(settings, meeting: m.context, knowledge: app.knowledgeSummary + "\n\n" + app.memory.promptSection(for: .meetings, owner: settings.ownerName))))
            claude = s
        } catch {
            warn("Claude couldn't start: \(error.localizedDescription). The avatar will only listen.")
        }

        // 2. Audio routing: avatar voice → virtual microphone; meeting apps set to "Default" mic hear it.
        if let vmic = AudioDevices.find(settings.virtualMicName, output: true) ?? AudioDevices.find("BlackHole", output: true) {
            previousInput = AudioDevices.defaultInput
            AudioDevices.rememberMicBeforeMeeting(previousInput!)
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

        // 3. Brief (in the background; the avatar can join meanwhile): everything the invite and your sources say.
        if let s = claude {
            Task { @MainActor in
                let text = try? await s.complete("""
                Before the meeting (nothing here is spoken): read the invite above — title "\(m.title)", description, participants — \
                and look through the knowledge sources and connected tools (tickets, docs, recent work) for anything related. \
                Write a short private brief for yourself (max 10 lines): what this meeting is most likely about, agenda, who's who, \
                open items and facts you may need, and what \(settings.ownerName) could contribute. \
                End with exactly one line: PURPOSE: CLEAR or PURPOSE: UNCLEAR (unclear when there's no description and nothing related).
                """)
                guard let text, self.isActive else { return }
                self.purposeKnown = !text.contains("PURPOSE: UNCLEAR")
                self.brief = text.replacingOccurrences(of: #"\n?PURPOSE: (UN)?CLEAR\s*$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 3b. Turn awareness: who you are on screen, and which tickets are yours (to recognise your turn on a board).
        watcher.ownerNames = settings.ownerFullNames + [settings.ownerName]
        watcher.colleagueNames = settings.colleaguesWithMyName
        watcher.selfName = settings.ownerName
        watcher.firstName = settings.ownerFirstName
        oneOnOneOverride = nil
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
        if let p = alreadyOpen {
            platform = p
            log("Taking over the \(p.label) meeting that's already open.")
            await startCapture(p)
            if settings.muteWhenNotSpeaking { ensureMuted(retries: 3) }
        } else if let link = m.link {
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
        } else if settings.greetOnJoin {
            greetWhenSomeoneIsThere()
        }
        startBackgroundWork()
    }

    /// A short hello once someone else is in the call and there's a pause (never over someone talking).
    private func greetWhenSomeoneIsThere() {
        Task { @MainActor in
            let joined = Date()
            while self.phase == .live, Date().timeIntervalSince(joined) < 600 {
                try? await Task.sleep(for: .seconds(1))
                // Someone is really there: in the meeting (not the lobby) and either heard, or on screen for 5 s.
                let heardSomeone = self.transcript.contains { $0.speaker == .participants }
                let seenSomeone = (self.watcher.othersInCall ?? 0) >= 1 && Date().timeIntervalSince(self.watcher.othersSince) > 5
                // A call from you is connected the moment it's answered: no need to wait to see you.
                let someone = self.isCallSession || (!self.watcher.inLobby && (seenSomeone || (heardSomeone && (self.watcher.othersInCall ?? 0) >= 1)))
                let quiet = Date().timeIntervalSince(self.lastHeardAt) > 1.5
                guard someone, quiet, Date().timeIntervalSince(joined) > 3, !self.takenOver, !self.paused,
                      !self.app.pipeline.isSpeaking, self.answering == nil else { continue }
                let line = self.isCallSession ? "Hey \(self.app.settings.ownerFirstName)! What's up?"
                    : self.isOneOnOne ? "Hey! Good to see you." : "Hi everyone!"
                self.lastAvatarTurn = Date()
                // Open the mic first and give the meeting app a moment, so the whole hello is heard.
                self.openMic()
                try? await Task.sleep(for: .seconds(1.2))
                guard self.phase == .live, !self.app.pipeline.isSpeaking, self.answering == nil else { return }
                self.speak(line, record: true)
                return
            }
        }
    }

    /// Note-taking, and (once, politely, at a pause) asking what the meeting is about when that isn't clear.
    private func startBackgroundWork() {
        Task { @MainActor in
            while self.phase == .live {
                try? await Task.sleep(for: .seconds(5))
                guard self.phase == .live else { break }
                if self.meetingWindowGone() {
                    self.log("The meeting ended in \(self.platform?.label ?? "the meeting app").")
                    await self.leave(pressLeave: false)
                    break
                }
                if self.everyoneElseLeft() {
                    self.log("Everyone else has left, so the avatar is leaving too.")
                    await self.leave(hangUp: true)
                    break
                }
                await self.takeNotesIfDue()
                self.askForContextIfNeeded()
                self.announceIfQuiet()
            }
        }
    }

    /// Other people were here and now nobody is (the screen shows only the avatar, or "You're the only one here")
    /// for 90 seconds: don't sit in an empty call. Never before anyone has joined — that's just waiting.
    private var someoneWasHere = false
    private var aloneSince: Date?
    private func everyoneElseLeft() -> Bool {
        guard phase == .live, !takenOver, !watcher.inLobby, let others = watcher.othersInCall else { aloneSince = nil; return false }
        if others >= 1 { someoneWasHere = true; aloneSince = nil; return false }
        guard someoneWasHere else { return false }
        if aloneSince == nil { aloneSince = Date(); return false }
        return Date().timeIntervalSince(aloneSince!) >= 90
    }

    /// You left (or the meeting ended) in the meeting app itself: its meeting window has been gone for a few seconds.
    private var windowMissingSince: Date?
    /// A Teams call (not a meeting): it lives in the Chat window, so it's over when Teams stops using audio.
    var isCallSession = false
    private func meetingWindowGone() -> Bool {
        guard phase == .live else { return false }
        if isCallSession {
            if AudioDevices.appIsCapturing(bundlePrefix: "com.microsoft.teams") { windowMissingSince = nil; return false }
            if windowMissingSince == nil { windowMissingSince = Date(); return false }
            return Date().timeIntervalSince(windowMissingSince!) >= 5
        }
        // Teams keeps the window after you leave, showing "You left the meeting / Rejoin": read that too.
        let over = watcher.callEnded || (platform == .teams && AppModel.openMeetingWindowTitle(.teams, onScreenOnly: false) == nil)
        if !over { windowMissingSince = nil; return false }
        if windowMissingSince == nil { windowMissingSince = Date(); return false }
        return Date().timeIntervalSince(windowMissingSince!) >= 6
    }

    private func takeNotesIfDue(force: Bool = false) async {
        let heard = transcript.enumerated().filter { $0.offset >= notedUpTo && $0.element.speaker != .system }
        guard !heard.isEmpty, force || heard.count >= 8 || (Date().timeIntervalSince(lastNoteAt) > 120 && heard.count >= 2) else { return }
        notedUpTo = transcript.count
        lastNoteAt = Date()
        let chunk = heard.map { "\(label($0.element.speaker)): \($0.element.text)" }.joined(separator: "\n")
        let note = await FastBrain.quickSummary(chunk, instruction: """
        You take concise meeting notes for \(app.settings.ownerName). Summarize this part of the conversation in 1-3 short bullet points \
        (facts, decisions, questions, who will do what). No preamble; start each bullet with "- ".
        """)
        let lines = (note ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-•* ").union(.whitespaces)) }.filter { !$0.isEmpty }
        if lines.isEmpty, note == nil { liveNotes.append(String(chunk.prefix(240))) } else { liveNotes += lines }
    }

    /// A task finished during the meeting: mention it at the next pause (never over someone).
    private var pendingAnnouncements: [String] = []

    func taskFinished(_ t: WorkTasks.Item) {
        guard phase == .live else { return }
        let first = t.result.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? ""
        pendingAnnouncements.append("Quick update on \(t.title): \(first.prefix(160)).\(t.branch.map { " It's on branch \($0) for \(app.settings.ownerFirstName) to review." } ?? "")")
    }

    private func announceIfQuiet() {
        guard !pendingAnnouncements.isEmpty, !takenOver, !paused, answering == nil, !app.pipeline.isSpeaking,
              Date().timeIntervalSince(lastHeardAt) > 4 else { return }
        speak(pendingAnnouncements.removeFirst(), record: true)
    }

    private func askForContextIfNeeded() {
        guard !purposeKnown, !askedForContext, !takenOver, !paused, answering == nil, !app.pipeline.isSpeaking,
              Date().timeIntervalSince(startedAt) > 20, Date().timeIntervalSince(startedAt) < 240,
              Date().timeIntervalSince(lastHeardAt) > 5 else { return }
        askedForContext = true
        speak("Before we get going, could someone give me a quick one-line overview of what we're covering today? I'm taking notes for \(app.settings.ownerFirstName).", record: true)
    }

    private func startCapture(_ platform: MeetingPlatform) async {
        guard MeetingCapture.hasPermission() else {
            warn("Screen & audio recording permission is off, so the avatar can't hear the meeting. Allow it in Setup.")
            return
        }
        capture.onAudio = { [weak self] pcm in Task { @MainActor in self?.app.listener.feed(pcm); self?.reactor.feed(pcm) } }
        reactor.canReact = { [weak self] in
            guard let self else { return false }
            return self.phase == .live && !self.takenOver && !self.app.pipeline.isSpeaking && self.answering == nil && self.app.avatar.isLive
        }
        reactor.react = { [weak self] in self?.app.engine.liveReact("ack") }
        // Smile back when the person talking smiles (only while listening, and not too often).
        watcher.onSpeakerSmile = { [weak self] in
            guard let self, self.phase == .live, !self.takenOver, !self.app.pipeline.isSpeaking, self.app.avatar.isLive,
                  Date().timeIntervalSince(self.lastMirroredSmile) > 20 else { return }
            self.lastMirroredSmile = Date()
            self.app.engine.liveGesture(["smile"])
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.5))
                if !self.app.pipeline.isSpeaking { self.app.engine.liveGesture(["serious"]) }
            }
        }
        capture.onFrame = { [weak self] img in Task { @MainActor in self?.monitorImage = img; self?.watcher.consider(img) } }
        capture.onError = { [weak self] msg in Task { @MainActor in self?.warn("Capture stopped: \(msg)") } }
        for attempt in 0..<20 {
            do {
                let name = try await capture.start(bundleIDs: platform.bundleIDs, titleHint: meeting?.title == "Ad-hoc meeting" ? "" : (meeting?.title ?? ""))
                log("Listening to \(name).")
                return
            } catch {
                if attempt == 19 { warn("Couldn't capture the meeting app: \(error.localizedDescription)") }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// `pressLeave: false` — the avatar steps out but you stay in the call (you switched back to your camera).
    /// `hangUp` — also leave the call in the meeting app even if the avatar didn't open it (an empty call).
    func leave(pressLeave: Bool = true, hangUp: Bool = false) async {
        guard isActive else { return }
        phase = .ending
        if hangUp, let p = platform ?? meeting?.link?.platform { MeetingJoiner.leave(p) }
        else if pressLeave, let p = meeting?.link?.platform { MeetingJoiner.leave(p) }
        answering?.cancel()
        app.pipeline.silence()
        app.listener.stop()
        await capture.stop()
        if takenOver { passthrough.stop(); takenOver = false }
        app.workShare.stop()
        shareRequest = nil
        shareTimeout?.cancel()
        restoreAudio()
        app.avatar.setBadge(nil)
        log("Left the meeting.")
        await summarize()
        claude?.stop()
        claude = nil
        activity = ""
        thinking = ""
        isCallSession = false
        app.leftMeetingWindow = AppModel.openMeetingWindowTitle()
        phase = .ended
    }

    /// Called when the app quits mid-meeting, so the Mac doesn't keep the virtual mic as its microphone.
    func restoreAudioOnQuit() { if isActive { restoreAudio() } }

    private func restoreAudio() {
        if let prev = previousInput { AudioDevices.setDefaultInput(prev) }
        previousInput = nil
        AudioDevices.forgetMicBeforeMeeting()
        app.pipeline.monitorEnabled = false
        app.pipeline.primary.setDevice(nil)
    }

    private func summarize() async {
        guard let meeting else { return }
        await takeNotesIfDue(force: true)
        var record = MeetingRecord(id: meeting.id, title: meeting.title, start: startedAt, end: Date(), attendees: meeting.attendees,
                                   invite: meeting.notes, brief: brief, notes: liveNotes,
                                   transcript: transcript.map { .init(time: $0.time, speaker: label($0.speaker), text: $0.text) })
        record.tasks = startedTasks
        record.saidForYou = transcript.filter { $0.speaker == .avatar }.map(\.text)
        if let claude, transcript.contains(where: { $0.speaker == .participants }) {
            thinking = "Writing the meeting summary…"
            let text = (try? await claude.complete("""
            The meeting is over. For \(app.settings.ownerName), who may not have attended, reply with JSON only (no markdown fence):
            {"executive_summary": "3-5 sentences", "highlights": ["…"], "decisions": ["…"], "action_items": ["who: what (when)"], \
            "open_questions": ["…"], "said_for_owner": ["what you said or promised on their behalf"]}
            """)) ?? ""
            thinking = ""
            if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"),
               let obj = (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? [String: Any] {
                record.executiveSummary = obj["executive_summary"] as? String ?? ""
                record.highlights = obj["highlights"] as? [String] ?? []
                record.decisions = obj["decisions"] as? [String] ?? []
                record.actionItems = obj["action_items"] as? [String] ?? []
                record.openQuestions = obj["open_questions"] as? [String] ?? []
                if let said = obj["said_for_owner"] as? [String], !said.isEmpty { record.saidForYou = said }
            } else if !text.isEmpty {
                record.executiveSummary = text
            }
        }
        summary = record.executiveSummary.isEmpty ? liveNotes.joined(separator: "\n") : record.executiveSummary
        app.history.save(record)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        let safe = meeting.title.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
        let url = Paths.meetings.appendingPathComponent("\(f.string(from: meeting.start)) \(safe).md")
        try? MeetingHistory.markdown(record).write(to: url, atomically: true, encoding: .utf8)
        summaryFile = url
    }

    func openSummary() { if let summaryFile { NSWorkspace.shared.open(summaryFile) } }

    // MARK: listening and answering

    private func heard(_ text: String) {
        guard phase == .live else { return }
        transcript.append(TranscriptLine(speaker: .participants, text: text))
        unsent.append(text)
        lastHeardAt = Date()
        // A question was asked: a small, interested tilt while it's considered.
        if text.hasSuffix("?"), !app.pipeline.isSpeaking, app.avatar.isLive, !takenOver { app.engine.liveGesture(["attentive"]) }
        openQuestionTask?.cancel()   // someone spoke: any pending open question has been picked up (or moved on)
        if askedForContext, !purposeKnown, text.split(separator: " ").count >= 6 { purposeKnown = true }
        // Someone started talking over the avatar: let them have the floor.
        if app.pipeline.isSpeaking, text.split(separator: " ").count >= 4 { app.pipeline.silence() }
        guard !takenOver, !paused else { return }
        if answering != nil {
            // Still working out the last reply and nothing said yet: start over with everything heard so far,
            // so a slow lookup never swallows what came after it.
            if !app.pipeline.isSpeaking, Date().timeIntervalSince(answerStartedAt) > 3, spokenThisTurn == false {
                claude?.interrupt()
                answering?.cancel()
                answering = nil
            } else {
                return   // it'll pick this up when the current reply finishes (see replyToWhatCameAfter)
            }
        }
        answering = Task { @MainActor in
            await self.considerReply(to: text)
            self.answering = nil
            self.replyToWhatCameAfter()
        }
    }

    /// Remarks that arrived while the avatar was answering: consider the latest once it's done.
    private func replyToWhatCameAfter() {
        guard phase == .live, !unsent.isEmpty, let latest = unsent.last, Date().timeIntervalSince(lastHeardAt) < 15,
              !takenOver, !paused, answering == nil else { return }
        answering = Task { @MainActor in
            await self.considerReply(to: latest)
            self.answering = nil
        }
    }
    private var answerStartedAt = Date.distantPast
    private var spokenThisTurn = false
    private let reactor = ListeningReactor()
    private var lastMirroredSmile = Date.distantPast
    private var silentTurn = false

    /// "Hey", "hello", "how's it going", "can you hear me", "say something"…
    static func isSmallTalk(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // Anything about a ticket, a number or a real question isn't small talk, however short.
        if t.range(of: #"\d|[a-z]{2,9}-\d"#, options: .regularExpression) != nil { return false }
        if t.range(of: #"^(so |and |ok |okay )?(what|why|when|where|who|which|whose)\b"#, options: .regularExpression) != nil { return false }
        if t.split(separator: " ").count <= 3 { return true }
        return t.range(of: #"^(hey|hi|hello|good (morning|afternoon|evening)|how('s| is| are)|what's up|can you hear|are you there|say something|testing|thanks|thank you|nice|cool|great)\b"#,
                       options: .regularExpression) != nil
    }

    private func considerReply(to latest: String) async {
        let s = app.settings
        guard let claude else { return }
        if !ownerNotes.isEmpty { await answer(with: claude, instruction: nil); return }

        // 1. How (if at all) the remark names you.
        let addressing = Addressing.analyze(latest, firstName: s.ownerFirstName, fullNames: s.ownerFullNames)
        // Someone else with your first name is in this meeting (invite list, a name on screen, or named in Setup).
        let shared = sharesFirstNameWithAttendee || watcher.namesakeInCall != nil
            || (!s.colleaguesWithMyName.isEmpty && (watcher.othersInCall ?? 2) > 1)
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

        // 2. One-on-one: with only one other person there, everything they say is to you — no name needed.
        if isOneOnOne {
            ambiguousRemark = nil
            openQuestionTask?.cancel()
            turnStatus = isCallSession ? "Call with you: talking freely." : "One-on-one call: replying without waiting for your name."
            lastAvatarTurn = Date()
            if isCallSession { await answer(with: claude, instruction: nil); return }
            await answer(with: claude, instruction: """
            This is a one-on-one call: only one other person is here, so they're talking to you. Reply naturally. \
            If the remark doesn't call for a reply (a filler like "mm-hm", or they're clearly still mid-thought), reply [SILENT].
            """)
            return
        }

        // 3. Group call. Silence is the default: it only speaks when it's clearly being spoken to.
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
                turnStatus = "Heard “\(s.ownerFirstName)”, but there's more than one \(s.ownerFirstName) here: waiting for your full name, “\(s.ownerFullNames.last ?? s.ownerName)”, or your tickets on screen (or press Answer)."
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
            } else if s.respondPolicy == .smart, latest.contains("?") || Addressing.isQuestion(latest), !addressesSomeoneElse(latest) {
                // An open question to the group: give others the first chance; answer only if nobody does
                // and only if it actually knows (Claude replies [SILENT] otherwise).
                turnStatus = "An open question: waiting a moment to see if someone else answers."
                openQuestionTask?.cancel()
                openQuestionTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3.5))
                    guard !Task.isCancelled, self.phase == .live, !self.takenOver, !self.paused, self.answering == nil,
                          !self.app.pipeline.isSpeaking else { return }
                    self.turnStatus = "Nobody picked up the open question: answering if it knows."
                    self.lastAvatarTurn = Date()
                    self.answering = Task { @MainActor in
                        await self.answer(with: claude, instruction: """
                        The last remark is an open question to the group and nobody has answered it. Answer briefly only if you're confident \
                        and it genuinely helps (from the brief, the knowledge sources or what was said); otherwise reply [SILENT].
                        """)
                        self.answering = nil
                    }
                }
                return
            } else if s.respondPolicy != .addressed, s.respondPolicy != .smart, !screenSaysOther,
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

    /// True if the remark is directed at another participant by name ("Sarah, what do you think?").
    private func addressesSomeoneElse(_ text: String) -> Bool {
        let first = app.settings.ownerFirstName.lowercased()
        let names = (meeting?.attendees ?? []).compactMap { a -> String? in
            let n = a.split(separator: "@").first.map(String.init) ?? a
            let f = n.split(whereSeparator: { $0 == " " || $0 == "." }).first.map { String($0).lowercased() }
            return f.flatMap { $0.count >= 3 && $0 != first ? $0 : nil }
        }
        let lower = " " + text.lowercased() + " "
        return names.contains { lower.contains(" \($0)") }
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
        // On a call with you, the virtual mic only ever carries the avatar's voice: leave it open the whole time
        // instead of toggling the (often differently labelled) call-window mic button.
        if isCallSession {
            muteControl = false
            MeetingJoiner.setMuted(false, platform: platform)
            log("Call with you: the mic stays open.")
            return
        }
        Task { @MainActor in
            for _ in 0..<retries {
                if MeetingJoiner.setMuted(true, platform: platform) {
                    self.log("Your meeting mic is muted until the avatar speaks.")
                    return
                }
                try? await Task.sleep(for: .seconds(3))
            }
            self.muteControl = false
            if !MeetingJoiner.hasAccessibility {
                self.warn("DanielAvatar doesn't have Accessibility permission, so it can't unmute itself. Unmute the meeting yourself (Setup → Accessibility to fix) — its mic carries silence until the avatar speaks.")
            } else {
                MeetingJoiner.dumpButtons(platform)
                self.warn("Couldn't find the meeting's mic button, so the avatar can't unmute itself. Unmute the meeting yourself — its mic carries silence until the avatar speaks.")
            }
        }
    }

    private func speakingChanged(_ speaking: Bool) {
        guard app.settings.muteWhenNotSpeaking, muteControl, let platform, !takenOver else { return }
        muteTask?.cancel()
        if speaking {
            if !MeetingJoiner.setMuted(false, platform: platform) {
                warn("The avatar is speaking but couldn't unmute the meeting. Unmute it yourself so people can hear it.")
            }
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
        let who = isCallSession ? app.settings.ownerFirstName.uppercased() : "PARTICIPANT"
        var prompt = (isCallSession ? "\(app.settings.ownerFirstName) said:\n" : "Transcript since your last turn:\n") + unsent.map { "\(who): \($0)" }.joined(separator: "\n")
        unsent.removeAll()
        if !ownerNotes.isEmpty {
            prompt += "\n\n" + ownerNotes.map { "OWNER NOTE: \($0)" }.joined(separator: "\n")
            ownerNotes.removeAll()
        }
        if let instruction { prompt += "\n\n\(instruction)" }
        let work = app.tasks.progressBrief
        if !work.isEmpty {
            prompt += "\n\n(Private — work you're doing for \(app.settings.ownerName); explain it when asked, plainly and briefly:\n\(work))"
        }
        if app.workShare.isSharing {
            prompt += "\n\n(You're currently showing the work view of “\(app.workShare.taskTitle)” — \(app.workShare.showing). Talk people through it if asked; add [STOP-SHARE] on its own last line if they want it stopped.)"
        } else if let req = shareRequest {
            prompt += "\n\n(You asked \(app.settings.ownerFirstName) whether you may show the work on “\(req.title)”; no answer yet.)"
        }
        let hints = await app.knowledge.context(for: transcript.suffix(3).map(\.text).joined(separator: " "), within: 0.7)
        if !hints.isEmpty { prompt += "\n\n<knowledge_hints>\n\(hints)\n</knowledge_hints>" }

        thinking = "Thinking…"
        answerStartedAt = Date()
        spokenThisTurn = false
        // Greetings and small talk need no lookups — answer straight away.
        let last = transcript.last(where: { $0.speaker == .participants })?.text ?? ""
        if Self.isSmallTalk(last) {
            prompt += isCallSession
                ? "\n\n(Small talk: reply warmly and naturally right away and keep the conversation going. Don't use any tools.)"
                : "\n\n(This is small talk or a greeting: reply in a few words right away. Don't use any tools or look anything up.)"
        }
        // If a lookup runs long with nothing said, say so once instead of going quiet.
        let holdOn = Task { @MainActor in
            try? await Task.sleep(for: .seconds(9))
            guard !Task.isCancelled, !self.spokenThisTurn, !self.app.pipeline.isSpeaking, self.phase == .live, !self.silentTurn else { return }
            self.openMic()
            self.app.pipeline.say("Give me a second, I'm checking that.")
        }
        // Looking slightly away while the answer is worked out, like a person thinking (the first word ends it).
        let think = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, !self.spokenThisTurn, !self.silentTurn, self.app.avatar.isLive else { return }
            self.app.engine.liveThink(true)
        }
        let giveUp = Task { @MainActor in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, !self.spokenThisTurn else { return }
            self.log("The answer took too long; dropped it.")
            claude.interrupt()
        }
        defer {
            holdOn.cancel(); giveUp.cancel(); think.cancel()
            if !spokenThisTurn { app.engine.liveThink(false) }
            silentTurn = false
        }
        var full = ""
        var splitter = SentenceSplitter()
        var silent = false
        var taskPart = false
        do {
            for try await piece in claude.ask(prompt) {
                if Task.isCancelled { break }
                full += piece
                thinking = full
                if full.trimmingCharacters(in: .whitespaces).hasPrefix("[SILENT") { silent = true; silentTurn = true; continue }
                if silent || holdForApproval { continue }
                // Everything from a [TASK: …] line on is for the app, not the meeting.
                if full.contains("[TASK") || full.contains("[SHARE") || full.contains("[STOP-SHARE") { taskPart = true }
                if taskPart { continue }
                for sentence in splitter.push(piece) {
                    if !spokenThisTurn { openMic() }
                    app.pipeline.say(sentence); spokenThisTurn = true
                }
            }
            if !silent, !holdForApproval, !Task.isCancelled, let rest = splitter.flush(), !rest.contains("[TASK"), !rest.contains("[SHARE"), !rest.contains("[STOP-SHARE") { app.pipeline.say(rest) }
        } catch {
            warn("Claude: \(error.localizedDescription)")
        }
        thinking = ""
        activity = ""
        var said = full.trimmingCharacters(in: .whitespacesAndNewlines)
        // Directions for work already under way go straight to that task's session.
        while let r = said.range(of: #"\[TASK-NOTE:\s*([^|\]]+)\|\s*([^\]]+)\]"#, options: .regularExpression) {
            let inner = said[r].dropFirst(11).dropLast()
            let parts = inner.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let t = app.tasks.find(matching: parts[0]) {
                app.tasks.reply(t.id, "Direction from the meeting: \(parts[1])")
                log("Passed the direction on to “\(t.title)”.")
            }
            said = said.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Work requested of you: start it (or queue it for approval) and keep a note of it.
        if let r = said.range(of: #"\[TASK:\s*([^|\]]+)\|\s*([^\]]+)\]"#, options: .regularExpression) {
            let inner = said[r].dropFirst(6).dropLast()
            let parts = inner.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 {
                let item = app.tasks.propose(title: parts[0], request: parts[1], source: "“\(meeting?.title ?? "Meeting")”",
                                             autoStart: app.settings.startTasksAutomatically)
                startedTasks.append(item.title)
                log(app.settings.startTasksAutomatically ? "Started working on “\(item.title)” (see Tasks)." : "Task “\(item.title)” is waiting for your approval in Tasks.")
            }
            said = said.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Showing the work: only ever the task's own work view, and only once the owner says yes (or pre-approved it).
        if let r = said.range(of: #"\[STOP-SHARE\]"#, options: .regularExpression) {
            stopShare(reason: "asked in the meeting")
            said = said.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let r = said.range(of: #"\[SHARE:\s*([^\]]*)\]"#, options: .regularExpression) {
            let title = String(said[r].dropFirst(7).dropLast()).trimmingCharacters(in: .whitespaces)
            let asked = transcript.last(where: { $0.speaker != .system && $0.speaker != .avatar })?.text ?? "Someone asked to see the work."
            requestShare(title: title, asked: asked)
            said = said.replacingCharacters(in: r, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !silent, !said.isEmpty, !said.hasPrefix("[SILENT") else { return }
        if holdForApproval { drafts.append(said) } else { transcript.append(TranscriptLine(speaker: .avatar, text: BodyLanguage.stripForDisplay(said))) }
    }

    // MARK: sharing the work view

    private var shareTimeout: Task<Void, Never>?

    private func requestShare(title: String, asked: String) {
        let candidates = app.tasks.items.filter { $0.state == .running || $0.state == .done }
        guard let item = (title.isEmpty ? nil : app.tasks.find(matching: title)) ?? app.tasks.running.first ?? candidates.first else {
            pendingAnnouncements.insert("Actually, there's no work in progress I can show right now.", at: 0)
            log("Asked to share the work, but no task is running.")
            return
        }
        if app.workShare.taskID == item.id { return }
        if app.settings.autoApproveWorkShare {
            log("Sharing the work view of “\(item.title)” (pre-approved in Meetings settings).")
            Task { await app.workShare.start(item, approvedBy: "pre-approved by \(app.settings.ownerFirstName)") }
            return
        }
        shareRequest = ShareRequest(taskID: item.id, title: item.title, asked: asked)
        log("Asked you whether to share the work view of “\(item.title)”. Approve or decline above.")
        app.shareNotifications.ask(title: "Share your work view?",
                                   body: "In “\(meeting?.title ?? "the meeting")”: “\(asked.prefix(120))” — the avatar would show “\(item.title)” (only that task's editor window).")
        shareTimeout?.cancel()
        shareTimeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled, self.shareRequest?.taskID == item.id else { return }
            self.shareRequest = nil
            self.app.shareNotifications.clear()
            self.log("No answer about sharing within 3 minutes — not sharing.")
            self.pendingAnnouncements.append("I didn't hear back from \(self.app.settings.ownerFirstName) about sharing, so I'll hold off on showing the screen for now.")
        }
    }

    /// Owner said yes (button in the console, or the notification).
    func approveShare() {
        guard let req = shareRequest, let item = app.tasks.items.first(where: { $0.id == req.taskID }) else { return }
        shareRequest = nil
        shareTimeout?.cancel()
        app.shareNotifications.clear()
        log("You approved sharing “\(item.title)”.")
        Task { @MainActor in
            await app.workShare.start(item, approvedBy: "approved by \(app.settings.ownerFirstName)")
            if phase == .live {
                pendingAnnouncements.insert("Okay, you should see what I'm working on now — \(app.workShare.showing).", at: 0)
                announceIfQuiet()
            }
        }
    }

    func declineShare() {
        guard shareRequest != nil else { return }
        shareRequest = nil
        shareTimeout?.cancel()
        app.shareNotifications.clear()
        log("You declined sharing.")
        if phase == .live {
            pendingAnnouncements.insert("\(app.settings.ownerFirstName) would rather I don't share the screen right now, but I'm happy to describe where things are.", at: 0)
            announceIfQuiet()
        }
    }

    /// Owner starts sharing a task directly (that's the approval).
    func shareNow(_ item: WorkTasks.Item) {
        shareRequest = nil
        shareTimeout?.cancel()
        Task { await app.workShare.start(item, approvedBy: "shared by \(app.settings.ownerFirstName)") }
        log("Sharing the work view of “\(item.title)”.")
    }

    func stopShare(reason: String) {
        guard app.workShare.isSharing else { return }
        app.workShare.stop()
        log("Stopped sharing (\(reason)).")
    }

    // MARK: owner controls

    /// Something was added to or removed from the avatar's memory: it applies from the next turn.
    func memoryChanged(_ note: String) {
        guard isActive else { return }
        ownerNotes.append(note)
    }

    /// Saves the owner's note to the avatar's memory (for later meetings) and uses it now too.
    func rememberNote(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let e = app.memory.add(t, scope: .meetings, source: "console") else { return }
        transcript.append(TranscriptLine(speaker: .owner, text: "🧠 Remembered for future meetings: \(e.text)"))
    }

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
        stopShare(reason: "you took over")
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

    /// Unmute the meeting *before* the voice starts: meeting apps take a moment to open the mic,
    /// and a short line (like a greeting) would otherwise be over before anyone hears it.
    private func openMic() {
        guard app.settings.muteWhenNotSpeaking, muteControl, let platform, !takenOver else { return }
        muteTask?.cancel()
        MeetingJoiner.setMuted(false, platform: platform)
    }

    private func speak(_ text: String, record: Bool) {
        openMic()
        var splitter = SentenceSplitter()
        for s in splitter.push(text + " ") { app.pipeline.say(s) }
        if let rest = splitter.flush() { app.pipeline.say(rest) }
        if record { transcript.append(TranscriptLine(speaker: .avatar, text: text)) }
    }

    private func log(_ s: String) {
        transcript.append(TranscriptLine(speaker: .system, text: s))
        Diagnostics.log("[meeting] \(s)")
    }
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
