import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, avatar, system }
    let id = UUID()
    let role: Role
    var text: String
    var activity: String = ""
}

/// Direct conversation with the avatar, by text or hands-free voice.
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

    init(app: AppModel) { self.app = app }

    func restart() {
        claude?.stop()
        claude = nil
        messages.append(ChatMessage(role: .system, text: "Started a new conversation."))
    }

    func toggleHandsFree() {
        handsFree.toggle()
        if handsFree {
            app.useSpeakers()
            app.listener.onUtterance = { [weak self] text in self?.send(text) }
            app.listener.startMicrophone()
        } else {
            app.listener.stop()
        }
    }

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        app.pipeline.silence()
        current?.cancel()
        claude?.interrupt()
        app.useSpeakers()
        messages.append(ChatMessage(role: .user, text: text))
        messages.append(ChatMessage(role: .avatar, text: ""))
        let index = messages.count - 1
        thinking = true
        activity = ""

        current = Task { @MainActor in
            do {
                let session = try self.ensureSession()
                let context = self.app.knowledge.context(for: text)
                let prompt = context.isEmpty ? text : "\(text)\n\n<knowledge_hints>\n\(context)\n</knowledge_hints>"
                var splitter = SentenceSplitter()
                for try await piece in session.ask(prompt) {
                    if Task.isCancelled { break }
                    self.thinking = false
                    self.messages[index].text += piece
                    if self.speakReplies { for s in splitter.push(piece) { self.app.pipeline.say(s) } }
                }
                if self.speakReplies, !Task.isCancelled, let rest = splitter.flush() { self.app.pipeline.say(rest) }
            } catch {
                self.messages[index].text = "⚠️ \(error.localizedDescription)"
                self.claude = nil
            }
            self.thinking = false
            self.activity = ""
            self.messages[index].text = self.messages[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func stopSpeaking() {
        app.pipeline.silence()
        claude?.interrupt()
        current?.cancel()
        thinking = false
    }

    private func ensureSession() throws -> ClaudeSession {
        if let claude, claude.isRunning { return claude }
        let s = ClaudeSession()
        s.onToolActivity = { [weak self] name in Task { @MainActor in self?.activity = AppModel.describeTool(name) } }
        let settings = app.settings
        try s.start(app.claudeOptions(model: settings.chatModel,
                                      prompt: Persona.talkPrompt(settings, knowledge: app.knowledgeSummary)))
        claude = s
        return s
    }
}
