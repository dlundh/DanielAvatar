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
        case "queued": return "Waiting to be processed"
        case "processing": return "Learning from it… (takes about 2–3× the recording's length while the avatar is running)"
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
