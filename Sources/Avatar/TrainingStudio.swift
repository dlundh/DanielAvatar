import AVFoundation
import AppKit
import Foundation

/// Teaches the avatar how its owner moves, reacts and sounds, from recordings the owner chooses to provide.
///
/// Every recording becomes a *session* folder in Application Support/DanielAvatar/training:
///   recording.mov    the video (guided session) or a copy of an imported file
///   session.json     what it is, when, how it was labelled, and the owner's consent
///   motion.npz       per-frame head angles, expression offsets, speech activity and blinks (made by the engine)
///   summary.json     what was found
///   voice.wav        the speech, for voice cloning (when there is speech)
/// All processed sessions are combined into one motion library the live avatar plays from. The derived data is
/// model-agnostic (angles + keypoint offsets + clean audio), so it carries over to future avatar models; the raw
/// recordings are kept too so they can be re-processed when better models arrive.
@MainActor
final class TrainingStudio: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {

    // MARK: model

    enum Kind: String, Codable, CaseIterable, Identifiable {
        case listening, talking, expressions, reading, freestyle, imported
        var id: String { rawValue }
        var title: String {
            switch self {
            case .listening: return "Listening"
            case .talking: return "Talking"
            case .expressions: return "Expressions"
            case .reading: return "Reading aloud"
            case .freestyle: return "Free session"
            case .imported: return "Imported"
            }
        }
        var icon: String {
            switch self {
            case .listening: return "ear"
            case .talking: return "person.wave.2"
            case .expressions: return "face.smiling"
            case .reading: return "text.book.closed"
            case .freestyle: return "video"
            case .imported: return "square.and.arrow.down"
            }
        }
        var teaches: String {
            switch self {
            case .listening: return "How you sit, sway, nod and react while someone else talks. The biggest step toward a natural avatar."
            case .talking: return "Your brows, head emphasis and expressions while you speak, plus more of your voice."
            case .expressions: return "Your own smile, laugh, thinking face, nod, head shake, surprise and concern, used for body-language cues."
            case .reading: return "A clean, consistent voice sample for cloning, on camera."
            case .freestyle: return "Anything natural: a mock meeting, a call you're on, explaining something. Record as long as you like."
            case .imported: return "Existing videos of you (meeting recordings, talks) or audio for your voice."
            }
        }
        /// What the engine treats the material as.
        var engineKind: String {
            switch self {
            case .listening: return "listening"
            case .talking, .reading: return "talking"
            case .expressions: return "expressions"
            case .freestyle, .imported: return "mixed"
            }
        }
    }

    struct Segment: Codable, Hashable {
        var start: Double
        var end: Double
        var label: String
    }

    struct Session: Codable, Identifiable, Hashable {
        var id: String
        var kind: Kind
        var title: String
        var created: Date
        var file: String                  // name of the video/audio file in the session folder
        var originalName: String?
        var segments: [Segment] = []
        var consent: String
        var importAs: String? = nil       // for imports: listening / talking / mixed / voice
        var state: String = "queued"      // queued, processing, done, failed
        var error: String? = nil
        var seconds: Double? = nil
        var speakingSeconds: Double? = nil
        var voiceSeconds: Double? = nil
        var faceShare: Double? = nil
        var blinksPerMinute: Double? = nil
        var excluded = false
        var usedForVoice = false
        var progress: Double? = nil
        var duration: Double? = nil       // length of the recording (for time estimates)

        var folder: URL { Paths.training.appendingPathComponent(id, isDirectory: true) }
        var media: URL { folder.appendingPathComponent(file) }
        var voiceFile: URL { folder.appendingPathComponent("voice.wav") }
        var hasVoice: Bool { FileManager.default.fileExists(atPath: voiceFile.path) }
        var isVideo: Bool { !["wav", "m4a", "mp3", "aiff", "aif", "caf", "flac"].contains(media.pathExtension.lowercased()) }
    }

