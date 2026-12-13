import AppKit
import Foundation
import UserNotifications

/// Work the avatar takes on for the owner — usually something asked for in a meeting ("can you start on
/// KTLO-2139?"). Each task is its own Claude Code session on this Mac, signed in with the owner's subscription,
/// working in the linked repositories on a new branch. Nothing is pushed, merged or deployed: the owner reviews.
///
/// The owner stays in the loop: every task shows what Claude is doing, posts a notification when it needs
/// input or finishes, and can be opened in Terminal (`claude --resume`) to continue the same session.
@MainActor
final class WorkTasks: ObservableObject {

    struct LogLine: Codable, Identifiable, Hashable {
        var id = UUID()
        var time = Date()
        var text: String
        var isTool = false
    }

    struct Item: Codable, Identifiable, Hashable {
        enum State: String, Codable { case proposed, running, done, failed, stopped }
        var id = UUID()
        var title: String
        var request: String               // what was asked, in the requester's words
        var source: String                // e.g. "Daily stand-up — asked by the scrum master"
        var created = Date()
        var state: State = .proposed
        var sessionID: String?
        var workingDirectory: String?
        var log: [LogLine] = []
        var result = ""
        var finished: Date?
        var branch: String?               // reported by the session ("BRANCH: …")
        var repoPath: String?             // where that branch lives ("REPO: …")
        var prURL: String?
        var currentFile: String?          // the file it's editing or reading now (for the shared work view)
        var currentLine: Int?
    }

    @Published private(set) var items: [Item] = []
    weak var app: AppModel?
    /// Told when a task finishes (the meeting avatar can mention it at a pause).
    var onFinished: ((Item) -> Void)?
    private var sessions: [UUID: ClaudeSession] = [:]
    private var file: URL { Paths.support.appendingPathComponent("tasks.json") }

