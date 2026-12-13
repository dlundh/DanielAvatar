import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct AvatarVoiceView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var engine: LocalEngine
    @EnvironmentObject var voice: VoiceSynth
    @EnvironmentObject var lab: VoiceLab
    @EnvironmentObject var face: FaceLab
    @State private var pickingPhoto = false
    @State private var importingVoice = false
    @State private var previewText = "Hi, this is my avatar. Here's a quick update on where the project stands."

    var body: some View {
        Form {
            FaceLabSection()
            Section {
                HStack(alignment: .top, spacing: 16) {
                    AvatarPreview(engine: app.avatar).aspectRatio(16 / 9, contentMode: .fit).frame(width: 360)
                    VStack(alignment: .leading, spacing: 10) {
                        Button { pickingPhoto = true } label: { Label("Or choose a photo…", systemImage: "photo") }
                        if !app.settings.portraitVideoPath.isEmpty {
                            Text("Using your best Face Lab frame ✓").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(app.settings.portraitPath.isEmpty ? "Use a well-lit, front-facing photo with your mouth closed." :
                                (app.faceFound ? "Face found ✓" : "No face found — try a clearer, front-facing photo."))
                            .font(.caption).foregroundStyle(.secondary)
                        Picker("Background", selection: $app.settings.background) {
                            Text("Blurred photo").tag("blur")
                            Text("Studio").tag("studio")
                            Text("Black").tag("none")
                        }
                        Picker("Animation", selection: $app.settings.renderer) {
                            Text("Built-in (instant, no download)").tag(AppSettings.RendererKind.puppet)
                            Text("Live realistic avatar (local AI)").tag(AppSettings.RendererKind.neural)
                        }
                        if app.settings.renderer == .neural, !app.neuralStatus.isEmpty {
                            Text(app.neuralStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Your avatar") }

            Section {
                if let p = app.settings.voiceProfile {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                        GridRow { Text("Pitch").foregroundStyle(.secondary); Text("\(Int(p.medianPitchHz)) Hz median · \(p.pitchDescription) · \(String(format: "%.1f", p.pitchRangeSemitones)) semitone range") }
                        GridRow { Text("Pace").foregroundStyle(.secondary); Text("\(Int(p.wordsPerMinute)) words/min · \(p.paceDescription)") }
                        GridRow { Text("Pauses").foregroundStyle(.secondary); Text("\(Int(p.pauseRatio * 100))% of the recording") }
                        GridRow { Text("Loudness").foregroundStyle(.secondary); Text(String(format: "%.0f dBFS while speaking", p.loudnessDB)) }
                        GridRow { Text("Clone reference").foregroundStyle(.secondary); Text("“\(p.referenceText.prefix(120))…”").lineLimit(2) }
                    }
                    .font(.callout)
                    HStack {
                        Button("Play reference clip") { if let b = PCM.read(URL(fileURLWithPath: p.referenceFile)) { app.useSpeakers(); Task { await app.pipeline.primary.play(b) } } }
                        Button("Re-analyze") { Task { if let np = await lab.analyze(URL(fileURLWithPath: p.sampleFile)) { app.applyVoiceProfile(np) } } }
                        Button("Find the steadiest clip in all my recordings") {
                            Task {
                                var files = [URL(fileURLWithPath: p.sampleFile)]
                                files += app.training.sessions.filter(\.hasVoice).map(\.voiceFile)
                                _ = await lab.searchAll(files)
                            }
                        }
                        .disabled(lab.analyzing)
                        .help("Your voice is cloned from one 8–15 second clip, and its delivery is copied everywhere. A calm, even clip keeps a raised or excited moment from turning up in the wrong place.")
                    }
                    if !lab.candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Steady clips to choose from").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(lab.candidates) { c in
                                HStack(spacing: 8) {
                                    Text(c.steadiness)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background((c.steadiness == "lively" ? Color.orange : Color.green).opacity(0.18), in: Capsule())
                                    Text("“\(c.text.prefix(80))…”").font(.caption).lineLimit(1)
                                    Spacer()
                                    Button { if let b = PCM.read(c.file) { app.useSpeakers(); Task { await app.pipeline.primary.play(b) } } } label: { Image(systemName: "play.fill") }
                                        .buttonStyle(.borderless).help("Listen")
                                    if c.file.path == p.referenceFile {
                                        Label("In use", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                                    } else {
                                        Button("Use") { Task { await app.useReference(c.file, text: c.text) } }
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if !lab.status.isEmpty, lab.analyzing { Text(lab.status).font(.caption).foregroundStyle(.secondary) }
                } else {
                    Text("Record about a minute of your natural voice (or import a recording). DanielAvatar measures your pitch, pace and pauses, picks the cleanest 10–15 seconds, and uses it to clone your voice on this Mac.")
                        .foregroundStyle(.secondary)
                }
                if lab.isRecording {
                    Text(VoiceLab.script).font(.title3).padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        ProgressView(value: Double(lab.level)).frame(width: 160)
                        Text(String(format: "%.0f s", lab.elapsed)).monospacedDigit()
                        Spacer()
                        Button("Stop & analyze") {
                            if let url = lab.stopRecording() { Task { if let p = await lab.analyze(url) { app.applyVoiceProfile(p) } } }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    HStack {
                        Button { Task { _ = await SpeechListener.requestPermissions(); lab.startRecording() } } label: { Label("Record sample", systemImage: "record.circle") }
                        Button { importingVoice = true } label: { Label("Import recording…", systemImage: "square.and.arrow.down") }
                        if lab.analyzing { ProgressView().controlSize(.small) }
                        Text(lab.status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Voice Lab") }

            Section {
                Picker("Speak with", selection: $app.settings.voiceEngine) {
                    Text("My cloned voice (local model)").tag(AppSettings.VoiceEngine.cloned)
                    Text("Apple Personal Voice").tag(AppSettings.VoiceEngine.personal)
                    Text("System voice").tag(AppSettings.VoiceEngine.system)
                }
                .pickerStyle(.radioGroup)
                switch app.settings.voiceEngine {
                case .cloned:
                    if app.settings.voiceProfile == nil { Text("Record a sample in Voice Lab first.").foregroundStyle(.orange) }
                    TextField("Clone model", text: $app.settings.cloneModel)
                    Slider(value: $app.settings.cloneSpeed, in: 0.8...1.6, step: 0.05) { Text("Pace ×\(String(format: "%.2f", app.settings.cloneSpeed))") }
                case .personal:
                    Text("Personal Voice: \(voice.personalVoiceStatus). Create one in System Settings › Accessibility › Personal Voice (about 15 minutes of reading).")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Allow Personal Voice") { Task { await voice.requestPersonalVoice() } }
                        Button("Open Personal Voice settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?PersonalVoice")!)
                        }
                    }
                case .system:
                    if voice.onlyCompactVoices {
                        HStack {
                            Text("Only the basic, robotic-sounding voices are installed. Apple's free Premium voices (like Zoe or Ava) sound far more natural, and your cloned voice is better still.")
                                .font(.callout).foregroundStyle(.orange)
                            Button("Get Premium voices…") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!)
                            }
                        }
                    }
                    Picker("Voice", selection: $app.settings.systemVoiceID) {
                        Text("Default").tag("")
                        ForEach(voice.systemVoices, id: \.identifier) { v in Text("\(v.name) (\(v.language))").tag(v.identifier) }
                    }
                }
                if app.settings.voiceEngine != .cloned {
                    Slider(value: $app.settings.speechRate, in: 0.35...0.75) { Text("Pace") }
                }
                HStack {
                    TextField("Preview text", text: $previewText)
                    Button("Speak") { app.preview(previewText) }
                }
            } header: { Text("Voice") }

            Section {
                HStack(alignment: .top, spacing: 10) {
                    Circle().fill(engineColor).frame(width: 10, height: 10).padding(.top, 5)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(engineTitle).font(.headline)
                        if case .running = engine.state {
                            HStack(spacing: 14) {
                                Label("Voice cloning", systemImage: engine.voiceAvailable ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(engine.voiceAvailable ? .green : .orange)
                                Label("Neural talking head", systemImage: engine.avatarAvailable ? "checkmark.circle.fill" : "xmark.circle")
                                    .foregroundStyle(engine.avatarAvailable ? .green : .orange)
                            }
                            .font(.callout)
                        }
                        Text(engineSubtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if engine.installing {
                        ProgressView().controlSize(.small)
                        Text("Installing…").font(.callout).foregroundStyle(.secondary)
                    } else if !engine.isInstalled {
                        Button("Install") { Task { await engine.install() } }.buttonStyle(.borderedProminent)
                    } else {
                        if case .running = engine.state {} else {
                            Button("Start") { Task { await engine.start() } }.buttonStyle(.borderedProminent)
                        }
                        Menu("More") {
                            Button("Restart engine") { Task { engine.stop(); await engine.start() } }
                            Button("Check for updates and reinstall") { Task { await engine.install() } }
                        }
                        .fixedSize()
                    }
                }
                if let result = engine.lastInstallResult, !engine.installing {
                    Label(result, systemImage: result.hasPrefix("Installed and") ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.hasPrefix("Installed and") ? .green : .orange)
                        .font(.callout)
                }
                if !engine.installLog.isEmpty {
                    DisclosureGroup("Details") {
                        ScrollView { Text(engine.installLog).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                            .frame(height: 140)
                    }
                    .font(.caption)
                }
            } header: { Text("Local AI engine") }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $pickingPhoto, allowedContentTypes: [.image]) { r in
            if case .success(let url) = r {
                let ok = url.startAccessingSecurityScopedResource()
                app.setPortrait(url)
                if ok { url.stopAccessingSecurityScopedResource() }
            }
        }
        .fileImporter(isPresented: $importingVoice, allowedContentTypes: [.audio, .movie]) { r in
            if case .success(let url) = r, let wav = lab.importRecording(url) {
                Task { if let p = await lab.analyze(wav) { app.applyVoiceProfile(p) } }
            }
        }
    }

    private var engineColor: Color {
        switch engine.state {
        case .running: return .green
        case .starting: return .yellow
        case .failed: return .red
        default: return .gray
        }
    }

    private var engineTitle: String {
        if engine.installing { return "Installing the local AI engine" }
        switch engine.state {
        case .notInstalled: return "Not installed"
        case .stopped: return "Installed, not running"
        case .starting: return "Starting… (the first start loads the models)"
        case .running: return "Running"
        case .failed(let m): return m
        }
    }

    private var engineSubtitle: String {
        switch engine.state {
        case .running: return "Free and fully on this Mac. It starts with DanielAvatar and stops when you quit."
        case .notInstalled: return "Optional, free and fully on this Mac: voice cloning (mlx-audio, Chatterbox Turbo) and the neural talking head (ampixa-talkinghead). Downloads about 2–3 GB once."
        default: return "Voice cloning (mlx-audio, Chatterbox Turbo) and the neural talking head (ampixa-talkinghead), on this Mac."
        }
    }
}

struct FaceLabSection: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var face: FaceLab

    var body: some View {
        Section {
            if face.cameraLive || face.isRecording {
                ZStack(alignment: .bottom) {
                    CameraPreview(session: face.session).aspectRatio(16 / 9, contentMode: .fit)
                    VStack(spacing: 6) {
                        Text(face.isRecording ? face.prompt : face.status).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        if face.isRecording {
                            ProgressView(value: min(1, face.elapsed / FaceLab.duration)).frame(width: 260)
                        }
                    }
                    .padding(12).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white).padding(12)
                }
                if face.isRecording { Button("Stop early") { face.stopRecording() } }
            } else {
                Text("Record a 22-second guided webcam session. DanielAvatar checks every frame (head angle, sharpness, lighting, eyes open, mouth closed) and builds your avatar from the best still and the best few seconds of natural video.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        Task {
                            await face.record { url in
                                guard let url else { return }
                                Task { @MainActor in if let r = await face.analyze(url) { app.applyFaceReport(r) } }
                            }
                        }
                    } label: { Label("Start face session", systemImage: "video.badge.plus") }
                    .buttonStyle(.borderedProminent)
                    .disabled(face.analyzing)
                    if face.analyzing { ProgressView(value: face.progress).frame(width: 140) }
                    Text(face.status).font(.caption).foregroundStyle(.secondary)
                }
                if let r = face.report {
                    HStack(alignment: .top, spacing: 14) {
                        if let img = NSImage(contentsOfFile: r.bestStill) {
                            Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(width: 150).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Best still score \(Int(r.bestStillScore * 100))/100 · face in \(Int(r.faceFound * 100))% of frames")
                            Text("Lighting \(r.lighting) · sharpness \(r.sharpness) · \(r.framesAnalyzed) frames checked")
                            Text(r.clip != nil ? "Natural video clip: \(String(format: "%.1f", r.clipSeconds)) s ✓" : "No usable video clip").foregroundStyle(r.clip != nil ? .green : .orange)
                            if let pose = r.pose { Text("Your natural movement: \(pose.description)") }
                            ForEach(r.tips, id: \.self) { Text("• \($0)").foregroundStyle(.orange) }
                        }
                        .font(.callout)
                    }
                }
            }
        } header: { Text("Face Lab") }
    }
}
