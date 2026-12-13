import AVFoundation
import CoreImage

/// The avatar's "mouth": takes sentences, turns them into voice (and neural video when enabled),
/// and plays them in order with the face moving in sync. Synthesis of the next sentence overlaps
/// playback of the current one, so speech flows without gaps.
@MainActor
final class SpeechPipeline: ObservableObject {
    @Published private(set) var isSpeaking = false
    @Published private(set) var nowSaying = ""
    @Published private(set) var queued: [String] = []

    private let voice: VoiceSynth
    private let avatar: AvatarEngine
    private let engine: LocalEngine
    private var settings: () -> AppSettings

    /// Main output: speakers in talk mode, the virtual microphone in meetings.
    let primary = AudioOut()
    /// Local monitor copy during meetings, so the owner hears what the avatar says.
    let monitor = AudioOut()
    var monitorEnabled = false
    /// While talking hands-free, speech plays through the microphone's echo-cancelling engine instead.
    var echoOut: AudioOut?
    /// Where the avatar's speech goes right now.
    var out: AudioOut { echoOut ?? primary }

    private var generation = 0
    /// True while a cloned-voice phrase is being voiced or played.
    private var isStreaming = false
    /// When the last speech scheduled on the live face ends (to tell a fresh start from a continuation).
    private var lastLiveEnd = 0.0
    /// A queued sentence: either already voiced (system voice, fillers) or to be streamed from the cloned voice.
    private enum Item {
        case prepared(Task<Prepared?, Never>)
        case stream(String, AppSettings, [String])
        func cancel() { if case .prepared(let t) = self { t.cancel() } }
    }
    private var pending: [Item] = []
    private var player: Task<Void, Never>?
    var onSpoken: ((String) -> Void)?
    var onSpeakingChanged: ((Bool) -> Void)?

    struct Prepared {
        let text: String
        let audio: AVAudioPCMBuffer
        let envelope: [Float]
        let frames: [CIImage]?
        let fps: Double
        var actions: [String] = []
    }

    init(voice: VoiceSynth, avatar: AvatarEngine, engine: LocalEngine, settings: @escaping () -> AppSettings) {
        self.voice = voice
        self.avatar = avatar
        self.engine = engine
        self.settings = settings
        monitor.volume = 0.6
    }

    // MARK: fillers

    static let fillers = ["Hmm, good question.", "Let me look that up.", "Let me check on that.", "Sure, one second."]
    /// Said the instant a question ends, while the real answer is being written (see TalkSession).
    static let lookupOpeners = ["Let me check.", "Let me take a look.", "Sure, let me check."]
    static let thinkingOpeners = ["Good question.", "Hmm, let me think."]
    /// Plain factual questions get no opener: the answer comes quickly, and a bare "Hmm" is something the
    /// cloned voice can't say reliably (it came out as random words).
    static let questionOpeners: [String] = []
    static let requestOpeners = ["Sure.", "Sure thing."]
    private static var allClips: [String] { fillers + lookupOpeners + thinkingOpeners + questionOpeners + requestOpeners }
    /// True when a pre-voiced clip is ready to play instantly.
    func hasClip(_ text: String) -> Bool { fillerCache[text] != nil }
    private var fillerCache: [String: Prepared] = [:]
    private var fillerSignature = ""

    /// Pre-synthesizes the short fillers in the current voice so they can play instantly.
    func warmFillers() {
        Task { @MainActor in
            // Let startup go first. Clips voiced before are loaded from disk instantly.
            try? await Task.sleep(for: .seconds(6))
            self.warmFillersNow()
        }
    }