    init() {
        if let d = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Item].self, from: d) {
            // Sessions don't survive a restart of the app; anything "running" was interrupted.
            items = saved.map { var i = $0; if i.state == .running { i.state = .stopped }; return i }
        }
    }

    var running: [Item] { items.filter { $0.state == .running } }
    var proposed: [Item] { items.filter { $0.state == .proposed } }

    /// Records a request. Starts it right away if the owner allows that, otherwise waits for approval.
    @discardableResult
    func propose(title: String, request: String, source: String, autoStart: Bool) -> Item {
        let item = Item(title: title, request: request, source: source)
        items.insert(item, at: 0)
        save()
        if autoStart { start(item.id) } else { notify("Task requested", "\(title) — approve it in DanielAvatar › Tasks.") }
        return item
    }

    func start(_ id: UUID) {
        guard let app, let i = items.firstIndex(where: { $0.id == id }), items[i].state != .running else { return }
        let item = items[i]
        let s = ClaudeSession()
        var opts = app.claudeOptions(model: app.settings.meetingModel, prompt: Self.workPrompt(owner: app.settings.ownerName,
            knowledge: app.knowledgeSummary + "\n\n" + app.memory.promptSection(for: .work, owner: app.settings.ownerName)))
        opts.readOnly = false
        // Code changes are fine; anything that leaves this Mac or can't be undone is not.
        opts.allowedTools += ["Edit", "Write", "MultiEdit", "Bash"]
        // Pushing and pull requests are your call: "Publish to GitHub" in Tasks does it once you've had a look.
        opts.disallowedTools += ["Bash(git push:*)", "Bash(git push)", "Bash(git reset --hard:*)", "Bash(git clean:*)", "Bash(rm -rf:*)",
                                 "Bash(sudo:*)", "Bash(gh pr merge:*)", "Bash(gh release:*)", "Bash(npm publish:*)", "Bash(docker push:*)",
                                 "Bash(kubectl:*)", "Bash(terraform apply:*)", "Bash(aws:*)", "Bash(az:*)", "Bash(gcloud:*)"]
        opts.extraArgs += ["--permission-mode", "acceptEdits"]
        if let repo = app.knowledge.readableDirectories.first { opts.workingDirectory = URL(fileURLWithPath: repo) }
        if let rig = Self.rigWorkRoot { opts.addDirs.append(rig) }
        s.onToolActivity = { [weak self] name in Task { @MainActor in self?.append(id, AppModel.describeTool(name) + " (\(name))", tool: true) } }
        s.onToolInput = { [weak self] name, input in
            guard ["Edit", "MultiEdit", "Write", "Read", "NotebookEdit"].contains(name),
                  let path = (input["file_path"] ?? input["notebook_path"]) as? String else { return }
            let line = Self.firstChangedLine(path: path, input: input)
            Task { @MainActor in self?.focus(id, file: path, line: line, editing: name != "Read") }
        }
        do { try s.start(opts) } catch {
            items[i].state = .failed
            items[i].result = error.localizedDescription
            save()
            return
        }
        sessions[id] = s
        items[i].state = .running
        items[i].workingDirectory = opts.workingDirectory.path
        append(id, "Started.")
        save()
        notify("Started: \(item.title)", "The avatar is working on it. Open Tasks to follow along.")
        Task { @MainActor in
            var text = ""
            do {
                for try await piece in s.ask("""
                Task from \(item.source):
                \(item.request)

                Start by restating the task in one line and naming the repository you'll work in. Then do the work.
                """) {
                    text += piece
                    // Show progress a sentence at a time.
                    if piece.contains(".") || piece.contains("\n") {
                        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !line.isEmpty { self.append(id, String(line.suffix(400))); text = "" }
                    }
                }
                let rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { self.append(id, rest) }
                self.finish(id, state: .done)
            } catch {
                self.append(id, "Stopped: \(error.localizedDescription)")
                self.finish(id, state: .failed)
            }
        }
    }

    /// Sends more details or feedback into a task's session.
    func reply(_ id: UUID, _ message: String) {
        guard let s = sessions[id], s.isRunning, let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = .running
        append(id, "You: \(message)")
        Task { @MainActor in
            var text = ""
            do {
                for try await piece in s.ask(message) { text += piece }
                self.append(id, text.trimmingCharacters(in: .whitespacesAndNewlines))
                self.finish(id, state: .done)
            } catch { self.finish(id, state: .failed) }
        }
    }

    func stop(_ id: UUID) {
        sessions[id]?.interrupt()
        sessions[id]?.stop()
        sessions[id] = nil
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].state = .stopped; items[i].finished = Date() }
        save()
    }

    func dismiss(_ id: UUID) { stop(id); items.removeAll { $0.id == id }; save() }

    /// Continues the very same Claude session in Terminal, where the owner can talk to it directly.
    func openInTerminal(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), let sid = item.sessionID ?? sessions[id]?.sessionID else { return }
        let dir = item.workingDirectory ?? Paths.workspace.path
        let script = Paths.support.appendingPathComponent("resume-\(sid.prefix(8)).command")
        let cli = ClaudeSession.locateCLI(preferred: app?.settings.claudePath ?? "") ?? "claude"
        let body = "#!/bin/zsh\ncd \(Self.shellQuote(dir))\nunset ANTHROPIC_API_KEY\nexec \(Self.shellQuote(cli)) --resume \(sid)\n"
        try? body.write(to: script, atomically: true, encoding: .utf8)
        _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        NSWorkspace.shared.open(script)
    }

    /// Pushes the task's branch and opens a draft pull request — only when you press the button.
    func publish(_ id: UUID) async {
        guard let i = items.firstIndex(where: { $0.id == id }), let branch = items[i].branch, let repo = items[i].repoPath else { return }
        append(id, "Publishing \(branch) to GitHub…")
        let push = await Shell.run("/usr/bin/git", ["-C", repo, "push", "-u", "origin", branch])
        guard push.status == 0 else { append(id, "Push failed: \(push.output.suffix(300))"); return }
        if let gh = Shell.which("gh") {
            let pr = await Shell.run(gh, ["pr", "create", "--draft", "--fill", "--head", branch], cwd: URL(fileURLWithPath: repo))
            let url = pr.output.split(separator: "\n").last(where: { $0.hasPrefix("https://") }).map(String.init)
            if let j = items.firstIndex(where: { $0.id == id }) { items[j].prURL = url }
            append(id, url.map { "Draft pull request: \($0)" } ?? "Pushed. (Couldn't open a pull request: \(pr.output.suffix(200)))")
        } else {
            append(id, "Pushed \(branch). Install the GitHub CLI (gh) to open pull requests from here.")
        }
        save()
    }

    /// What each running task is doing right now, for the meeting avatar to talk about.
    var progressBrief: String {
        items.filter { $0.state == .running || ($0.state == .done && ($0.finished ?? .distantPast) > Date().addingTimeInterval(-3600)) }
            .map { t in
                let recent = t.log.filter { !$0.isTool }.suffix(3).map(\.text).joined(separator: " … ")
                return "- \(t.title) [\(t.state.rawValue)]\(t.branch.map { " on branch \($0)" } ?? ""): \(String(recent.suffix(500)))"
            }
            .joined(separator: "\n")
    }

    /// Finds the task a remark refers to ("that cart story") — by title words, else the most recent one.
    func find(matching text: String) -> Item? {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init).filter { $0.count > 2 })
        let candidates = items.filter { $0.state == .running || $0.state == .done }
        return candidates.max { a, b in
            let sa = words.intersection(a.title.lowercased().split(separator: " ").map(String.init)).count
            let sb = words.intersection(b.title.lowercased().split(separator: " ").map(String.init)).count
            return sa == sb ? a.created < b.created : sa < sb
        }
    }

    /// rig's work root (where it puts worktrees), if rig is set up on this Mac.
    static var rigWorkRoot: String? {
        let file = URL(fileURLWithPath: Paths.home).appendingPathComponent("rig/rig.local.json")
        guard let d = try? Data(contentsOf: file), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
        return obj["workRoot"] as? String
    }

    /// Short status for the avatar (and the owner): what's being worked on.
    var statusLine: String {
        let r = running
        if r.isEmpty { return proposed.isEmpty ? "" : "\(proposed.count) task\(proposed.count == 1 ? "" : "s") waiting for your approval." }
        return "Working on: " + r.map(\.title).joined(separator: "; ")
    }

    // MARK: private

    /// Told when a task moves to another file (the shared work view follows it).
    var onFocus: ((Item) -> Void)?

    private func focus(_ id: UUID, file: String, line: Int?, editing: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        // Reading another file shouldn't pull the view away from a file being edited moments ago.
        if !editing, items[i].currentFile != nil, let last = lastEditAt[id], Date().timeIntervalSince(last) < 20 { return }
        if editing { lastEditAt[id] = Date() }
        items[i].currentFile = file
        items[i].currentLine = line
        onFocus?(items[i])
    }
    private var lastEditAt: [UUID: Date] = [:]

    /// Where in the file an edit lands, so the editor can scroll there.
    nonisolated private static func firstChangedLine(path: String, input: [String: Any]) -> Int? {
        if let offset = input["offset"] as? Int { return offset }
        let old = (input["old_string"] as? String) ?? ((input["edits"] as? [[String: Any]])?.first?["old_string"] as? String)
        guard let old, !old.isEmpty, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        // After the edit the old text is gone; look for its first line, else for the new text.
        let probe = String(old.split(separator: "\n").first ?? Substring(old))
        let newer = (input["new_string"] as? String).map { String($0.split(separator: "\n").first ?? Substring($0)) }
        for needle in [newer, probe].compactMap({ $0 }) where !needle.trimmingCharacters(in: .whitespaces).isEmpty {
            if let r = text.range(of: needle) { return text[..<r.lowerBound].filter { $0 == "\n" }.count + 1 }
        }
        return nil
    }

    private func append(_ id: UUID, _ text: String, tool: Bool = false) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if let sid = sessions[id]?.sessionID { items[i].sessionID = sid }
        items[i].log.append(LogLine(text: text, isTool: tool))
        if items[i].log.count > 400 { items[i].log.removeFirst(items[i].log.count - 400) }
        save()
    }

    private func finish(_ id: UUID, state: Item.State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if let sid = sessions[id]?.sessionID { items[i].sessionID = sid }
        items[i].state = state
        items[i].finished = Date()
        items[i].result = items[i].log.last(where: { !$0.isTool })?.text ?? ""
        // The session reports where its work is, so you can review and publish it.
        let all = items[i].log.map(\.text).joined(separator: "\n")
        if let b = all.matches(of: /BRANCH:\s*([^\s`]+)/).last { items[i].branch = String(b.output.1) }
        if let r = all.matches(of: /REPO:\s*(\/[^\n`]+)/).last { items[i].repoPath = String(r.output.1).trimmingCharacters(in: .whitespaces) }
        save()
        notify(state == .done ? "Done: \(items[i].title)" : "Stopped: \(items[i].title)",
               String(items[i].result.prefix(160)))
        onFinished?(items[i])
    }

    private func save() {
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: file, options: .atomic) }
    }

    private func notify(_ title: String, _ body: String) {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func workPrompt(owner: String, knowledge: String) -> String {
        """
        You are working on a task for \(owner) on their Mac, requested during a meeting. \(owner) will review your work.

        Rules:
        - If \(owner) uses rig for this organisation (run `rig doctor`; the rig skill explains it), do the work the rig way: \
          start or pick up the work with rig (`rig prompt new-work` / `rig prompt select-repos`, as AGENTS.md says), work in rig's \
          worktrees and shared branch, keep the work's context doc up to date, and leave a handoff when you stop (the rig-handoff skill) \
          so \(owner) can pick it up in Claude desktop with rig.
        - Otherwise work in the right repository from the knowledge sources below. Before changing anything, create a new local git branch \
          named avatar/<ticket-or-short-topic> from the default branch; never work on main/master directly.
        - Make focused changes, run the project's own tests or build if there is a quick way to, and commit locally with clear messages.
        - Never push, merge, deploy, publish, delete branches, or touch production systems or credentials. Don't change files outside the repository.
        - If the request is unclear or risky, do the safe preparatory part (read the code, write a plan in a markdown file on the branch) \
          and state the open questions instead of guessing.
        - \(owner) may send directions while you work (they come in as new messages): follow them.
        - Finish with a short summary for \(owner): what you did, what's left, and any questions; then two lines exactly like \
          BRANCH: <branch name>
          REPO: <absolute path of the repository or worktree>
          (one pair per repository if there are several; the app uses them to let \(owner) publish to GitHub).

        \(knowledge)
        """
    }
}
