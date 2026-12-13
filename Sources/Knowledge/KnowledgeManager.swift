import AppKit
import Foundation

/// The knowledge-base section: linked folders, documents and repositories (indexed locally and
/// readable by Claude), plus live connectors such as Jira and GitHub that Claude reaches through MCP.
@MainActor
final class KnowledgeManager: ObservableObject {
    @Published private(set) var sources: [KnowledgeSource] = []
    @Published private(set) var mcpServers: [MCPServer] = []
    @Published var status = ""
    @Published private(set) var busy = false

    let store = KnowledgeStore()
    private let file = Paths.support.appendingPathComponent("knowledge-sources.json")
    var claudePath: () -> String? = { nil }
    /// Called when the set of usable connectors changes (the avatar's Claude session restarts to pick them up).
    var onConnectorsChanged: (() -> Void)?

    struct MCPServer: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let detail: String
        let connected: Bool
        let needsAuth: Bool
        /// Connectors from your claude.ai account only load in interactive Claude sessions, not for the avatar.
        var accountOnly: Bool { name.hasPrefix("claude.ai ") }
        /// Knowledge connectors are allowed by default; other tool servers (debuggers, automation…) are opt-in.
        var isKnowledgeSource: Bool {
            name.range(of: #"(atlassian|jira|confluence|github|gitlab|bitbucket|notion|linear|slack|drive|docs|sharepoint|microsoft|outlook|figma|asana|clickup|monday)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
        }
        /// The prefix Claude Code gives this server's tools (non-alphanumerics become "_").
        var toolPrefix: String { "mcp__" + name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined() }
        var label: String {
            if name.hasPrefix("plugin:") { return name.split(separator: ":").last.map(String.init)?.capitalized ?? name }
            return name.replacingOccurrences(of: "claude.ai ", with: "")
        }
    }

    struct Preset: Identifiable {
        var id: String { name }
        let name: String
        let label: String
        let args: [String]
        let help: String
    }

    static let presets: [Preset] = [
        Preset(name: "atlassian", label: "Jira & Confluence (Atlassian)",
               args: ["mcp", "add", "--scope", "user", "--transport", "http", "atlassian", "https://mcp.atlassian.com/v1/mcp"],
               help: "Atlassian's official remote server. Sign in when Claude asks (run /mcp once in Terminal)."),
        Preset(name: "github", label: "GitHub (read-only, uses your gh login)",
               args: [],
               help: "GitHub's official MCP server, read-only: repos, files, issues, pull requests and Actions. Uses your existing `gh` sign-in."),
        Preset(name: "notion", label: "Notion",
               args: ["mcp", "add", "--scope", "user", "--transport", "http", "notion", "https://mcp.notion.com/mcp"],
               help: "Notion pages and databases."),
        Preset(name: "linear", label: "Linear",
               args: ["mcp", "add", "--scope", "user", "--transport", "http", "linear", "https://mcp.linear.app/mcp"],
               help: "Linear issues and projects."),
    ]

    init() {
        if let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode([KnowledgeSource].self, from: data) { sources = s }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(sources) { try? data.write(to: file, options: .atomic) }
    }

    // MARK: sources

    func addLocal(_ url: URL) {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let isRepo = FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
        let kind: KnowledgeSource.Kind = !isDir.boolValue ? .document : (isRepo ? .repository : .folder)
        let src = KnowledgeSource(kind: kind, name: url.lastPathComponent, localPath: url.path)
        sources.append(src)
        save()
        Task { await reindex(src.id) }
    }

    /// Clones a Git repository (GitHub, Bitbucket, Azure DevOps…) using your existing git credentials.
    func addRemoteRepo(_ remote: String) async {
        let trimmed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let name = URL(string: trimmed)?.deletingPathExtension().lastPathComponent ?? "repo"
        let dest = Paths.repos.appendingPathComponent(name)
        busy = true
        status = "Cloning \(trimmed)…"
        if !FileManager.default.fileExists(atPath: dest.path) {
            let r = await Shell.run("/usr/bin/git", ["clone", "--depth", "50", trimmed, dest.path])
            guard r.status == 0 else { status = "Clone failed: \(r.output.suffix(300))"; busy = false; return }
        }
        let src = KnowledgeSource(kind: .repository, name: name, localPath: dest.path, remoteURL: trimmed)
        sources.append(src)
        save()
        busy = false
        await reindex(src.id)
    }

