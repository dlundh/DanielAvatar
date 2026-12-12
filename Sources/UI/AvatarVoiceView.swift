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
                            Text("Using your Face Lab video for the neural avatar ✓").font(.caption).foregroundStyle(.secondary)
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
                            Text("Neural talking head (realistic)").tag(AppSettings.RendererKind.neural)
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
                    }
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
                    Slider(value: $app.settings.cloneSpeed, in: 0.8...1.3) { Text("Pace ×\(String(format: "%.2f", app.settings.cloneSpeed))") }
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
                    Slider(value: $app.settings.speechRate, in: 0.35...0.65) { Text("Pace") }
                }
                HStack {
                    TextField("Preview text", text: $previewText)
                    Button("Speak") { app.preview(previewText) }
                }
            } header: { Text("Voice") }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(engineStatus).font(.headline)
                        Text("Optional, free, and fully on this Mac: voice cloning (mlx-audio, Chatterbox model) and the neural talking head (ampixa-talkinghead). Downloads about 2–3 GB of models the first time.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if engine.installing { ProgressView().controlSize(.small) }
                    if !engine.isInstalled {
                        Button("Install") { Task { await engine.install() } }.disabled(engine.installing)
                    } else {
                        Button("Update") { Task { await engine.install() } }.disabled(engine.installing)
                        Button(engine.state == .running ? "Restart" : "Start") { Task { engine.stop(); await engine.start() } }
                    }
                }
                if !engine.installLog.isEmpty {
                    ScrollView { Text(engine.installLog).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                        .frame(height: 120)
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

    private var engineStatus: String {
        switch engine.state {
        case .notInstalled: return "Not installed"
        case .stopped: return "Installed (stopped)"
        case .starting: return "Starting…"
        case .running: return "Running · voice \(engine.voiceAvailable ? "✓" : "–") · talking head \(engine.avatarAvailable ? "✓" : "–")"
        case .failed(let m): return m
        }
    }
}

struct FaceLabSection: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var face: FaceLab

    var body: some View {
        Section {
            if face.isRecording {
                ZStack(alignment: .bottom) {
                    CameraPreview(session: face.session).aspectRatio(16 / 9, contentMode: .fit)
                    VStack(spacing: 6) {
                        Text(face.prompt).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                        ProgressView(value: min(1, face.elapsed / FaceLab.duration)).frame(width: 260)
                    }
                    .padding(12).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white).padding(12)
                }
                Button("Stop early") { face.stopRecording() }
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
                            ForEach(r.tips, id: \.self) { Text("• \($0)").foregroundStyle(.orange) }
                        }
                        .font(.callout)
                    }
                }
            }
        } header: { Text("Face Lab") }
    }
}