    struct Library: Equatable {
        var totalSeconds: Double = 0
        var listenSeconds: Double = 0
        var talkSeconds: Double = 0
        var reactions = 0
        var expressions: [String: Int] = [:]
        var blinksPerMinute: Double?
        var built: Date?
    }

    /// What the Mac is busy learning right now, for the progress display.
    struct Activity: Equatable {
        var sessionID: String
        var title: String
        var progress: Double          // 0...1 of the current recording
        var eta: Double?              // seconds left for the current recording
        var queuedAfter: Int          // recordings waiting after this one
        var totalETA: Double?         // seconds until the Mac is free again
        var stage: String
    }

    @Published private(set) var activity: Activity?
    @Published private(set) var paused = false
    /// Frames per second the Mac processes (learned from the last job; ~10 is typical while the avatar runs).
    private var rate: Double = UserDefaults.standard.double(forKey: "trainingRate") > 0 ? UserDefaults.standard.double(forKey: "trainingRate") : 10

    @Published private(set) var sessions: [Session] = []
    @Published private(set) var library: Library?
    @Published var status = ""
    @Published private(set) var building = false

    // MARK: guided recording state

    @Published private(set) var recordingKind: Kind?
    @Published private(set) var cameraLive = false
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var prompt = ""
    @Published private(set) var detail = ""
    @Published private(set) var micLevel: Float = 0

    let captureSession = AVCaptureSession()
    private let movieOutput = AVCaptureMovieFileOutput()
    private var timer: Timer?
    private var startedAt = Date()
    private var segments: [Segment] = []
    private var currentLabel = ""
    private var labelStart: TimeInterval = 0
    private var pendingID: String?
    private let synth = AVSpeechSynthesizer()
    private var narrationDone = false
    private var poller: Task<Void, Never>?
    weak var engine: LocalEngine?
    /// Called when a session with enough speech finishes processing.
    var onVoiceMaterial: ((Session) -> Void)?
    var ownerName = "me"

    static let consentText = "These recordings show me, and I choose to use them to train my own avatar."

    override init() {
        super.init()
        reload()
    }

    // MARK: scripts

    struct Step { let at: TimeInterval; let label: String; let prompt: String; let detail: String }

    static let listeningPassage: [String] = [
        "Thanks for making time. I want to walk you through where the project stands, and then get your take on a couple of decisions.",
        "So, the short version is that the first milestone shipped on time, mostly because the team cut two features that weren't pulling their weight.",
        "The feedback so far has been good. People like how fast it is. The main complaint is that setup takes too long, and honestly, I agree with them.",
        "Here's where it gets interesting. We have two options for the next quarter. One is to polish what we have and make onboarding painless.",
        "The other is to build the integration that the bigger customers keep asking for. It's more work, but it could double the size of the deals.",
        "My gut says we do onboarding first. But I've been wrong before, and the sales team makes a pretty convincing case.",
        "There's also the hiring question. We could bring on one more engineer now, or wait until we know which direction we're going.",
        "Anyway, I don't need an answer right this second. Take a minute to think about it, and tell me what you'd do.",
        "Oh, and one more thing. The demo last week went really well. Somebody actually asked if they could start using it tomorrow.",
        "Okay, that's everything from me. Thanks for listening.",
    ]

    static let talkingQuestions: [String] = [
        "What are you working on right now, and why does it matter?",
        "Explain something you built to a new colleague, step by step.",
        "Tell me about a problem you solved recently. What made it tricky?",
        "What does a good week look like for you?",
        "If you could change one thing about how your team works, what would it be?",
        "What's something you've changed your mind about?",
    ]

    static let expressionSteps: [(label: String, prompt: String)] = [
        ("relaxed", "Relax. Look at the camera, mouth closed."),
        ("smile", "Smile warmly, like greeting a friend."),
        ("relaxed", "Relax again."),
        ("laugh", "Laugh — something genuinely funny just happened."),
        ("relaxed", "Relax."),
        ("thinking", "Think hard about a tricky question. Look away if that's natural."),
        ("nod", "Nod: you agree with what you're hearing."),
        ("shake", "Shake your head: you disagree, politely."),
        ("relaxed", "Relax."),
        ("surprised", "Look surprised — that's unexpected news."),
        ("concerned", "Look concerned, like hearing about a problem."),
        ("interested", "Look interested and curious — tell me more."),
        ("relaxed", "Relax, as if listening in a meeting."),
    ]