    func toggle(_ id: UUID) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[i].enabled.toggle()
        save()
    }

    func setNotes(_ id: UUID, _ notes: String) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[i].notes = notes
        save()
    }

    func remove(_ id: UUID) {
        guard let src = sources.first(where: { $0.id == id }) else { return }
        store.remove(src)
        sources.removeAll { $0.id == id }
        save()
    }

    func reindex(_ id: UUID) async {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        busy = true
        var src = sources[i]
        if !src.remoteURL.isEmpty {
            status = "Pulling \(src.name)…"
            _ = await Shell.run("/usr/bin/git", ["-C", src.localPath, "pull", "--ff-only"])
        }
        let store = self.store
        let n = await Task.detached(priority: .utility) {
            await store.index(src) { msg in Task { @MainActor in self.status = msg } }
        }.value
        src.chunkCount = n
        src.lastIndexed = Date()
        Diagnostics.log("Indexed \(src.name): \(n) passages — \(status)")
        if let j = sources.firstIndex(where: { $0.id == id }) { sources[j] = src }
        save()
        busy = false
    }

    func reindexAll() async { for s in sources where s.enabled { await reindex(s.id) } }

    func context(for query: String) async -> String {
        KnowledgeStore.contextBlock(await store.search(query, sources: sources))
    }

    /// Same, but gives up after `seconds` (returns "") so a slow search never delays a reply.
    func context(for query: String, within seconds: Double) async -> String {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.context(for: query) }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? ""
        }
    }

    /// Folders Claude may read directly (enabled sources; documents contribute their folder).
    var readableDirectories: [String] {
        Array(Set(sources.filter(\.enabled).map { $0.kind == .document ? URL(fileURLWithPath: $0.localPath).deletingLastPathComponent().path : $0.localPath }))
    }

    // MARK: MCP connectors (configured in your Claude Code user settings, shared with the CLI)

    func refreshMCP() async {
        guard let claude = claudePath() else { mcpServers = []; return }
        let r = await Shell.run(claude, ["mcp", "list"], cwd: Paths.workspace)
        var list: [MCPServer] = []
        for line in r.output.split(whereSeparator: \.isNewline) {
            let s = String(line)
            // "NAME: URL-or-command - status"; names can contain spaces and colons (claude.ai X, plugin:a:b).
            guard !s.hasPrefix("Checking"), let sep = s.range(of: ": ") else { continue }
            let name = String(s[..<sep.lowerBound]).trimmingCharacters(in: .whitespaces)
            let detail = String(s[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !detail.isEmpty else { continue }
            // Local (stdio) servers show "Not checked" outside a trusted folder; they start fine for the avatar.
            let notChecked = detail.localizedCaseInsensitiveContains("not checked")
            let connected = notChecked || (detail.contains("✓") || detail.contains("✔")) || (detail.localizedCaseInsensitiveContains("connected") && !detail.localizedCaseInsensitiveContains("not"))
            let needsAuth = detail.localizedCaseInsensitiveContains("needs authentication")
            if detail.localizedCaseInsensitiveContains("not configured") { continue }
            list.append(MCPServer(name: name, detail: detail, connected: connected, needsAuth: needsAuth))
        }
        let before = Set(usableServers.map(\.name))
        mcpServers = list
        if Set(usableServers.map(\.name)) != before { onConnectorsChanged?() }
    }

    func addPreset(_ p: Preset) async {
        guard let claude = claudePath() else { status = "Claude CLI not found."; return }
        if p.name == "github" { await addGitHub(claude: claude); return }
        status = "Adding \(p.label)…"
        let r = await Shell.run(claude, p.args)
        status = r.status == 0 ? "\(p.label) added. If it needs sign-in, use “Sign in to connectors”." : "Couldn't add: \(r.output.suffix(300))"
        await refreshMCP()
    }

    /// GitHub: installs GitHub's MCP server (Homebrew) and registers it read-only. A small launcher asks `gh` for the
    /// token each time it starts, so the token is never stored in Claude's config.
    private func addGitHub(claude: String) async {
        busy = true
        defer { busy = false }
        guard let gh = Shell.which("gh"), await Shell.run(gh, ["auth", "status"]).status == 0 else {
            status = "Sign in to GitHub first: run `gh auth login` in Terminal (brew install gh if needed)."
            return
        }
        if Shell.which("github-mcp-server") == nil {
            guard let brew = Shell.which("brew") else { status = "Install Homebrew first (brew.sh)."; return }
            status = "Installing GitHub's MCP server…"
            let r = await Shell.run(brew, ["install", "github-mcp-server"])
            guard r.status == 0 else { status = "Couldn't install github-mcp-server: \(r.output.suffix(200))"; return }
        }
        guard let bundled = Bundle.main.url(forResource: "github-mcp", withExtension: "sh", subdirectory: "Engine") else { return }
        let dir = Paths.ensure(Paths.support.appendingPathComponent("bin", isDirectory: true))
        let launcher = dir.appendingPathComponent("github-mcp.sh")
        try? FileManager.default.removeItem(at: launcher)
        try? FileManager.default.copyItem(at: bundled, to: launcher)
        _ = await Shell.run("/bin/chmod", ["+x", launcher.path])
        _ = await Shell.run(claude, ["mcp", "remove", "github", "--scope", "user"])
        let r = await Shell.run(claude, ["mcp", "add", "--scope", "user", "github", "--", launcher.path])
        status = r.status == 0 ? "GitHub added (read-only)." : "Couldn't add GitHub: \(r.output.suffix(300))"
        await refreshMCP()
    }

    func addCustomMCP(name: String, url: String) async {
        guard let claude = claudePath(), !name.isEmpty, !url.isEmpty else { return }
        let r = await Shell.run(claude, ["mcp", "add", "--scope", "user", "--transport", "http", name, url])
        status = r.status == 0 ? "\(name) added." : "Couldn't add: \(r.output.suffix(300))"
        await refreshMCP()
    }

    /// Opens Terminal with Claude Code's /mcp screen, where OAuth sign-in for connectors happens.
    /// Servers the avatar can actually use (signed in, and not account-only connectors).
    var usableServers: [MCPServer] { mcpServers.filter { $0.connected && !$0.accountOnly } }

    func openMCPSignIn() {
        guard let claude = claudePath() else { return }
        let script = "tell application \"Terminal\" to do script \"cd ~ && '\(claude)' /mcp\"\ntell application \"Terminal\" to activate"
        NSAppleScript(source: script)?.executeAndReturnError(nil)
    }
}
