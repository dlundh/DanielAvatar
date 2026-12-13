import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, avatar, system }
    let id = UUID()
    let role: Role
    var text: String
    var activity: String = ""
}

/// Direct conversation with the avatar, by text or hands-free voice.
///
/// Hands-free is full duplex: the microphone stays on while the avatar talks, so you can cut in.
/// Words the avatar itself is saying (heard back through the speakers) are filtered out, so only
/// your own new words count as an interruption.
@MainActor
final class TalkSession: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    @Published var handsFree = false
    @Published var speakReplies = true
    @Published private(set) var thinking = false
    @Published private(set) var activity = ""

    private unowned let app: AppModel
    private var claude: ClaudeSession?
    private var current: Task<Void, Never>?
    private var filler: Task<Void, Never>?
    private var turn = 0
    /// What the avatar said recently, for telling its own voice coming back through the speakers apart from you.
    private var spoken: [(words: [String], at: Date)] = []
    private var lastAvatarSpeech = Date.distantPast
    private var avatarWords: Set<String> {
        let cutoff = Date().addingTimeInterval(-45)
        return Set(spoken.filter { $0.at > cutoff }.flatMap(\.words))
    }

    init(app: AppModel) { self.app = app }

    /// Starts Claude ahead of time so the first answer doesn't wait for it to boot.
    func prewarm() {
        _ = try? ensureSession()
    }

    func restart() {
        restartQuietly()
        messages.append(ChatMessage(role: .system, text: "Started a new conversation."))
    }

    func restartQuietly() {
        claude?.stop()
        claude = nil
        prewarm()
    }

    func toggleHandsFree() {
        handsFree.toggle()
        if handsFree {
            app.useSpeakers()
            app.listener.muted = false
            app.listener.endpointSilence = 0.6
            app.listener.onPartial = { [weak self] text in self?.checkBargeIn(text) }
            app.listener.onUtterance = { [weak self] text in self?.heard(text) }
            app.pipeline.onSpeakingChanged = { [weak self] speaking in if !speaking { self?.lastAvatarSpeech = Date() } }
            app.listener.startMicrophone()
            // Play replies through the microphone's engine so echo cancellation can remove them.
            if app.listener.echoCancelling, !app.meetingAgent.isActive { app.pipeline.echoOut = app.listener.echoCancelledOutput }
        } else {
            app.pipeline.echoOut?.stop()
            app.pipeline.echoOut = nil
            app.listener.onPartial = nil
            app.listener.stop()
        }
    }

    // MARK: interruptions

    private var avatarBusy: Bool { app.pipeline.isSpeaking || thinking || !app.pipeline.queued.isEmpty }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init).filter { $0.count > 1 }
    }

    /// Your words that the avatar hasn't just said itself.
    private func newWords(in text: String) -> [String] {
        Self.words(text).filter { !avatarWords.contains($0) }
    }

    private func checkBargeIn(_ partial: String) {
        guard handsFree, avatarBusy else { return }
        // While it's talking, require fresh words (not its own) so its echo or a cough doesn't stop it.
        let all = Self.words(partial)
        let fresh = newWords(in: partial)
        let needed = app.pipeline.isSpeaking ? (app.listener.echoCancelling ? 2 : 3) : 1
        if fresh.count >= needed, Double(fresh.count) >= Double(all.count) * 0.5 { interruptForUser() }
    }

    /// Share of the recognized words that the avatar itself said recently.
    /// How much of an utterance is the avatar's own recent speech heard back: the share of its words that are
    /// part of a *phrase* (same words in the same order) the avatar said in the last ~12 s. Common words on their
    /// own ("I", "can", "you", "not sure") don't count — an echo repeats phrases, a person asking just shares words.
    private func echoShare(_ text: String) -> Double {
        let heard = Self.words(text)
        guard !heard.isEmpty else { return 0 }
        let recent = spoken.filter { $0.at > Date().addingTimeInterval(-12) }.map(\.words)
        guard !recent.isEmpty else { return 0 }
        // A short utterance that's a piece of something it just said ("sure", "sure thing") is an echo.
        let joined = heard.joined(separator: " ")
        if heard.count <= 3, recent.contains(where: { $0.joined(separator: " ").contains(joined) }) { return 1 }
        let n = heard.count <= 5 ? 2 : 3
        var grams = Set<String>()
        for w in recent where w.count >= n {
            for i in 0...(w.count - n) { grams.insert(w[i..<(i + n)].joined(separator: " ")) }
        }
        var covered = Array(repeating: false, count: heard.count)
        if heard.count >= n {
            for i in 0...(heard.count - n) where grams.contains(heard[i..<(i + n)].joined(separator: " ")) {
                for j in i..<(i + n) { covered[j] = true }
            }
        }
        return Double(covered.filter { $0 }.count) / Double(heard.count)
    }

    private func interruptForUser() {
        turn += 1
        filler?.cancel()
        app.pipeline.silence()
        claude?.interrupt()
        current?.cancel()
        current = nil
        thinking = false
        activity = ""
        if let i = messages.lastIndex(where: { $0.role == .avatar }), !messages[i].text.isEmpty, !messages[i].text.hasSuffix("—") {
            messages[i].text += " —"
        }
    }

    private func heard(_ text: String) {
        // Drop utterances that are just the avatar heard back through the speakers.
        let all = Self.words(text)
        guard !all.isEmpty else { return }
        // Recognition finishes a moment after the sound, so look back several seconds, not just "while speaking".
        let recentlySpoke = avatarBusy || Date().timeIntervalSince(lastAvatarSpeech) < 8
        if recentlySpoke, echoShare(text) >= (app.listener.echoCancelling ? 0.75 : 0.6) {
            Diagnostics.log("Ignored its own voice: \(text.prefix(60))")
            return
        }
        // A small acknowledging nod as the person finishes, like someone actually listening.
        if app.avatar.isLive, all.count >= 5, !avatarBusy, Double.random(in: 0...1) < 0.6 { app.engine.liveReact() }
        send(text)
    }

    // MARK: sending

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if avatarBusy { interruptForUser() }
        app.useSpeakers()
        turn += 1
        let myTurn = turn
        TurnClock.begin("you: \(text.prefix(60))")
        // Movement requests ("look to the left") happen instantly, before Claude even answers.
        let performed = app.avatar.isLive ? BodyLanguage.directRequest(in: text) : []
        if !performed.isEmpty {
            let hold = text.range(of: #"\b(keep|stay|hold)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            app.engine.liveGesture(performed, hold: hold)
            TurnClock.mark("moved: \(performed.joined(separator: ", "))")
        }
        messages.append(ChatMessage(role: .user, text: text))
        messages.append(ChatMessage(role: .avatar, text: ""))
        let index = messages.count - 1
        thinking = true
        activity = ""

        // Cover a long pause the way a person would, but only when it's natural: when it starts looking
        // something up, or when a real question takes a while. Never for "hello" or small talk.
        filler?.cancel()
        spokeThisTurn = false
        // Answer the way a person does: a short, natural opener the instant the question ends (pre-voiced, so
        // it plays with no wait), while the real answer is written and voiced behind it.
        var opener: String?
        if speakReplies, performed.isEmpty, Self.isSubstantive(text), let o = pickOpener(for: text), app.pipeline.hasClip(o) {
            opener = o
            spokeThisTurn = true
            remember(o)
            app.pipeline.sayFiller(o)
            TurnClock.mark("opener: \(o)")
        } else if speakReplies, Self.isSubstantive(text) {
            filler = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(3200))
                guard !Task.isCancelled, myTurn == self.turn else { return }
                self.playFiller(Self.classify(text) == .thinking ? "Hmm, good question." : "Sure, one second.")
            }
        }

        current = Task { @MainActor in
            do {
                let session = try self.ensureSession()
                // Knowledge hints help, but never at the cost of a slow start: wait at most 0.7 s for them
                // (Claude can still look things up itself), and don't search at all for small talk.
                let context: String
                if MeetingAgent.isSmallTalk(text) {
                    context = ""
                } else {
                    context = await self.app.knowledge.context(for: text, within: 0.7)
                }
                var prompt = context.isEmpty ? text : "\(text)\n\n<knowledge_hints>\n\(context)\n</knowledge_hints>"
                if let id = UserDefaults.standard.string(forKey: "atlassianCloudId"),
                   text.range(of: #"\b(jira|ticket|tickets|sprint|story|stories|issue|issues|epic|confluence|backlog|board)\b"#,
                              options: [.regularExpression, .caseInsensitive]) != nil {
                    prompt += "\n\n(Atlassian cloudId: \(id). Use it directly.)"
                }
                if let opener {
                    prompt += "\n\n(You've already said \"\(opener)\" out loud. Continue straight on from it: don't repeat it, don't greet, don't say you'll check again.)"
                }
                if !performed.isEmpty {
                    prompt += "\n\n(Your avatar already did this on screen: \(performed.joined(separator: ", ")). Don't add those cues again; reply briefly.)"
                }
                TurnClock.mark("sent to Claude")
                // While the answer is worked out (after any opener), the face looks slightly away, like a person thinking.
                let think = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(opener == nil ? 0.6 : 1.4))
                    guard !Task.isCancelled, self.app.avatar.isLive else { return }
                    self.app.engine.liveThink(true)
                }
                defer { think.cancel() }
                var splitter = SentenceSplitter()
                var first = true
                var memoryTag = false
                if !self.memoryNotes.isEmpty {
                    prompt += "\n\n(" + self.memoryNotes.joined(separator: " ") + ")"
                    self.memoryNotes.removeAll()
                }
                for try await piece in session.ask(prompt) {
                    guard !Task.isCancelled, myTurn == self.turn else { break }
                    if first { TurnClock.mark("Claude: first words"); first = false; think.cancel() }
                    self.thinking = false
                    self.messages[index].text += piece
                    if self.messages[index].text.contains("[REMEMBER") || self.messages[index].text.contains("[FORGET") { memoryTag = true }
                    if self.speakReplies, !memoryTag {
                        for s in splitter.push(piece) {
                            self.spokeThisTurn = true
                            self.filler?.cancel()
                            self.remember(s)
                            TurnClock.mark("sentence ready: \(s.prefix(40))")
                            self.app.pipeline.say(s)
                        }
                    }
                }
                if self.speakReplies, !Task.isCancelled, myTurn == self.turn, let rest = splitter.flush(),
                   !rest.contains("[REMEMBER"), !rest.contains("[FORGET") {
                    self.remember(rest)
                    self.app.pipeline.say(rest)
                }
            } catch {
                if myTurn == self.turn {
                    self.messages[index].text = "⚠️ \(error.localizedDescription)"
                    self.claude = nil
                }
            }
            if myTurn == self.turn {
                self.thinking = false
                self.activity = ""
            }
            self.messages[index].text = self.applyMemoryTags(self.messages[index].text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Saves [REMEMBER…] / [FORGET…] lines from a reply and replaces them with a visible note.
    private func applyMemoryTags(_ text: String) -> String {
        var out = text
        let re = try! NSRegularExpression(pattern: #"\[(REMEMBER(?:-WORK|-MEETINGS)?|FORGET):\s*([^\]]+)\]"#)
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let all = Range(m.range, in: out), let k = Range(m.range(at: 1), in: text), let v = Range(m.range(at: 2), in: text) else { continue }
            let kind = String(text[k]), value = String(text[v])
            var note = ""
            if kind == "FORGET" {
                note = app.memory.forget(matching: value).map { "🧠 Forgot: \($0.text)" } ?? ""
            } else {
                let scope: AvatarMemory.Scope = kind.hasSuffix("WORK") ? .work : kind.hasSuffix("MEETINGS") ? .meetings : .everywhere
                note = app.memory.add(value, scope: scope, source: "talk").map { "🧠 Remembered: \($0.text)" } ?? ""
            }
            out.replaceSubrange(all, with: note)
        }
        return out
    }

    private var spokeThisTurn = false
    /// Memory changes made outside this chat (Persona, console), passed along with the next message.
    var memoryNotes: [String] = []

    /// Short, natural phrases only — and at most one per turn.
    private func playFiller(_ line: String) {
        guard speakReplies, !spokeThisTurn, !app.pipeline.isSpeaking else { return }
        spokeThisTurn = true
        remember(line)
        app.pipeline.sayFiller(line)
    }

    /// Claude started a lookup before saying anything: tell the person, like you would.
    private func toolStarted() {
        guard thinking, !spokeThisTurn else { return }
        filler?.cancel()
        playFiller("Let me look that up.")
    }


    enum Kind { case lookup, thinking, question, request, statement }

    /// What kind of message this is, so the opener fits: nobody says "Good question" to a statement.
    static func classify(_ text: String) -> Kind {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        func starts(_ pattern: String) -> Bool { t.range(of: "^(" + pattern + ")\\b", options: .regularExpression) != nil }
        func has(_ pattern: String) -> Bool { t.range(of: "\\b(" + pattern + ")\\b", options: .regularExpression) != nil }
        let question = t.contains("?") || starts("what|why|how|when|where|who|whom|which|whose|can|could|would|should|do|does|did|is|are|was|were|will|have|has|any|am i|tell me|explain|any idea")
        let request = starts("please|can you|could you|would you|will you|show|find|check|look|pull|get|give|list|summarize|summarise|open|search|tell me|read|go through|help|walk me|remind|let me know")
        let lookup = t.range(of: #"\b(jira|ticket|sprint|story|stories|issue|bug|pr|pull request|repo|repository|github|code|commit|branch|branches|deploy|deployment|build|status|blocked|blocking|working on|deadline|meeting|calendar|email|doc|document|file|folder|note|latest|recent|how many|assigned|confluence|backlog|release)(s|es)?\b"#, options: .regularExpression) != nil
        let opinion = starts("why|should|what do you think|do you think|what would you|which is better") || has("recommend|advice|opinion|pros and cons|trade-?off")
        // A lookup is about the owner's own things ("my tickets", "our build", "check the PR"), not a general topic.
        let personal = has("my|our|me|mine|we|i|i'm|i've|assigned")
        if lookup && !opinion && (request || (question && personal)) { return .lookup }
        if question && (opinion || starts("why|how|should|what do you think|what would|what's the best|what is the best|which is better|do you think") || has("recommend|advice|opinion|pros and cons|trade-?off")) {
            return .thinking
        }
        if question { return .question }
        if request { return .request }
        return .statement
    }

    private var lastOpener = ""

    /// A short opener that fits the message, or nil when none would (e.g. you're telling it something).
    private func pickOpener(for text: String) -> String? {
        let options: [String]
        switch Self.classify(text) {
        case .lookup: options = SpeechPipeline.lookupOpeners
        case .thinking: options = SpeechPipeline.thinkingOpeners
        case .question: options = SpeechPipeline.questionOpeners
        case .request: options = SpeechPipeline.requestOpeners
        case .statement: return nil
        }
        guard let pick = options.filter({ $0 != lastOpener }).randomElement() ?? options.first else { return nil }
        lastOpener = pick
        return pick
    }

    /// A real question or request, as opposed to a greeting, thanks or a one-word reply.
    static func isSubstantive(_ text: String) -> Bool {
        let w = words(text)
        let smallTalk: Set<String> = ["hi", "hello", "hey", "thanks", "thank", "ok", "okay", "yes", "no", "yeah", "cool", "great", "bye", "morning", "evening"]
        if w.count <= 3, w.contains(where: smallTalk.contains) { return false }
        return w.count >= 5 || (text.contains("?") && w.count >= 3)
    }

    private func remember(_ sentence: String) {
        spoken.append((Self.words(BodyLanguage.stripForDisplay(sentence)), Date()))
        spoken.removeAll { $0.at < Date().addingTimeInterval(-90) }
        lastAvatarSpeech = Date()
    }

    func stopSpeaking() {
        turn += 1
        filler?.cancel()
        app.pipeline.silence()
        claude?.interrupt()
        current?.cancel()
        thinking = false
    }

    private func ensureSession() throws -> ClaudeSession {
        if let claude, claude.isRunning { return claude }
        let s = ClaudeSession()
        s.onToolActivity = { [weak self] name in
            Task { @MainActor in
                self?.activity = AppModel.describeTool(name)
                self?.toolStarted()
            }
        }
        s.onToolResult = { [weak self] text in Task { @MainActor in self?.app.learnFromToolResult(text) } }
        s.onInit = { [weak self] tools in
            Task { @MainActor in
                guard let self, self.app.learnTools(tools), !self.thinking, !self.app.pipeline.isSpeaking else { return }
                Diagnostics.log("Connector tools changed; restarting the avatar's session to allow the read-only ones")
                self.restartQuietly()
            }
        }
        let settings = app.settings
        try s.start(app.claudeOptions(model: settings.chatModel,
                                      prompt: Persona.talkPrompt(settings, knowledge: app.knowledgeSummary + "\n\n" + app.memory.promptSection(for: .everywhere, owner: settings.ownerName))))
        claude = s
        return s
    }
}