    func steps(for kind: Kind) -> [Step] {
        switch kind {
        case .listening:
            return [Step(at: 0, label: "listening", prompt: "Just listen and react naturally. Don't talk.",
                         detail: "Imagine a colleague on a call telling you this. Nod, smile, frown, look thoughtful — whatever you'd really do.")]
        case .talking:
            return Self.talkingQuestions.enumerated().map { i, q in
                Step(at: Double(i) * 22, label: "talking", prompt: q, detail: "Answer out loud in your own words. Pauses and \"um\" are fine — that's what makes it natural.")
            }
        case .expressions:
            return Self.expressionSteps.enumerated().map { i, s in Step(at: Double(i) * 6.5, label: s.label, prompt: s.prompt, detail: "") }
        case .reading:
            return [Step(at: 0, label: "talking", prompt: "Read this aloud at your normal pace:", detail: VoiceLab.script)]
        case .freestyle, .imported:
            return [Step(at: 0, label: "", prompt: "Be yourself. Talk, listen, take a call — whatever is natural.",
                         detail: "Press Stop when you're done. Longer is better: 5–20 minutes gives the avatar a lot to learn from.")]
        }
    }

    func duration(for kind: Kind) -> TimeInterval? {
        switch kind {
        case .listening: return 150          // ends when the narration finishes
        case .talking: return Double(Self.talkingQuestions.count) * 22
        case .expressions: return Double(Self.expressionSteps.count) * 6.5
        case .reading: return 75
        case .freestyle, .imported: return nil
        }
    }

    // MARK: guided recording

