import SwiftUI

/// Work the avatar is doing for you (usually asked for in a meeting), each in its own Claude session on this Mac.
struct TasksView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var tasks: WorkTasks
    @State private var selection: UUID?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                if tasks.items.isEmpty {
                    Text("No tasks yet. When someone in a meeting asks you to work on something, the avatar starts it here (on a new local branch, never pushed) and keeps you posted.")
                        .foregroundStyle(.secondary).padding(.vertical, 6)
                }
                ForEach(tasks.items) { t in
                    HStack(spacing: 10) {
                        StateDot(state: t.state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.title).font(.headline).lineLimit(2)
                            Text("\(t.source) · \(t.created.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(t.id)
                }
            }
            .frame(minWidth: 260, idealWidth: 300)

            Group {
                if let id = selection, let t = tasks.items.first(where: { $0.id == id }) {
                    TaskDetail(item: t)
                } else {
                    ContentUnavailableView("Select a task", systemImage: "hammer", description: Text("See what the avatar is doing, add details, or continue the session yourself."))
                }
            }
            .frame(minWidth: 420)
        }
        .onAppear { if selection == nil { selection = tasks.items.first?.id } }
    }
}

private struct StateDot: View {
    let state: WorkTasks.Item.State
    var body: some View {
        Group {
            switch state {
            case .running: ProgressView().controlSize(.small)
            case .proposed: Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
            }
        }
        .frame(width: 18)
    }
}

private struct TaskDetail: View {
    @EnvironmentObject var tasks: WorkTasks
    @EnvironmentObject var share: WorkShare
    @EnvironmentObject var memory: AvatarMemory
    @EnvironmentObject var agent: MeetingAgent
    let item: WorkTasks.Item
    @State private var reply = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.title3.weight(.semibold))
                    Text("Asked in \(item.source)").font(.callout).foregroundStyle(.secondary)
                    if let b = item.branch { Text("Branch \(b)\(item.repoPath.map { " · \($0)" } ?? "")").font(.caption.monospaced()).foregroundStyle(.secondary) }
                    else if let dir = item.workingDirectory { Text(dir).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
                Spacer()
                switch item.state {
                case .proposed:
                    Button("Start") { tasks.start(item.id) }.buttonStyle(.borderedProminent)
                case .running:
                    if share.taskID == item.id {
                        Button { agent.stopShare(reason: "you stopped it") } label: { Label("Stop showing", systemImage: "rectangle.slash") }
                    } else {
                        Button { agent.shareNow(item) } label: { Label("Show work view", systemImage: "rectangle.on.rectangle") }
                            .help("Puts this task's editor window (or activity log) in the avatar's camera, with the avatar in the corner")
                    }
                    Button("Stop") { tasks.stop(item.id) }
                default:
                    EmptyView()
                }
                if item.branch != nil, item.repoPath != nil, item.state != .running {
                    if let pr = item.prURL, let url = URL(string: pr) {
                        Link(destination: url) { Label("Open pull request", systemImage: "arrow.up.right.square") }
                    } else {
                        Button { Task { await tasks.publish(item.id) } } label: { Label("Publish to GitHub", systemImage: "arrow.up.circle") }
                            .help("Pushes \(item.branch ?? "") and opens a draft pull request")
                    }
                }
                if item.sessionID != nil {
                    Button { tasks.openInTerminal(item.id) } label: { Label("Continue in Terminal", systemImage: "terminal") }
                        .help("Opens this exact Claude session (claude --resume) so you can talk to it directly")
                }
                Menu { Button("Remove", role: .destructive) { tasks.dismiss(item.id) } } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            GroupBox("Request") { Text(item.request).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            Text("Progress").font(.headline)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(item.log) { line in
                            HStack(alignment: .top, spacing: 8) {
                                Text(line.time.formatted(date: .omitted, time: .shortened)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(line.text).font(line.isTool ? .caption : .callout).foregroundStyle(line.isTool ? .secondary : .primary)
                                    .textSelection(.enabled)
                            }
                            .id(line.id)
                        }
                    }
                    .padding(8)
                }
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: item.log.count) { _, _ in if let last = item.log.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
            HStack {
                TextField("Add details or feedback for this task…", text: $reply, axis: .vertical).lineLimit(1...4)
                Button("Send") { tasks.reply(item.id, reply); reply = "" }
                    .disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty || item.state == .proposed)
                Button("Send & remember") {
                    memory.add(reply, scope: .work, source: "tasks")
                    if item.state != .proposed { tasks.reply(item.id, reply) }
                    reply = ""
                }
                .disabled(reply.trimmingCharacters(in: .whitespaces).count < 4)
                .help("Also saves it to the avatar's memory, so future work follows it too")
            }
            Text("Works with rig (or on a new local branch), and never pushes, merges or deploys by itself. Publish to GitHub when you're happy. Continue in Terminal, or pick the work up in Claude desktop with rig from its handoff.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }
}

struct TasksBadge: View {
    @EnvironmentObject var tasks: WorkTasks
    var body: some View {
        if !tasks.running.isEmpty {
            ProgressView().controlSize(.mini)
        } else if !tasks.proposed.isEmpty {
            Text("\(tasks.proposed.count)").font(.caption2.monospacedDigit())
                .padding(.horizontal, 5).background(.orange.opacity(0.25), in: Capsule())
        }
    }
}
