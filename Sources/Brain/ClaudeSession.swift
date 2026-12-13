import Foundation

/// A long-running Claude conversation through the user's own `claude` CLI (Claude Code),
/// signed in with their Claude subscription. Nothing here touches tokens or credentials:
/// the app just runs the CLI in headless streaming mode, the same as typing `claude -p`.
final class ClaudeSession: @unchecked Sendable {
    struct Options {
        var executable: String
        var model: String
        var systemPrompt: String
        var addDirs: [String] = []
        var allowedTools: [String] = []
        /// Extra tools to hide: connectors the avatar shouldn't use, and write tools of the ones it can.
        var disallowedTools: [String] = []
        /// The avatar answers questions and never changes anything. Work sessions (tasks) may edit code.
        var readOnly = true
        var extraArgs: [String] = []
        var workingDirectory: URL = Paths.workspace
    }

    enum Event { case text(String), tool(String), done, failed(String) }
    enum SessionError: LocalizedError {
        case notRunning, failed(String)
        var errorDescription: String? {
            switch self {
            case .notRunning: return "Claude isn't running. Check the Claude CLI path in Setup."
            case .failed(let m): return m
            }
        }
    }

    private final class Turn {
        let handler: (Event) -> Void
        var discard = false
        var sawPartial = false
        var usedTool = false
        /// After a tool call, a short text block is held until we know whether another tool call follows:
        /// "Retry with fewer fields." between two lookups is Claude talking to itself, not to the person.
        var held = ""
        var holding = false
        init(_ handler: @escaping (Event) -> Void) { self.handler = handler }
    }

    private let queue = DispatchQueue(label: "com.dlundh.DanielAvatar.claude")
    private var process: Process?
    private var stdin: FileHandle?
    private var lineBuffer = Data()
    private var turns: [Turn] = []
    private var stderrTail = ""
    private(set) var sessionID: String?
    var onToolActivity: ((String) -> Void)?
    /// The tools this session has (from Claude's init message).
    var onInit: (([String]) -> Void)?
    /// Text of tool results (to learn reusable facts like a Jira site id).
    var onToolResult: ((String) -> Void)?
    /// Each tool call with its input (e.g. Edit with file_path), from the finished assistant message.
    var onToolInput: ((String, [String: Any]) -> Void)?

    var isRunning: Bool { process?.isRunning == true }

    static func locateCLI(preferred: String) -> String? {
        if !preferred.isEmpty, FileManager.default.isExecutableFile(atPath: preferred) { return preferred }
        return Shell.which("claude")
    }

    func start(_ o: Options) throws {
        stop()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: o.executable)
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--model", o.model, "--append-system-prompt", o.systemPrompt]
        for d in o.addDirs { args += ["--add-dir", d] }
        if !o.allowedTools.isEmpty { args += ["--allowedTools", o.allowedTools.joined(separator: ",")] }
        // The avatar answers questions; it never changes files or runs commands.
        let base = o.readOnly ? ["Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "KillShell"] : []
        let deny = base + o.disallowedTools
        if !deny.isEmpty { args += ["--disallowedTools", deny.joined(separator: ",")] }
        args += o.extraArgs
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.toolPATH
        env.removeValue(forKey: "ANTHROPIC_API_KEY")   // use the subscription login, never a stray API key
        env["ENABLE_TOOL_SEARCH"] = "false"
        env["MAX_THINKING_TOKENS"] = "0"                // a live voice reply can't wait for extended thinking            // the few allowed connector tools load up front: no extra lookup round trip
        p.environment = env
        p.currentDirectoryURL = o.workingDirectory

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.queue.async { self?.ingest(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.queue.async {
                guard let self else { return }
                self.stderrTail = String((self.stderrTail + String(decoding: d, as: UTF8.self)).suffix(2000))
            }
        }
        p.terminationHandler = { [weak self] proc in
            self?.queue.async {
                guard let self else { return }
                let message = self.stderrTail.isEmpty ? "Claude exited (\(proc.terminationStatus))" : self.stderrTail
                for t in self.turns where !t.discard { t.handler(.failed(message)) }
                self.turns.removeAll()
                self.process = nil
                self.stdin = nil
            }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
    }

    func stop() {
        queue.sync {
            for t in turns where !t.discard { t.handler(.done) }
            turns.removeAll()
        }
        process?.terminate()
        process = nil
        stdin = nil
    }

    /// Sends a user message and streams back Claude's text as it's written.
    func ask(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            queue.async {
                guard let stdin = self.stdin, self.isRunning else {
                    continuation.finish(throwing: SessionError.notRunning)
                    return
                }
                let turn = Turn { event in
                    switch event {
                    case .text(let t): continuation.yield(t)
                    case .tool(let name): self.onToolActivity?(name)
                    case .done: continuation.finish()
                    case .failed(let m): continuation.finish(throwing: SessionError.failed(m))
                    }
                }
                self.turns.append(turn)
                continuation.onTermination = { [weak self, weak turn] reason in
                    if case .cancelled = reason { self?.queue.async { turn?.discard = true } }
                }
                let message: [String: Any] = ["type": "user",
                                              "message": ["role": "user", "content": [["type": "text", "text": text]]]]
                if var data = try? JSONSerialization.data(withJSONObject: message) {
                    data.append(0x0A)
                    stdin.write(data)
                }
            }
        }
    }

    /// Asks Claude to stop the current answer (used when the owner corrects the avatar mid-sentence).
    func interrupt() {
        queue.async {
            for t in self.turns { t.discard = true }
            let req: [String: Any] = ["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]]
            if var data = try? JSONSerialization.data(withJSONObject: req) {
                data.append(0x0A)
                self.stdin?.write(data)
            }
        }
    }

    /// Collects a whole answer (for briefs and summaries).
    func complete(_ text: String) async throws -> String {
        var out = ""
        for try await piece in ask(text) { out += piece }
        return out
    }

    private func release(_ turn: Turn) {
        let text = turn.held
        turn.held = ""
        turn.holding = false
        if !text.isEmpty, !turn.discard { turn.handler(.text(text + " ")) }
    }

    // MARK: stream-json parsing

    private func ingest(_ data: Data) {
        lineBuffer.append(data)
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<nl]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            guard !line.isEmpty, let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            handle(obj)
        }
    }

