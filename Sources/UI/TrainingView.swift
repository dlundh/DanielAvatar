import SwiftUI
import UniformTypeIdentifiers

/// Where the owner teaches the avatar: guided recording sessions, imports, what it has learned, and a portable
/// profile that carries everything to another Mac or a future avatar model.
struct TrainingView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var studio: TrainingStudio
    @State private var importing = false
    @State private var importAs = "mixed"
    @State private var consent = false
    @State private var exporting = false
    @State private var importingProfile = false
    @State private var includeRecordings = true

    var body: some View {
        Form {
            if studio.recordingKind != nil {
                RecordingPanel()
            } else {
                LearningCard()
                ProgressSection()
                learnedSection
                suggestionsSection
                sessionsSection
                importSection
                recordingsSection
                profileSection
            }
        }
        .formStyle(.grouped)
        .onAppear { studio.reload(); studio.processPending() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .audio], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { studio.importFiles(urls, as: importAs) }
        }
        .fileImporter(isPresented: $importingProfile, allowedContentTypes: [.zip]) { r in
            if case .success(let url) = r { Task { await studio.importProfile(url) } }
        }
        .fileExporter(isPresented: $exporting, document: EmptyZip(), contentType: .zip,
                      defaultFilename: "\(app.settings.ownerName.isEmpty ? "My" : app.settings.ownerName) avatar profile") { r in
            if case .success(let url) = r { Task { _ = await studio.exportProfile(to: url, includeRecordings: includeRecordings) } }
        }
    }

    // MARK: sections

    private var learnedSection: some View {
        Section {
            if let lib = studio.library, lib.totalSeconds > 0 {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow { Text("Learned from").foregroundStyle(.secondary); Text("\(TrainingStudio.minutes(lib.totalSeconds)) of recordings") }
                    GridRow { Text("Listening").foregroundStyle(.secondary); Text(lib.listenSeconds > 0 ? "\(TrainingStudio.minutes(lib.listenSeconds)) of your own idle and listening motion" : "Not yet — uses generic motion").foregroundStyle(lib.listenSeconds > 0 ? Color.primary : Color.orange) }
                    GridRow { Text("Talking").foregroundStyle(.secondary); Text(lib.talkSeconds > 0 ? "\(TrainingStudio.minutes(lib.talkSeconds)) of brow and head movement while speaking" : "Not yet").foregroundStyle(lib.talkSeconds > 0 ? Color.primary : Color.orange) }
                    GridRow { Text("Reactions").foregroundStyle(.secondary); Text(lib.reactions > 0 ? "\(lib.reactions) of your own nods to use while listening" : "Not yet (comes from listening material)") }
                    GridRow { Text("Expressions").foregroundStyle(.secondary); Text(lib.expressions.isEmpty ? "Not yet" : lib.expressions.keys.sorted().joined(separator: ", ")) }
                    if let b = lib.blinksPerMinute { GridRow { Text("Blinking").foregroundStyle(.secondary); Text("Your rate: \(Int(b.rounded())) per minute") } }
                }
                .font(.callout)
            } else {
                Text("Your avatar currently moves with the model's generic motion. Record a few short sessions below and it learns how *you* listen, react, talk and express yourself. Everything stays on this Mac.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                if studio.building { ProgressView().controlSize(.small); Text("Updating the avatar…").font(.caption) }
                Text(studio.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Rebuild") { Task { await studio.rebuild() } }.disabled(studio.building)
            }
        } header: { Text("What your avatar has learned") }
    }

    private var suggestionsSection: some View {
        Section {
            ForEach(studio.suggestions(hasVoiceProfile: app.settings.voiceProfile != nil).prefix(3)) { s in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: s.kind.icon).font(.title3).frame(width: 28).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.kind.title).font(.headline)
                        Text(s.why).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if s.kind == .imported {
                        Button("Import…") { importing = true }.disabled(!consent)
                    } else {
                        Button("Record") { Task { await studio.begin(s.kind) } }.buttonStyle(.borderedProminent)
                    }
                }
            }
        } header: { Text("Recommended next") }
    }

    private var sessionsSection: some View {
        Section {
            ForEach([TrainingStudio.Kind.listening, .talking, .expressions, .reading, .freestyle]) { k in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: k.icon).font(.title3).frame(width: 28).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(k.title).font(.headline)
                            Text(studio.duration(for: k).map { "about \(Int(($0 / 60).rounded(.up))) min" } ?? "as long as you like")
                                .font(.caption).foregroundStyle(.secondary)
                            let n = studio.sessions.filter { $0.kind == k && $0.state == "done" }.count
                            if n > 0 { Text("· recorded \(n)×").font(.caption).foregroundStyle(.green) }
                        }
                        Text(k.teaches).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Record") { Task { await studio.begin(k) } }
                }
            }
            Text("Tips: face a window or a lamp, sit where you'd sit for a call, and wear what you usually wear. Do a session again any time — more and more varied material keeps improving the avatar.")
                .font(.caption).foregroundStyle(.secondary)
        } header: { Text("Guided sessions") }
    }

    private var importSection: some View {
        Section {
            Text("Already have videos of yourself — recorded meetings, talks, video messages? Import them. Only material of you is used; other people in the frame are ignored when your face is the main one, but it works best with just you.")
                .font(.callout).foregroundStyle(.secondary)
            Picker("Mostly", selection: $importAs) {
                Text("Mixed (meetings, calls)").tag("mixed")
                Text("Me listening").tag("listening")
                Text("Me talking").tag("talking")
                Text("My voice (audio)").tag("voice")
            }
            .pickerStyle(.segmented)
            Toggle(TrainingStudio.consentText, isOn: $consent)
            HStack {
                Button { importing = true } label: { Label("Import videos or audio…", systemImage: "square.and.arrow.down") }
                    .disabled(!consent)
                Text("Copies are kept in the avatar's library; your originals aren't changed.").font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Add your own recordings") }
    }

    private var recordingsSection: some View {
        Section {
            if studio.sessions.isEmpty {
                Text("No recordings yet.").foregroundStyle(.secondary)
            }
            ForEach(studio.sessions) { s in SessionRow(session: s) }
        } header: { Text("Your recordings") }
    }

    private var profileSection: some View {
        Section {
            Text("Your avatar profile is everything the avatar has learned: the motion data, your voice material and (optionally) the original recordings. Export it to back it up, move to another Mac, or re-train a future, better avatar model from the same material.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Include the original recordings (larger, but lets future models re-learn from scratch)", isOn: $includeRecordings)
            HStack {
                Button { exporting = true } label: { Label("Export profile…", systemImage: "square.and.arrow.up") }
                Button { importingProfile = true } label: { Label("Import profile…", systemImage: "square.and.arrow.down.on.square") }
            }
        } header: { Text("Portable avatar profile") }
    }
}

/// Shows, in plain terms, what the Mac is learning right now and when it will be done.
struct LearningCard: View {
    @EnvironmentObject var studio: TrainingStudio

    var body: some View {
        if let a = studio.activity {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: "brain.head.profile").font(.title2).foregroundStyle(.tint)
                            .symbolEffect(.pulse, options: .repeating)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Learning from “\(a.title)”").font(.headline)
                            Text(a.stage).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(Int((a.progress * 100).rounded()))%").font(.title2.monospacedDigit().weight(.semibold))
                    }
                    ProgressView(value: a.progress).progressViewStyle(.linear).tint(.accentColor)
                    HStack {
                        if let eta = a.eta { Label("This recording: \(TrainingStudio.clock(eta)) left", systemImage: "clock") }
                        if a.queuedAfter > 0 { Text("· then \(a.queuedAfter) more") }
                        Spacer()
                        if let total = a.totalETA {
                            Text("Your Mac is free again in \(TrainingStudio.clock(total))").fontWeight(.medium)
                        }
                    }
                    .font(.callout)
                    HStack {
                        Text("This runs in the background at low priority. The app stays usable; the Mac may feel a little slower until it finishes.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { studio.pause() } label: { Label("Pause learning", systemImage: "pause.fill") }
                    }
                }
                .padding(.vertical, 4)
            } header: { Text("Learning now") }
        } else if studio.paused {
            Section {
                HStack {
                    Image(systemName: "pause.circle").font(.title2).foregroundStyle(.orange)
                    VStack(alignment: .leading) {
                        Text(studio.heldForPerformance ? "Learning is paused to keep your avatar smooth" : "Learning is paused").font(.headline)
                        Text(studio.heldForPerformance
                             ? "\(TrainingStudio.minutes(studio.pendingSeconds)) of recordings are waiting. It continues by itself once the Mac has room."
                             : "\(TrainingStudio.minutes(studio.pendingSeconds)) of recordings are waiting. Your Mac is free.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { studio.resume() } label: { Label("Resume", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
                }
            } header: { Text("Learning now") }
        } else if !studio.sessions.isEmpty, studio.sessions.allSatisfy({ $0.state == "done" || $0.state == "failed" || $0.excluded }) {
            Section {
                Label("All your recordings are learned and in use. Your Mac isn't doing any extra work.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } header: { Text("Learning now") }
        }
    }
}

/// Level, XP and unlocks: a game of teaching your avatar.
struct ProgressSection: View {
    @EnvironmentObject var app: AppModel

    var body: some View {
        let p = app.progress
        Section {
            HStack(alignment: .center, spacing: 18) {
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 8)
                    Circle().trim(from: 0, to: p.fractionToNext)
                        .stroke(AngularGradient(colors: [.purple, .blue, .teal, .purple], center: .center), style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.8), value: p.xp)
                    VStack(spacing: 0) {
                        Text("LEVEL").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Text("\(p.level)").font(.system(size: 30, weight: .bold, design: .rounded))
                    }
                }
                .frame(width: 84, height: 84)
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(p.title) · avatar v\(max(1, p.version))").font(.title3.weight(.semibold))
                    if let next = p.nextLevelAt {
                        Text("\(p.xp) XP · \(next - p.xp) XP to level \(p.level + 1)").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("\(p.xp) XP · max level").font(.callout).foregroundStyle(.secondary)
                    }
                    Text("\(p.unlockedCount) of \(p.unlocks.count) abilities unlocked").font(.callout)
                    if let n = p.nextUnlocks.first {
                        Label("Next: \(n.title) (+\(n.xp) XP) — \(n.hint)", systemImage: "target").font(.callout).foregroundStyle(.tint)
                    }
                }
            }
            .padding(.vertical, 4)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(p.unlocks) { u in
                    VStack(spacing: 5) {
                        Image(systemName: u.unlocked ? u.icon : "lock.fill")
                            .font(.title2)
                            .foregroundStyle(u.unlocked ? AnyShapeStyle(LinearGradient(colors: [.purple, .blue], startPoint: .top, endPoint: .bottom)) : AnyShapeStyle(.tertiary))
                            .frame(height: 28)
                        Text(u.title).font(.caption.weight(.semibold)).multilineTextAlignment(.center)
                        Text(u.unlocked ? u.detail : u.hint).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
                        Text(u.unlocked ? "+\(u.xp) XP ✓" : "+\(u.xp) XP").font(.caption2.weight(.semibold)).foregroundStyle(u.unlocked ? .green : .secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 118)
                    .padding(8)
                    .background(u.unlocked ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(.quaternary.opacity(0.35)), in: RoundedRectangle(cornerRadius: 10))
                    .opacity(u.unlocked ? 1 : 0.75)
                }
            }
            Text("Experience comes from what you teach it, not from a particular model, so your level and abilities carry over to future avatar models trained from your profile.")
                .font(.caption).foregroundStyle(.secondary)
        } header: { Text("Avatar level") }
    }
}