    private func warmFillersNow() {
        let s = settings()
        let signature = "\(s.voiceEngine)|\(s.systemVoiceID)|\(s.speechRate)|\(s.voiceProfile?.referenceFile ?? "")|\(s.cloneSpeed)"
        guard signature != fillerSignature else { return }
        fillerSignature = signature
        fillerCache = [:]
        // Clips are kept on disk per voice, so they're ready the moment the app starts next time.
        let dir = Paths.ensure(Paths.support.appendingPathComponent("clips/\(stableHash(signature))", isDirectory: true))
        Task { @MainActor in
            for f in Self.allClips {
                let file = dir.appendingPathComponent(f.filter { $0.isLetter || $0.isNumber || $0 == " " }.replacingOccurrences(of: " ", with: "_") + ".wav")
                if let audio = PCM.read(file) {
                    self.fillerCache[f] = Prepared(text: f, audio: audio, envelope: PCM.envelope(audio), frames: nil, fps: 25)
                    continue
                }
                // Voice it, then listen back: very short phrases sometimes come out as other words
                // ("Good question" as "Quick question"). Keep only a take that says what it should.
                for _ in 0..<3 {
                    while self.isSpeaking || !self.pending.isEmpty { try? await Task.sleep(for: .seconds(2)) }
                    guard let audio = await self.voice.synthesize(f, settings: s), signature == self.fillerSignature else { return }
                    try? PCM.writeWAV(audio, to: file)
                    if await Self.saysWhatItShould(file, f) {
                        self.fillerCache[f] = Prepared(text: f, audio: audio, envelope: PCM.envelope(audio), frames: nil, fps: 25)
                        break
                    }
                    Diagnostics.log("Clip \"\(f)\" didn't come out right; voicing it again")
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    /// Transcribes a clip on-device and checks every word of the intended phrase is there.
    static func saysWhatItShould(_ file: URL, _ phrase: String) async -> Bool {
        func words(_ t: String) -> [String] { t.lowercased().split { !$0.isLetter }.map(String.init) }
        guard let heard = await SpeechListener.transcribe(file) else { return true }   // can't check: keep it
        let got = Set(words(heard))
        return words(phrase).allSatisfy(got.contains)
    }

    private func stableHash(_ s: String) -> Int {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return Int(truncatingIfNeeded: h & 0x7fff_ffff_ffff)
    }

    /// Plays a cached filler right away (no synthesis wait). Returns false if none is ready.
    @discardableResult
    func sayFiller(_ text: String) -> Bool {
        guard let item = fillerCache[text] else { say(text); return true }
        let job = Task<Prepared?, Never> { item }
        queued.append(item.text)
        pending.append(.prepared(job))
        pump()
        return true
    }

    func say(_ sentence: String) {
        // Body-language cues ride along with the sentence and are performed when it starts.
        let (clean, actions) = BodyLanguage.extract(sentence)
        let text = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || !text.contains(where: { $0.isLetter || $0.isNumber }) {
            if avatar.isLive { engine.liveGesture(actions) }
            return
        }
        let gen = generation
        let s = settings()
        queued.append(text)
        // Cloned voice: voiced in short phrases so each is ready before the previous one finishes playing.
        if s.voiceEngine == .cloned, s.voiceProfile != nil, engine.voiceAvailable, case .running = engine.state {
            queued.removeLast()
            // Nothing playing or queued (apart from an opener clip): this starts a reply, so make its first piece short.
            let starting = pending.allSatisfy { if case .prepared = $0 { return true }; return false } && !isStreaming
                && Date().timeIntervalSince1970 > lastLiveEnd - 1.5
            // The voice streams, so a long sentence starts as fast as a short one: keep sentences whole (splitting
            // them reset the melody mid-sentence). Only a reply's very first line is split, so it can start on a phrase.
            let pieces = starting ? SentenceSplitter.openingPhrases(text) : [text]
            for (i, phrase) in pieces.enumerated() {
                queued.append(phrase)
                pending.append(.stream(phrase, s, i == 0 ? actions : []))
            }
            pump()
            return
        }
        let job = Task<Prepared?, Never> { @MainActor in
            TurnClock.mark("voice: start \(text.prefix(30))")
            guard let audio = await self.voice.synthesize(text, settings: s), gen == self.generation else { return nil }
            TurnClock.mark(String(format: "voice: done (%.1fs of audio)", Double(audio.frameLength) / audio.format.sampleRate))
            return Prepared(text: text, audio: audio, envelope: PCM.envelope(audio), frames: nil, fps: 25, actions: actions)
        }
        pending.append(.prepared(job))
        pump()
    }

    /// Stops talking immediately and drops anything queued.
    func silence() {
        generation += 1
        pending.forEach { $0.cancel() }
        pending.removeAll()
        queued.removeAll()
        player?.cancel()
        player = nil
        primary.stop()
        echoOut?.stop()
        monitor.stop()
        avatar.stopSpeaking()
        if avatar.isLive { engine.liveCancel() }
        setSpeaking(false)
        nowSaying = ""
    }

    /// Waits until everything queued has been spoken.
    func drain() async {
        while player != nil || !pending.isEmpty { try? await Task.sleep(for: .milliseconds(80)) }
    }

    private func pump() {
        guard player == nil else { return }
        let gen = generation
        player = Task { @MainActor in
            var liveEnd = 0.0   // when the last sentence scheduled on the live stream finishes
            while gen == self.generation {
                if self.pending.isEmpty {
                    // Live mode schedules ahead; stay "speaking" until the scheduled audio has played.
                    if Date().timeIntervalSince1970 < liveEnd { try? await Task.sleep(for: .milliseconds(40)); continue }
                    break
                }
                var next = self.pending.removeFirst()
                // Sentences already waiting are voiced together: one continuous delivery instead of a reset at every
                // full stop, and no extra start-up per sentence. Never waits for text that hasn't arrived.
                if case .stream(var text, let s, var actions) = next {
                    var merged = 0
                    while case .stream(let t2, _, let a2)? = self.pending.first, text.count + t2.count < 260 {
                        self.pending.removeFirst()
                        text += " " + t2
                        actions += a2
                        merged += 1
                    }
                    if merged > 0, self.queued.count > merged { self.queued.removeSubrange(1...merged) }
                    next = .stream(text, s, actions)
                }
                if case .stream(let text, let s, let actions) = next {
                    let end = await self.playStream(text, settings: s, gen: gen, after: liveEnd, actions: actions)
                    guard gen == self.generation else { return }
                    liveEnd = max(liveEnd, end)
                    continue
                }
                guard case .prepared(let job) = next, let item = await job.value, gen == self.generation else { continue }
                if !self.queued.isEmpty { self.queued.removeFirst() }
                self.nowSaying = item.text
                self.setSpeaking(true)
                if self.avatar.isLive {
                    // The face is driven by the audio inside the engine: splice the sentence into the live
                    // stream, then play the audio at exactly the time its frames are due.
                    let wav = Paths.temporaryFile("wav")
                    var start: Double?
                    if (try? PCM.writeWAV(item.audio, to: wav, sampleRate: 16_000)) != nil {
                        start = try? await self.engine.liveSpeak(wav: wav)
                    }
                    try? FileManager.default.removeItem(at: wav)
                    guard gen == self.generation else { return }
                    if let start {
                        self.engine.liveGesture(item.actions, at: start)
                        TurnClock.mark(String(format: "face: speech starts in %.2fs", start - Date().timeIntervalSince1970))
                        self.out.schedule(item.audio, atWallTime: start)
                        if self.monitorEnabled { self.monitor.schedule(item.audio, atWallTime: start) }
                        liveEnd = max(liveEnd, start + Double(item.audio.frameLength) / item.audio.format.sampleRate)
                        self.lastLiveEnd = max(self.lastLiveEnd, liveEnd)
                        self.onSpoken?(item.text)
                        continue
                    }
                }
                TurnClock.mark("speaking (no live face)")
                let latency = self.out.outputLatency
                self.avatar.begin(envelope: item.envelope, frames: item.frames, clipFPS: item.fps, delay: latency)
                if self.monitorEnabled { self.monitor.enqueue(item.audio) }
                await self.out.play(item.audio)
                guard gen == self.generation else { return }
                self.onSpoken?(item.text)
            }
            if gen == self.generation {
                self.player = nil
                self.nowSaying = ""
                self.setSpeaking(false)
            }
        }
    }

    /// Streams one sentence in the cloned voice. Returns the wall time when its audio finishes.
    private func playStream(_ text: String, settings s: AppSettings, gen: Int, after previousEnd: Double, actions: [String] = []) async -> Double {
        guard let profile = s.voiceProfile else { return previousEnd }
        isStreaming = true
        defer { isStreaming = false }
        let live = avatar.isLive
        var end = max(previousEnd, Date().timeIntervalSince1970)
        var first = true
        var first2 = true
        TurnClock.mark("voice stream: start \(text.prefix(30))")
        do {
            for try await raw in engine.streamVoice(SpokenText.forVoice(text), model: s.cloneModel, reference: profile.referenceFile,
                                                    referenceText: profile.referenceText, speed: s.cloneSpeed, live: false) {
                guard gen == generation else { return end }
                guard let buf = PCM.read(raw.wav) else { continue }
                // The voice runs in its own process; splice its audio into the live face here.
                var chunk = raw
                // A short opening phrase with more still coming starts a little later, giving the next phrase
                // time to be voiced so the reply plays without a gap.
                // Not when it follows speech that just ended (e.g. an instant opener): then speed wins.
                let nowT = Date().timeIntervalSince1970
                let opening = previousEnd < nowT && nowT - lastLiveEnd > 6 && first && !pending.isEmpty && raw.seconds < 2.6
                let notBefore: Double? = opening ? nowT + 0.6 + (2.6 - raw.seconds) * 0.4 : nil
                if live, let spliced = try? await engine.liveSplice(wav: raw.wav, notBefore: notBefore) {
                    chunk = LocalEngine.VoiceChunk(wav: raw.wav, seconds: raw.seconds, startTime: spliced.start, contiguous: spliced.contiguous)
                }
                try? FileManager.default.removeItem(at: raw.wav)
                guard gen == generation else { return end }
                let now = Date().timeIntervalSince1970
                if first {
                    TurnClock.mark(String(format: "voice: first audio ready (%.1fs chunk)", chunk.seconds))
                    if !queued.isEmpty { queued.removeFirst() }
                    nowSaying = text
                    setSpeaking(true)
                    first = false
                }
                if live, let start = chunk.startTime {
                    // Continuing pieces are appended straight after the previous one for gapless audio;
                    // a fresh start is scheduled for the moment its frames are due.
                    if chunk.contiguous, end - now > 0.03 {
                        out.enqueue(buf)
                        if monitorEnabled { monitor.enqueue(buf) }
                    } else {
                        TurnClock.mark(String(format: "face: speech starts in %.2fs", start - now))
                        out.schedule(buf, atWallTime: start)
                        if monitorEnabled { monitor.schedule(buf, atWallTime: start) }
                    }
                    if first2 { engine.liveGesture(actions, at: start); first2 = false }
                    end = max(end, start + chunk.seconds)
                    lastLiveEnd = max(lastLiveEnd, end)
                } else {
                    // Built-in face: queue the audio and move the mouth when this piece begins.
                    let startAt = max(now + out.outputLatency, end)
                    out.enqueue(buf)
                    if monitorEnabled { monitor.enqueue(buf) }
                    let env = PCM.envelope(buf)
                    let delay = startAt - now
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(max(0, delay - 0.02)))
                        guard gen == self.generation else { return }
                        self.avatar.begin(envelope: env, frames: nil, clipFPS: 25, delay: 0.02)
                    }
                    end = startAt + chunk.seconds
                }
            }
        } catch {
            voice.lastError = "Cloned voice: \(error.localizedDescription)"
            TurnClock.mark("voice stream failed: \(error.localizedDescription)")
        }
        if first, !queued.isEmpty { queued.removeFirst() }
        onSpoken?(text)
        return end
    }

    private func setSpeaking(_ v: Bool) {
        guard v != isSpeaking else { return }
        isSpeaking = v
        onSpeakingChanged?(v)
    }
}
