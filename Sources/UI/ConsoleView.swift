import SwiftUI

/// The live monitor: the meeting as the avatar sees it, what the avatar sends, the running transcript,
/// and controls to steer, correct, approve or take over.
struct ConsoleView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var agent: MeetingAgent
    @EnvironmentObject var pipeline: SpeechPipeline
    @EnvironmentObject var listener: SpeechListener
    @EnvironmentObject var share: WorkShare
    @State private var note = ""

    var body: some View {
        if agent.phase == .idle {
            ContentUnavailableView {
                Label("No meeting", systemImage: "video.slash")
            } description: {
                Text("When the avatar joins a meeting, you can watch and steer it here.")
            }
        } else {
            HSplitView {
                VStack(spacing: 10) {
                    header
                    shareBanner
                    ZStack(alignment: .bottomTrailing) {
                        Group {
                            if let img = agent.monitorImage {
                                Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                            } else {
                                RoundedRectangle(cornerRadius: 12).fill(.black.opacity(0.85))
                                    .overlay(Text("Waiting for the meeting window…").foregroundStyle(.secondary))
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        AvatarPreview(engine: app.avatar)
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .frame(width: 240)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.3)))
                            .padding(10)
                    }
                    .frame(minHeight: 280)
                    TurnAwareness(watcher: agent.watcher)
                    controls
                    if !agent.drafts.isEmpty { draftsView }
                    noteBox
                    Spacer(minLength: 0)
                }
                .padding()
                .frame(minWidth: 520)

                VStack(alignment: .leading, spacing: 0) {
                    transcriptView
                    if !agent.liveNotes.isEmpty {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Notes so far").font(.headline)
                                ForEach(Array(agent.liveNotes.enumerated()), id: \.offset) { _, n in Text("• \(n)").font(.callout).textSelection(.enabled) }
                            }.padding()
                        }
                        .frame(maxHeight: 180)
                    }
                    if !agent.brief.isEmpty || !agent.summary.isEmpty {
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(agent.summary.isEmpty ? "Private brief" : "Summary").font(.headline)
                                Text(agent.summary.isEmpty ? agent.brief : agent.summary).font(.callout).textSelection(.enabled)
                                if !agent.summary.isEmpty { Button("Open saved summary") { agent.openSummary() } }
                            }.padding()
                        }
                        .frame(maxHeight: 220)
                    }
                }
                .frame(minWidth: 340)
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(agent.meeting?.title ?? "Meeting").font(.title3.bold())
                HStack(spacing: 6) {
                    StatusPill(text: phaseText, color: agent.phase == .live ? .red : .secondary)
                    if agent.disclose { StatusPill(text: "AI disclosed", color: .teal) }
                    if agent.takenOver { StatusPill(text: "You have the floor", color: .purple) }
                    if pipeline.isSpeaking { StatusPill(text: "Speaking", color: .teal) }
                    if !agent.activity.isEmpty { StatusPill(text: agent.activity, color: .orange) }
                }
            }
            Spacer()
            if agent.isActive {
                Button(role: .destructive) { Task { await agent.leave() } } label: { Label("Leave", systemImage: "phone.down.fill") }
                    .buttonStyle(.borderedProminent).tint(.red)
            }
        }
    }

    private var phaseText: String {
        switch agent.phase {
        case .idle: return "Idle"
        case .preparing: return "Preparing"
        case .joining: return "Joining"
        case .live: return "Live"
        case .ending: return "Wrapping up"
        case .ended: return "Ended"
        }
    }

    private var controls: some View {
        HStack {
            if agent.takenOver {
                Button { agent.handBack() } label: { Label("Hand back to avatar", systemImage: "person.crop.circle.badge.checkmark") }
                    .buttonStyle(.borderedProminent)
            } else {
                Button { agent.takeOver() } label: { Label("Take over", systemImage: "person.fill.turn.right") }
                    .buttonStyle(.borderedProminent).tint(.purple)
                    .help("Your real camera and microphone go into the call; the avatar keeps listening.")
            }
            Button { agent.stopTalking() } label: { Label("Hush", systemImage: "speaker.slash.fill") }
                .disabled(!pipeline.isSpeaking && agent.thinking.isEmpty)
            Toggle("Pause replies", isOn: $agent.paused).toggleStyle(.switch)
            Toggle("Approve before speaking", isOn: $agent.holdForApproval).toggleStyle(.switch)
            Spacer()
        }
        .disabled(!agent.isActive)
    }

    private var draftsView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Waiting for your OK").font(.headline)
            ForEach(Array(agent.drafts.enumerated()), id: \.offset) { i, d in
                HStack(alignment: .top) {
                    Text(d).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Say it") { agent.approveDraft(i) }.buttonStyle(.borderedProminent)
                    Button("Edit") { note = d; agent.discardDraft(i) }
                    Button("Drop") { agent.discardDraft(i) }
                }
                .padding(8).background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var noteBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !agent.thinking.isEmpty {
                Text(agent.thinking).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            }
            TextField("Steer the avatar: a private note, a correction, or exact words to say", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...4)
                .onSubmit { agent.addNote(note); note = "" }
            HStack {
                Button("Add note") { agent.addNote(note); note = "" }
                    .help("Taken into account on its next turn.")
                Button("Remember") { agent.rememberNote(note); note = "" }
                    .help("Saves this to the avatar's memory: it follows it in this meeting and future ones")
                Button("Correct now") { agent.correct(note); note = "" }
                    .help("Stops it mid-sentence and has it correct itself.")
                Button("Say exactly this") { agent.sayVerbatim(note); note = "" }
                    .buttonStyle(.borderedProminent)
                Spacer()
            }
            .disabled(note.trimmingCharacters(in: .whitespaces).isEmpty || !agent.isActive)
            if !listener.partial.isEmpty {
                Text("Hearing: \(listener.partial)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var transcriptView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(agent.transcript) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(agent.label(line.speaker)).font(.caption.bold()).foregroundStyle(color(line.speaker))
                                Text(line.time, style: .time).font(.caption2).foregroundStyle(.tertiary)
                            }
                            Text(line.text).font(line.speaker == .system ? .caption : .callout)
                                .foregroundStyle(line.speaker == .system ? .secondary : .primary)
                                .textSelection(.enabled)
                        }
                        .id(line.id)
                    }
                }
                .padding()
            }
            .onChange(of: agent.transcript) { _, t in if let last = t.last { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
    }

    private func color(_ s: TranscriptLine.Speaker) -> Color {
        switch s {
        case .participants: return .blue
        case .avatar: return .teal
        case .owner: return .purple
        case .system: return .secondary
        }
    }

    @ViewBuilder private var shareBanner: some View {
        if let req = agent.shareRequest {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share the work view of “\(req.title)”?").font(.headline)
                    Text("“\(req.asked.prefix(140))” — only that task's editor window or activity log is shown.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("Not now") { agent.declineShare() }
                Button("Share it") { agent.approveShare() }.buttonStyle(.borderedProminent)
            }
            .padding(10)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        } else if share.isSharing {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.red)
                Text("Showing “\(share.taskTitle)” — \(share.showing)").font(.callout.weight(.medium))
                Spacer()
                Button("Stop sharing") { agent.stopShare(reason: "you stopped it") }
            }
            .padding(10)
            .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Whose turn it is, as the avatar understands it from what's said and what's on the shared screen.
private struct TurnAwareness: View {
    @EnvironmentObject var agent: MeetingAgent
    @ObservedObject var watcher: ScreenWatcher

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(color)
                Text(agent.turnStatus).font(.callout.weight(.medium))
                Spacer()
            }
            HStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle").foregroundStyle(.secondary)
                Text(watcher.reading.summary).font(.caption).foregroundStyle(.secondary)
                if !watcher.ownerTickets.isEmpty {
                    Text("· knows your \(watcher.ownerTickets.count) tickets").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "person.2").foregroundStyle(.secondary)
                Text(peopleText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $agent.oneOnOneOverride) {
                    Text("Auto").tag(Bool?.none)
                    Text("One-on-one").tag(Bool?.some(true))
                    Text("Group").tag(Bool?.some(false))
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 240)
                .help("One-on-one: replies without waiting for your name. Group: waits to be addressed. Auto: decides from the people on screen.")
            }
            if let remark = agent.ambiguousRemark {
                HStack {
                    Text("“\(remark.prefix(90))” — was that meant for you?").font(.callout)
                    Spacer()
                    Button("Answer") { agent.answerAmbiguous() }.buttonStyle(.borderedProminent)
                    Button("Not me") { agent.dismissAmbiguous() }
                }
                .padding(8)
                .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private var peopleText: String {
        let mode = agent.isOneOnOne ? "one-on-one: it replies without your name" : "waits for your name"
        var t: String
        switch watcher.othersInCall {
        case .none: t = "Can't tell yet how many people are in the call — \(mode)"
        case .some(let n): t = "\(n) other \(n == 1 ? "person" : "people") in the call — \(mode)"
        }
        if let d = watcher.namesakeInCall { t += " · another \(d.split(separator: " ").first ?? "") is here (\(d)): needs your full name" }
        return t
    }

    private var icon: String {
        if agent.ambiguousRemark != nil { return "questionmark.circle.fill" }
        switch watcher.reading.focus {
        case .owner: return "person.crop.circle.badge.checkmark"
        case .someoneElse: return "person.crop.circle.badge.xmark"
        case .none: return "ear"
        }
    }

    private var color: Color {
        if agent.ambiguousRemark != nil { return .orange }
        switch watcher.reading.focus {
        case .owner: return .green
        case .someoneElse: return .secondary
        case .none: return .blue
        }
    }
}
