import SwiftUI
import UniformTypeIdentifiers

struct KnowledgeView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var knowledge: KnowledgeManager
    @State private var repoURL = ""
    @State private var importing = false
    @State private var customName = ""
    @State private var customURL = ""
    @State private var testQuery = ""
    @State private var testHits: [KnowledgeHit] = []

    var body: some View {
        Form {
            Section {
                if knowledge.sources.isEmpty {
                    Text("Add the folders, documents and code repositories that explain your business. They're indexed on this Mac, and Claude can read them directly when answering.")
                        .foregroundStyle(.secondary)
                }
                ForEach(knowledge.sources) { src in SourceRow(source: src) }
                HStack {
                    Button { importing = true } label: { Label("Add folder or file…", systemImage: "folder.badge.plus") }
                    Spacer()
                    TextField("Git URL (GitHub, Bitbucket, Azure DevOps…)", text: $repoURL).frame(maxWidth: 320)
                    Button("Clone") { Task { await knowledge.addRemoteRepo(repoURL); repoURL = "" } }
                        .disabled(repoURL.isEmpty || knowledge.busy)
                }
                if !knowledge.status.isEmpty {
                    HStack {
                        if knowledge.busy { ProgressView().controlSize(.small) }
                        Text(knowledge.status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Folders, documents & repositories") }

            Section {
                Text("Live sources come in through Claude's connectors (MCP). They're shared with your Claude Code CLI and use your own sign-ins; nothing extra to pay for. Connectors set up in your claude.ai account only work in Claude's own apps, so add them here too.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(knowledge.mcpServers.filter { !$0.accountOnly }) { s in
                    HStack {
                        Image(systemName: s.connected ? "checkmark.circle.fill" : "exclamationmark.circle").foregroundStyle(s.connected ? .green : .orange)
                        VStack(alignment: .leading) {
                            Text(s.label).font(.headline)
                            Text(s.connected ? "Signed in — the avatar can use it" : (s.needsAuth ? "Needs sign-in: click “Sign in to connectors…”, pick it, and choose Authenticate" : s.detail))
                                .font(.caption).foregroundStyle(s.connected ? Color.secondary : Color.orange).lineLimit(2)
                        }
                        Spacer()
                        Toggle("Avatar may use", isOn: Binding(
                            get: { app.mcpAllowed(s) },
                            set: { on in
                                var set = app.settings.enabledMCPServers.isEmpty ? knowledge.mcpServers.filter { app.mcpAllowed($0) }.map(\.name) : app.settings.enabledMCPServers
                                if on { if !set.contains(s.name) { set.append(s.name) } } else { set.removeAll { $0 == s.name } }
                                app.settings.enabledMCPServers = set
                                app.talk.restartQuietly()
                            })).toggleStyle(.switch).controlSize(.small)
                    }
                }
                HStack {
                    Menu("Add connector") {
                        ForEach(KnowledgeManager.presets) { p in
                            Button(p.label) { Task { await knowledge.addPreset(p) } }
                        }
                    }
                    .fixedSize()
                    Button("Sign in to connectors…") { knowledge.openMCPSignIn() }
                    Button { Task { await knowledge.refreshMCP() } } label: { Image(systemName: "arrow.clockwise") }
                    Spacer()
                }
                HStack {
                    TextField("Name", text: $customName).frame(width: 140)
                    TextField("Remote MCP server URL", text: $customURL)
                    Button("Add") { Task { await knowledge.addCustomMCP(name: customName, url: customURL); customName = ""; customURL = "" } }
                        .disabled(customName.isEmpty || !customURL.hasPrefix("http"))
                }
                Toggle("Allow web search", isOn: $app.settings.allowWebSearch)
            } header: { Text("Connected tools (Jira, GitHub, Confluence…)") }

            Section {
                HStack {
                    TextField("Try a question to see what the index finds", text: $testQuery)
                        .onSubmit { Task { testHits = await knowledge.store.search(testQuery, sources: knowledge.sources) } }
                    Button("Search") { Task { testHits = await knowledge.store.search(testQuery, sources: knowledge.sources) } }
                }
                ForEach(Array(testHits.enumerated()), id: \.offset) { _, h in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(h.source) › \(h.path)").font(.caption.bold())
                        Text(h.text.prefix(240)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Test the index") }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder, .item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach { knowledge.addLocal($0) } }
        }
    }
}

struct SourceRow: View {
    @EnvironmentObject var knowledge: KnowledgeManager
    let source: KnowledgeSource
    @State private var notes = ""

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: source.kind == .repository ? "chevron.left.forwardslash.chevron.right" : source.kind == .folder ? "folder" : "doc.text")
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).font(.headline)
                Text(source.remoteURL.isEmpty ? source.localPath : source.remoteURL).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                TextField("What is this? (helps the avatar)", text: $notes, onCommit: { knowledge.setNotes(source.id, notes) })
                    .textFieldStyle(.plain).font(.caption)
                Text(source.lastIndexed.map { "\(source.chunkCount) passages · indexed \($0.formatted(.relative(presentation: .named)))" } ?? "Not indexed yet")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { source.enabled }, set: { _ in knowledge.toggle(source.id) })).toggleStyle(.switch).labelsHidden()
            Button { Task { await knowledge.reindex(source.id) } } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                .buttonStyle(.borderless).help("Re-index (and pull, for cloned repos)")
            Button(role: .destructive) { knowledge.remove(source.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
        }
        .onAppear { notes = source.notes }
    }
}
