import SwiftUI

@main
struct DanielAvatarApp: App {
    @StateObject private var app = AppModel()

    var body: some Scene {
        WindowGroup("DanielAvatar") {
            RootView()
                // Every text field gets a visible box (forms otherwise show fields as bare text).
                .textFieldStyle(.roundedBorder)
                .environmentObject(app)
                .environmentObject(app.talk)
                .environmentObject(app.meetingAgent)
                .environmentObject(app.knowledge)
                .environmentObject(app.calendar)
                .environmentObject(app.pipeline)
                .environmentObject(app.engine)
                .environmentObject(app.voice)
                .environmentObject(app.voiceLab)
                .environmentObject(app.faceLab)
                .environmentObject(app.training)
                .environmentObject(app.performance)
                .environmentObject(app.tasks)
                .environmentObject(app.memory)
                .environmentObject(app.workShare)
                .environmentObject(app.history)
                .environmentObject(app.listener)
                .frame(minWidth: 1060, minHeight: 700)
                .task { await app.onLaunch() }
                // Coming back from signing in to a connector in Terminal: pick it up.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    Task { await app.knowledge.refreshMCP() }
                }
                // Nobody watching and no meeting: pause the live face to save memory, power and heat.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in app.updateLivePause(visible: false) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in app.updateLivePause(visible: true) }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in app.updateLivePause(visible: false) }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in app.updateLivePause(visible: true) }
                // danielavatar://talk?text=Hello — send a message from Shortcuts, scripts or tests.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])   // reuse this window for danielavatar:// links
                .onOpenURL { url in
                    // danielavatar://join-now — take over the Teams meeting that's open on this Mac.
                    if url.host == "join-now" { Task { await app.joinCurrentMeeting() }; return }
                    guard url.host == "talk", let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "text" })?.value else { return }
                    app.talk.send(text)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in app.meetingAgent.restoreAudioOnQuit(); app.engine.stop() }
        }
        .handlesExternalEvents(matching: ["*"])
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

enum AppSection: String, CaseIterable, Identifiable {
    case talk = "Talk", meetings = "Meetings", console = "Live Console", knowledge = "Knowledge", avatar = "Avatar & Voice", training = "Training", tasks = "Tasks", history = "History", persona = "Persona", setup = "Setup"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .talk: return "bubble.left.and.text.bubble.right"
        case .meetings: return "calendar"
        case .console: return "dot.radiowaves.left.and.right"
        case .knowledge: return "books.vertical"
        case .avatar: return "person.crop.square.badge.camera"
        case .training: return "figure.wave"
        case .tasks: return "hammer"
        case .history: return "clock.arrow.circlepath"
        case .persona: return "person.text.rectangle"
        case .setup: return "checklist"
        }
    }
}

struct RootView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var agent: MeetingAgent
    @State private var section: AppSection = .talk

    var body: some View {
        NavigationSplitView {
            List(AppSection.allCases, selection: $section) { s in
                HStack {
                    Label(s.rawValue, systemImage: s.icon)
                    Spacer()
                    if s == .training { LearningBadge() }
                    if s == .tasks { TasksBadge() }
                    if s == .console, agent.isActive {
                        Circle().fill(.red).frame(width: 8, height: 8)
                    }
                    if s == .setup, app.checks.contains(where: { !$0.ok }) {
                        Text("\(app.checks.filter { !$0.ok }.count)").font(.caption2.monospacedDigit())
                            .padding(.horizontal, 5).background(.orange.opacity(0.25), in: Capsule())
                    }
                }
                .tag(s)
            }
            .safeAreaInset(edge: .bottom) { LearningFooter() }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            Group {
                switch section {
                case .talk: TalkView()
                case .meetings: MeetingsView(openConsole: { section = .console })
                case .console: ConsoleView()
                case .knowledge: KnowledgeView()
                case .avatar: AvatarVoiceView()
                case .training: TrainingView()
                case .tasks: TasksView()
                case .history: HistoryView()
                case .persona: PersonaView()
                case .setup: SetupView()
                }
            }
            .navigationTitle(section.rawValue)
        }
        .onChange(of: agent.phase) { _, phase in
            if phase == .preparing { section = .console }
        }
    }
}

/// Live view of the avatar exactly as the virtual camera sends it.
struct AvatarPreview: NSViewRepresentable {
    let engine: AvatarEngine
    /// Fill the whole view (cropping the edges) instead of letterboxing.
    var fill = false

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        let layer = CALayer()
        layer.contentsGravity = fill ? .resizeAspectFill : .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        layer.cornerRadius = 12
        layer.masksToBounds = true
        v.layer = layer
        engine.attachPreview(layer)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct StatusPill: View {
    let text: String
    var color: Color = .secondary
    var body: some View {
        Text(text).font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule()).foregroundStyle(color)
    }
}