    private func handle(_ obj: [String: Any]) {
        let type = obj["type"] as? String
        if let sid = obj["session_id"] as? String { sessionID = sid }
        // A new turn is starting. Any interrupted turns still at the head never got a result; drop them
        // so this turn's output reaches the right listener.
        if type == "system", obj["subtype"] as? String == "init" {
            while turns.count > 1, turns.first?.discard == true { turns.removeFirst() }
            if let tools = obj["tools"] as? [String] { onInit?(tools) }
        }
        guard let turn = turns.first else { return }

        switch type {
        case "stream_event":
            guard let event = obj["event"] as? [String: Any] else { return }
            if (obj["parent_tool_use_id"] as? String) != nil { return }   // sub-agent chatter
            let etype = event["type"] as? String
            let block = event["content_block"] as? [String: Any]
            if etype == "content_block_start", block?["type"] as? String == "text", turn.usedTool {
                // After a lookup, hold the start of the next text until we know it isn't a note before another lookup.
                turn.holding = true
                turn.held = ""
            } else if etype == "content_block_delta",
               let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
               let text = delta["text"] as? String {
                turn.sawPartial = true
                if turn.holding {
                    turn.held += text
                    if turn.held.count > 90 { release(turn) }   // too long to be a note to itself: it's the answer
                } else if !turn.discard { turn.handler(.text(text)) }
            } else if etype == "content_block_start", block?["type"] as? String == "tool_use", let name = block?["name"] as? String {
                if turn.holding { turn.held = ""; turn.holding = false }   // it was talking to itself: drop it
                turn.usedTool = true
                if !turn.discard { turn.handler(.tool(name)) }
            } else if etype == "message_delta" {
                let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String
                if turn.holding, reason == "tool_use" { turn.held = ""; turn.holding = false }
                else if turn.holding, reason != nil { release(turn) }
            } else if etype == "message_stop" {
                if turn.holding { release(turn) }
            } else if etype == "content_block_stop", turn.sawPartial, !turn.holding {
                // Separate text blocks (e.g. before and after a tool call) with a space.
                if !turn.discard { turn.handler(.text(" ")) }
            }
        case "assistant":
            if let onToolInput, (obj["parent_tool_use_id"] as? String) == nil,
               let message = obj["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] {
                for block in content where block["type"] as? String == "tool_use" {
                    if let n = block["name"] as? String { onToolInput(n, block["input"] as? [String: Any] ?? [:]) }
                }
            }
            guard !turn.sawPartial, (obj["parent_tool_use_id"] as? String) == nil,
                  let message = obj["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else { return }
            for block in content {
                if block["type"] as? String == "text", let t = block["text"] as? String, !turn.discard { turn.handler(.text(t + " ")) }
                if block["type"] as? String == "tool_use", let n = block["name"] as? String, !turn.discard { turn.handler(.tool(n)) }
            }
        case "user":
            if let onToolResult, let message = obj["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] {
                for block in content where block["type"] as? String == "tool_result" {
                    if let t = block["content"] as? String { onToolResult(String(t.prefix(4000))) }
                    else if let parts = block["content"] as? [[String: Any]] {
                        onToolResult(parts.compactMap { $0["text"] as? String }.joined().prefix(4000).description)
                    }
                }
            }
        case "result":
            if turn.holding { release(turn) }
            turns.removeFirst()
            let isError = obj["is_error"] as? Bool ?? false
            if turn.discard { return }
            if isError { turn.handler(.failed(obj["result"] as? String ?? "Claude returned an error")) } else { turn.handler(.done) }
        default:
            break
        }
    }
}