/// Compact progress for the sidebar, visible from every section.
struct LearningBadge: View {
    @EnvironmentObject var studio: TrainingStudio
    var body: some View {
        if let a = studio.activity {
            HStack(spacing: 4) {
                ProgressView(value: a.progress).progressViewStyle(.circular).controlSize(.mini)
                Text("\(Int((a.progress * 100).rounded()))%").font(.caption2.monospacedDigit())
            }
            .help("Learning from your recordings — free again in \(a.totalETA.map { TrainingStudio.clock($0) } ?? "a few minutes")")
        } else if studio.paused {
            Image(systemName: "pause.circle").font(.caption).foregroundStyle(.orange).help("Learning is paused")
        }
    }
}

/// A strip under the sidebar while the Mac is learning, so it's clear from anywhere why it's busy.
struct LearningFooter: View {
    @EnvironmentObject var studio: TrainingStudio
    var body: some View {
        if let a = studio.activity {
            VStack(alignment: .leading, spacing: 4) {
                Text("Learning from your recordings").font(.caption.weight(.semibold))
                ProgressView(value: a.progress)
                Text(a.totalETA.map { "Free again in \(TrainingStudio.clock($0))" } ?? "Working…").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .padding(10)
        }
    }
}

/// Placeholder document for the exporter (the zip is written by `zip` once a location is chosen).
private struct EmptyZip: FileDocument {
    static var readableContentTypes: [UTType] { [.zip] }
    init() {}
    init(configuration: ReadConfiguration) throws {}
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data()) }
}