    func prepareCamera() async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            status = "Camera access is off. Allow DanielAvatar in System Settings › Privacy & Security › Camera."
            return false
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        if captureSession.inputs.isEmpty {
            guard let cam = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
                .devices.first(where: { $0.localizedName != AvatarShared.cameraName && !$0.localizedName.localizedCaseInsensitiveContains("virtual") }),
                  let input = try? AVCaptureDeviceInput(device: cam) else {
                status = "No camera found."
                return false
            }
            captureSession.beginConfiguration()
            captureSession.sessionPreset = .hd1280x720
            if captureSession.canAddInput(input) { captureSession.addInput(input) }
            // The built-in mic (not BlackHole or another virtual device).
            let mics = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
            if let mic = mics.first(where: { !$0.localizedName.localizedCaseInsensitiveContains("blackhole") && !$0.localizedName.localizedCaseInsensitiveContains("virtual") }) ?? AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic), captureSession.canAddInput(micInput) {
                captureSession.addInput(micInput)
            }
            if captureSession.canAddOutput(movieOutput) { captureSession.addOutput(movieOutput) }
            captureSession.commitConfiguration()
        }
        let s = captureSession
        if !s.isRunning { CameraControl.start(s) }
        for _ in 0..<60 where !captureSession.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        guard captureSession.isRunning else {
            status = "The camera didn't start. Close other apps using it (Teams, Zoom, FaceTime) and try again."
            return false
        }
        return true
    }

    func begin(_ kind: Kind) async {
        guard recordingKind == nil else { return }
        recordingKind = kind
        status = "Starting the camera…"
        guard await prepareCamera() else { recordingKind = nil; return }
        cameraLive = true
        status = kind == .listening ? "Get comfortable. Turn your speakers on — you'll hear a colleague talk." : "Get comfortable. Recording starts in a moment…"
        try? await Task.sleep(for: .milliseconds(2200))
        guard recordingKind == kind, captureSession.isRunning else { return }
        let id = "\(Int(Date().timeIntervalSince1970))-\(kind.rawValue)"
        let folder = Paths.ensure(Paths.training.appendingPathComponent(id, isDirectory: true))
        pendingID = id
        segments = []
        currentLabel = ""
        labelStart = 0
        narrationDone = false
        movieOutput.startRecording(to: folder.appendingPathComponent("recording.mov"), recordingDelegate: self)
        isRecording = true
        startedAt = Date()
        status = ""
        if kind == .listening { narrate() }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let kind = recordingKind, isRecording else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        if let step = steps(for: kind).last(where: { $0.at <= elapsed }) {
            prompt = step.prompt
            detail = step.detail
            if step.label != currentLabel {
                if !currentLabel.isEmpty || labelStart > 0 { segments.append(Segment(start: labelStart, end: elapsed, label: currentLabel)) }
                currentLabel = step.label
                labelStart = elapsed
            }
        }
        if kind == .listening, narrationDone, elapsed > 20 { finish() }
        if let d = duration(for: kind), elapsed >= d { finish() }
    }

    private func narrate() {
        let voice = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }.first
        for (i, line) in Self.listeningPassage.enumerated() {
            let u = AVSpeechUtterance(string: line)
            u.voice = voice
            u.rate = 0.48
            u.preUtteranceDelay = i == 0 ? 1.5 : 1.2
            synth.speak(u)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            while synth.isSpeaking { try? await Task.sleep(for: .milliseconds(300)) }
            try? await Task.sleep(for: .seconds(3))   // the quiet moment after someone finishes is useful too
            narrationDone = true
        }
    }

    /// Ends the recording and keeps it.
    func finish() {
        guard isRecording else { return }
        timer?.invalidate()
        timer = nil
        synth.stopSpeaking(at: .immediate)
        segments.append(Segment(start: labelStart, end: elapsed, label: currentLabel))
        if movieOutput.isRecording { movieOutput.stopRecording() }
        isRecording = false
        prompt = ""
        detail = ""
    }

    /// Stops without keeping anything.
    func cancel() {
        pendingID.map { id in
            if movieOutput.isRecording { movieOutput.stopRecording() }
            try? FileManager.default.removeItem(at: Paths.training.appendingPathComponent(id))
        }
        pendingID = nil
        timer?.invalidate()
        timer = nil
        synth.stopSpeaking(at: .immediate)
        isRecording = false
        recordingKind = nil
        stopCamera()
    }

    private func stopCamera() {
        cameraLive = false
        let s = captureSession
        CameraControl.stop(s)
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        Task { @MainActor in
            let ok = error == nil || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
            let kind = self.recordingKind
            self.recordingKind = nil
            self.stopCamera()
            guard let id = self.pendingID, let kind, ok, FileManager.default.fileExists(atPath: url.path) else {
                if self.pendingID != nil { self.status = "Recording failed: \(error?.localizedDescription ?? "no video was saved")." }
                self.pendingID = nil
                return
            }
            self.pendingID = nil
            let segs = self.segments.filter { $0.end - $0.start > 0.5 && !$0.label.isEmpty }
            var s = Session(id: id, kind: kind, title: "\(kind.title) session", created: Date(), file: url.lastPathComponent,
                            segments: segs, consent: Self.consentText)
            s.duration = self.elapsed
            self.save(s)
            self.status = "Saved. Learning from it in the background…"
            self.reload()
            self.processPending()
        }
    }

    // MARK: imports

    /// Copies files the owner chose into the library. `as`: listening / talking / mixed / voice.
    func importFiles(_ urls: [URL], as kindHint: String) {
        var added = 0
        for url in urls {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            let id = "\(Int(Date().timeIntervalSince1970 * 1000))-import"
            let folder = Paths.ensure(Paths.training.appendingPathComponent(id, isDirectory: true))
            let name = "recording." + (url.pathExtension.isEmpty ? "mov" : url.pathExtension.lowercased())
            do {
                try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name))
            } catch {
                status = "Couldn't import \(url.lastPathComponent): \(error.localizedDescription)"
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            var s = Session(id: id, kind: .imported, title: url.deletingPathExtension().lastPathComponent, created: Date(), file: name,
                            originalName: url.lastPathComponent, consent: Self.consentText, importAs: kindHint)
            s.duration = Self.mediaDuration(folder.appendingPathComponent(name))
            if !s.isVideo { s.state = "voice-only"; s.importAs = "voice" }
            else if kindHint == "voice" { s.importAs = "talking" }   // a video still teaches motion; its speech feeds the voice
            save(s)
            added += 1
        }
        reload()
        if added > 0 {
            status = "Imported \(added) file\(added == 1 ? "" : "s"). Learning from \(added == 1 ? "it" : "them") in the background…"
            prepareVoiceOnly()
            processPending()
        }
    }

    /// Audio-only imports: make a 24 kHz voice.wav so they can be used for the voice.
    private func prepareVoiceOnly() {
        for var s in sessions where s.state == "voice-only" && !s.hasVoice {
            if let buf = PCM.read(s.media), (try? PCM.writeWAV(buf, to: s.voiceFile)) != nil {
                s.voiceSeconds = Double(buf.frameLength) / buf.format.sampleRate
                s.seconds = s.voiceSeconds
                s.state = "done"
                if (s.voiceSeconds ?? 0) >= 20 { save(s); onVoiceMaterial?(s) }
            } else {
                s.state = "failed"
                s.error = "Couldn't read the audio."
            }
            save(s)
        }
        reload()
    }

    // MARK: processing

    /// Sends anything not yet processed to the engine, one at a time, putting each to use as soon as it's ready.
    func processPending() {
        guard poller == nil, !paused else { return }
        poller = Task { @MainActor [weak self] in
            defer { self?.poller = nil; self?.activity = nil }
            guard let self, let engine = self.engine else { return }
            var changed = false
            while !self.paused, let s = self.pendingVideos.first {
                var cur = s
                do {
                    cur.state = "processing"
                    cur.progress = 0
                    self.save(cur)
                    self.reload()
                    self.updateActivity(cur, progress: 0, eta: nil, stage: "Starting…")
                    let kind = s.kind == .imported ? (s.importAs ?? "mixed") : s.kind.engineKind
                    let segs: [[String: Any]] = s.segments.map { ["start": $0.start, "end": $0.end, "label": $0.label] }
                    let jid = try await engine.trainProcess(id: s.id, video: s.media, out: s.folder, kind: kind, segments: segs)
                    while true {
                        try await Task.sleep(for: .seconds(1))
                        if self.paused { break }
                        let st = try await engine.trainStatus(id: jid)
                        let state = st["state"] as? String ?? "unknown"
                        if let r = st["rate"] as? Double, r > 0 {
                            self.rate = r
                            UserDefaults.standard.set(r, forKey: "trainingRate")
                        }
                        if state == "done" {
                            let sum = st["summary"] as? [String: Any] ?? [:]
                            cur.state = "done"
                            cur.progress = nil
                            cur.seconds = sum["seconds"] as? Double
                            cur.duration = cur.duration ?? cur.seconds
                            cur.speakingSeconds = sum["speaking_seconds"] as? Double
                            cur.voiceSeconds = sum["voice_seconds"] as? Double
                            cur.faceShare = sum["face_share"] as? Double
                            cur.blinksPerMinute = sum["blinks_per_minute"] as? Double
                            changed = true
                            if (cur.voiceSeconds ?? 0) >= 20 {
                                let done = cur
                                self.save(done)
                                self.onVoiceMaterial?(done)
                            }
                            break
                        } else if state == "failed" || state == "unknown" || state == "cancelled" {
                            cur.state = state == "cancelled" ? "queued" : "failed"
                            cur.progress = nil
                            if state != "cancelled" { cur.error = st["error"] as? String ?? "The engine lost track of this job. Try again." }
                            break
                        } else {
                            let p = st["progress"] as? Double ?? 0
                            let total = st["total"] as? Double ?? Double(st["total"] as? Int ?? 0)
                            if cur.duration == nil, total > 0 { cur.duration = total / 25 }
                            let eta = st["eta"] as? Double
                            self.updateActivity(cur, progress: p, eta: eta, stage: st["stage"] as? String ?? "Learning your movement")
                            if abs((cur.progress ?? 0) - p) >= 0.02 {
                                cur.progress = p
                                self.save(cur)
                                self.reload()
                            }
                        }
                    }
                } catch {
                    // Engine not running yet: leave it queued and try later.
                    cur.state = "queued"
                    cur.progress = nil
                    self.save(cur)
                    self.reload()
                    self.status = "Waiting for the local AI engine to process your recordings…"
                    return
                }
                if self.paused {
                    cur.state = "queued"
                    cur.progress = nil
                }
                self.save(cur)
                self.reload()
                // Put each recording to use as soon as it's ready, rather than after the whole queue.
                if cur.state == "done" {
                    self.updateActivity(cur, progress: 1, eta: 0, stage: "Updating your avatar…")
                    await self.rebuild()
                    changed = false
                }
            }
            if changed || (self.library == nil && !self.paused) { await self.rebuild() }
        }
    }

    private var pendingVideos: [Session] {
        sessions.filter { ($0.state == "queued" || $0.state == "processing") && !$0.excluded && $0.isVideo }
            .sorted { $0.created < $1.created }
    }

    private func updateActivity(_ s: Session, progress: Double, eta: Double?, stage: String) {
        let waiting = pendingVideos.filter { $0.id != s.id }
        let thisETA = eta ?? (s.duration.map { $0 * 25 * (1 - progress) / rate + 4 })
        let rest = waiting.reduce(0.0) { $0 + ($1.duration ?? 90) * 25 / rate + 8 }
        activity = Activity(sessionID: s.id, title: s.title, progress: progress, eta: thisETA, queuedAfter: waiting.count,
                            totalETA: thisETA.map { $0 + rest + 5 }, stage: stage)
    }

    var isLearning: Bool { activity != nil }
    /// Paused by the performance governor (not by the owner); resumes by itself.
    @Published private(set) var heldForPerformance = false

    func holdForPerformance(_ hold: Bool) {
        if hold {
            guard isLearning, !paused, !heldForPerformance else { return }
            heldForPerformance = true
            paused = true
            let id = activity?.sessionID
            activity = nil
            Task { await engine?.trainCancel(id: id) }
            status = "Learning paused to keep your avatar smooth. It continues by itself when the Mac has room."
        } else if heldForPerformance {
            heldForPerformance = false
            resume()
        }
    }

    /// Frees the Mac now; the remaining recordings wait until `resume()`.
    func pause() {
        paused = true
        let id = activity?.sessionID
        activity = nil
        Task { await engine?.trainCancel(id: id) }
        status = "Learning paused. Your recordings are safe and will be used when you resume."
    }

    func resume() {
        paused = false
        heldForPerformance = false
        status = ""
        processPending()
    }

    /// Seconds of recordings not yet learned from.
    var pendingSeconds: Double { pendingVideos.reduce(0) { $0 + ($1.duration ?? 0) } }

    static func mediaDuration(_ url: URL) -> Double? {
        let asset = AVURLAsset(url: url)
        let d = CMTimeGetSeconds(asset.duration)
        return d.isFinite && d > 0 ? d : nil
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "less than a minute" }
        let m = Int((Double(s) / 60).rounded(.up))
        return m == 1 ? "about 1 minute" : "about \(m) minutes"
    }

    func rebuild() async {
        guard let engine, sessions.contains(where: { $0.state == "done" && $0.isVideo && !$0.excluded }) else {
            try? FileManager.default.removeItem(at: Paths.motionLibrary)
            library = nil
            return
        }
        building = true
        defer { building = false }
        do {
            let meta = try await engine.trainBuild()
            library = Self.parse(meta)
            status = "Your avatar has learned from \(Self.minutes(library?.totalSeconds ?? 0)) of you."
        } catch {
            status = "Couldn't build the motion library: \(error.localizedDescription)"
        }
    }

    func retry(_ s: Session) {
        paused = false
        var s = s
        s.state = "queued"
        s.error = nil
        save(s)
        reload()
        processPending()
    }

    func setExcluded(_ s: Session, _ excluded: Bool) {
        var s = s
        s.excluded = excluded
        let marker = s.folder.appendingPathComponent("excluded")
        if excluded { FileManager.default.createFile(atPath: marker.path, contents: Data()) } else { try? FileManager.default.removeItem(at: marker) }
        save(s)
        reload()
        Task { await rebuild() }
    }

    func delete(_ s: Session) {
        try? FileManager.default.removeItem(at: s.folder)
        reload()
        Task { await rebuild() }
    }

    func markUsedForVoice(_ s: Session) {
        for var other in sessions where other.usedForVoice { other.usedForVoice = false; save(other) }
        var s = s
        s.usedForVoice = true
        save(s)
        reload()
    }

    // MARK: storage

    func reload() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: Paths.training, includingPropertiesForKeys: nil)) ?? []
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        sessions = dirs.compactMap { d in
            (try? Data(contentsOf: d.appendingPathComponent("session.json"))).flatMap { try? dec.decode(Session.self, from: $0) }
        }
        .sorted { $0.created > $1.created }
        if library == nil, let data = try? Data(contentsOf: Paths.motionLibrary.deletingPathExtension().appendingPathExtension("json")),
           let meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            library = Self.parse(meta)
        }
    }

    private func save(_ s: Session) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        Paths.ensure(s.folder)
        if let d = try? enc.encode(s) { try? d.write(to: s.folder.appendingPathComponent("session.json")) }
    }

    static func parse(_ meta: [String: Any]) -> Library {
        var l = Library()
        l.totalSeconds = meta["total_seconds"] as? Double ?? 0
        let clips = meta["clips"] as? [String: Any] ?? [:]
        l.listenSeconds = (clips["listen"] as? [String: Any])?["seconds"] as? Double ?? 0
        l.talkSeconds = (clips["talk"] as? [String: Any])?["seconds"] as? Double ?? 0
        l.reactions = (clips["react"] as? [String: Any])?["count"] as? Int ?? 0
        l.expressions = meta["expressions"] as? [String: Int] ?? [:]
        l.blinksPerMinute = meta["blinks_per_minute"] as? Double
        if let b = meta["built"] as? Double { l.built = Date(timeIntervalSince1970: b) }
        return l
    }

    static func minutes(_ s: Double) -> String {
        s < 90 ? "\(Int(s.rounded())) s" : String(format: "%.0f min", s / 60)
    }

    // MARK: guidance

    struct Suggestion: Identifiable { let id = UUID(); let kind: Kind; let why: String }

    /// True once a processed recording is part of the motion library the avatar is playing from.
    func inUse(_ s: Session) -> Bool {
        guard s.state == "done", !s.excluded else { return false }
        if !s.isVideo { return s.usedForVoice }
        guard let built = library?.built else { return false }
        return built >= s.created
    }

    /// What to record next to improve the avatar the most.
    func suggestions(hasVoiceProfile: Bool) -> [Suggestion] {
        var out: [Suggestion] = []
        let lib = library ?? Library()
        let done = sessions.filter { $0.state == "done" && !$0.excluded }
        if lib.listenSeconds < 90 {
            out.append(Suggestion(kind: .listening, why: lib.listenSeconds == 0 ? "Your avatar still uses generic idle motion. One listening session replaces it with yours."
                                  : "More listening material means more variety and fewer repeats (\(Self.minutes(lib.listenSeconds)) so far, 3+ min is great)."))
        }
        if lib.expressions.count < 5 {
            out.append(Suggestion(kind: .expressions, why: "Lets the avatar use your real smile, nod and thinking face instead of synthetic ones."))
        }
        if lib.talkSeconds < 90 {
            out.append(Suggestion(kind: .talking, why: "Teaches your brow and head movement while speaking (\(Self.minutes(lib.talkSeconds)) so far)."))
        }
        if !hasVoiceProfile || !done.contains(where: { $0.hasVoice }) {
            out.append(Suggestion(kind: .reading, why: "A clean voice sample recorded right here improves the cloned voice."))
        }
        if out.isEmpty || lib.totalSeconds < 600 {
            out.append(Suggestion(kind: .freestyle, why: "Longer natural recordings (or imported meeting videos of you) keep improving variety. \(Self.minutes(lib.totalSeconds)) learned so far."))
        }
        return out
    }

    // MARK: export / import (carry your avatar to other Macs and future models)

    /// Zips the training material, avatar photo/pose and voice reference into one portable profile.
    func exportProfile(to dest: URL, includeRecordings: Bool) async -> Bool {
        let manifest: [String: Any] = [
            "format": "danielavatar-profile", "version": 1, "exported": ISO8601DateFormatter().string(from: Date()),
            "owner": ownerName, "consent": Self.consentText,
            "contents": ["training/<session>/session.json: what each recording is and how it was labelled",
                         "training/<session>/motion.npz: 25 fps head pitch/yaw/roll (degrees), 63 implicit-keypoint expression values (LivePortrait convention), speech activity, blinks",
                         "training/<session>/voice.wav: the speech, 24 kHz mono",
                         "training/<session>/recording.*: the original recording (if included)",
                         "motion-library.npz/.json: the combined library the live avatar uses",
                         "avatar/: best still, Face Lab clip and measured head range",
                         "voice/: voice samples and the cloning reference"],
        ]
        let mf = Paths.support.appendingPathComponent("profile-manifest.json")
        if let d = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: mf) }
        try? FileManager.default.removeItem(at: dest)
        var args = ["-r", "-q", dest.path, "profile-manifest.json", "training", "avatar", "voice"]
        if FileManager.default.fileExists(atPath: Paths.motionLibrary.path) { args += ["motion-library.npz", "motion-library.json"] }
        if !includeRecordings { args += ["-x", "training/*/recording.*", "avatar/*.mov"] }
        let r = await Shell.run("/usr/bin/zip", args, cwd: Paths.support)
        status = r.status == 0 ? "Exported your avatar profile." : "Export failed: \(r.output.suffix(200))"
        return r.status == 0
    }

    /// Adds the sessions from a profile zip to this Mac's library (existing sessions are kept).
    func importProfile(_ zip: URL) async {
        let ok = zip.startAccessingSecurityScopedResource()
        defer { if ok { zip.stopAccessingSecurityScopedResource() } }
        let tmp = Paths.ensure(FileManager.default.temporaryDirectory.appendingPathComponent("da-profile-\(UUID().uuidString)"))
        let r = await Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, tmp.path])
        guard r.status == 0 else { status = "Couldn't open that profile."; return }
        let src = tmp.appendingPathComponent("training")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: src, includingPropertiesForKeys: nil)) ?? []
        var n = 0
        for d in dirs where !FileManager.default.fileExists(atPath: Paths.training.appendingPathComponent(d.lastPathComponent).path) {
            if (try? FileManager.default.copyItem(at: d, to: Paths.training.appendingPathComponent(d.lastPathComponent))) != nil { n += 1 }
        }
        try? FileManager.default.removeItem(at: tmp)
        reload()
        status = "Added \(n) session\(n == 1 ? "" : "s") from the profile."
        // Sessions without motion data (e.g. made by an older version) get processed now.
        for var s in sessions where s.isVideo && !FileManager.default.fileExists(atPath: s.folder.appendingPathComponent("motion.npz").path)
            && FileManager.default.fileExists(atPath: s.media.path) {
            s.state = "queued"
            save(s)
        }
        reload()
        processPending()
        await rebuild()
    }
}