private struct SessionRow: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var studio: TrainingStudio
    let session: TrainingStudio.Session

    var body: some View {
        let s = session
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: s.kind.icon).frame(width: 24).foregroundStyle(s.excluded ? Color.secondary : Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(s.title).font(.headline).strikethrough(s.excluded)
                    Text(s.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    if studio.inUse(s) && s.isVideo { Label("In use by your avatar", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
                    if s.usedForVoice { Label("Used for your voice", systemImage: "waveform").font(.caption).foregroundStyle(.green) }
                }
                Text(details).font(.caption).foregroundStyle(s.state == "failed" ? Color.orange : Color.secondary)
            }
            Spacer()
            if s.state == "processing" {
                if let p = s.progress, p > 0 { ProgressView(value: p).frame(width: 90) } else { ProgressView().controlSize(.small) }
            }
            Menu {
                if s.hasVoice { Button("Use this for my voice") { Task { await app.useForVoice(s) } } }
                if s.state == "failed" || s.state == "done" { Button("Process again") { studio.retry(s) } }
                Button(s.excluded ? "Use again" : "Don't use (keep the file)") { studio.setExcluded(s, !s.excluded) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([s.media]) }
                Divider()
                Button("Delete recording", role: .destructive) { studio.delete(s) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
        }
    }

    private var details: String {
        let s = session
        switch s.state {
        case "queued": return studio.paused ? "Waiting — learning is paused" : "Waiting its turn" + (s.duration.map { " · \(TrainingStudio.minutes($0)) recording" } ?? "")
        case "processing":
            if let a = studio.activity, a.sessionID == s.id {
                return "Learning from it… \(Int((a.progress * 100).rounded()))%" + (a.eta.map { " · \(TrainingStudio.clock($0)) left" } ?? "")
            }
            return "Learning from it…"
        case "failed": return "Couldn't use it: \(s.error ?? "unknown error")"
        default:
            var parts: [String] = []
            if let sec = s.seconds { parts.append(TrainingStudio.minutes(sec)) }
            if let f = s.faceShare { parts.append("face in \(Int(f * 100))% of frames") }
            if let sp = s.speakingSeconds, sp > 0 { parts.append("\(TrainingStudio.minutes(sp)) speaking") }
            if let b = s.blinksPerMinute, b > 0 { parts.append("\(Int(b.rounded())) blinks/min") }
            if let o = s.originalName { parts.append(o) }
            if s.excluded { parts.append("not used") }
            return parts.joined(separator: " · ")
        }
    }
}

/// The live camera with the current prompt while a guided session records.
private struct RecordingPanel: View {
    @EnvironmentObject var studio: TrainingStudio

    var body: some View {
        Section {
            ZStack(alignment: .bottom) {
                if studio.cameraLive {
                    CameraPreview(session: studio.captureSession).aspectRatio(16 / 9, contentMode: .fit)
                } else {
                    Rectangle().fill(.black).aspectRatio(16 / 9, contentMode: .fit).overlay(ProgressView())
                }
                VStack(spacing: 8) {
                    Text(studio.isRecording ? studio.prompt : studio.status).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                    if studio.isRecording, !studio.detail.isEmpty {
                        Text(studio.detail).font(studio.recordingKind == .reading ? .title3 : .callout).multilineTextAlignment(.center)
                    }
                    if studio.isRecording, let kind = studio.recordingKind {
                        if let d = studio.duration(for: kind), kind != .listening {
                            ProgressView(value: min(1, studio.elapsed / d)).frame(width: 280)
                        } else {
                            Text(String(format: "%d:%02d", Int(studio.elapsed) / 60, Int(studio.elapsed) % 60)).monospacedDigit()
                        }
                    }
                }
                .padding(14).frame(maxWidth: 760).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white).padding(14)
                HStack {
                    Circle().fill(.red).frame(width: 10, height: 10).opacity(studio.isRecording ? 1 : 0)
                    Text(studio.recordingKind?.title ?? "").font(.caption.weight(.semibold))
                }
                .padding(8).background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(12)
            }
            HStack {
                Button(studio.recordingKind == .freestyle ? "Stop & keep" : "Finish early & keep") { studio.finish() }
                    .buttonStyle(.borderedProminent).disabled(!studio.isRecording)
                Button("Cancel (discard)", role: .destructive) { studio.cancel() }
                Spacer()
                Text("Recorded on this Mac only.").font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("Recording: \(studio.recordingKind?.title ?? "")") }
    }
}
