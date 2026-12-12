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

    private var generation = 0
    private var pending: [Task<Prepared?, Never>] = []
    private var player: Task<Void, Never>?
    var onSpoken: ((String) -> Void)?
    var onSpeakingChanged: ((Bool) -> Void)?

    struct Prepared {
        let text: String
        let audio: AVAudioPCMBuffer
        let envelope: [Float]
        let frames: [CIImage]?
        let fps: Double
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
    private var fillerCache: [String: Prepared] = [:]
    private var fillerSignature = ""

    /// Pre-synthesizes the short fillers in the current voice so they can play instantly.
    func warmFillers() {
        Task { @MainActor in
            // Let startup and the first exchange go first; fillers are a nicety, real speech isn't.
            try? await Task.sleep(for: .seconds(25))
            self.warmFillersNow()
        }
    }

    private func warmFillersNow() {
        let s = settings()
        let signature = "\(s.voiceEngine)|\(s.systemVoiceID)|\(s.speechRate)|\(s.voiceProfile?.referenceFile ?? "")|\(s.cloneSpeed)"
        guard signature != fillerSignature else { return }
        fillerSignature = signature
        fillerCache = [:]
        Task { @MainActor in
            for f in Self.fillers {
                while self.isSpeaking || !self.pending.isEmpty { try? await Task.sleep(for: .seconds(2)) }
                guard let audio = await self.voice.synthesize(f, settings: s), signature == self.fillerSignature else { return }
                self.fillerCache[f] = Prepared(text: f, audio: audio, envelope: PCM.envelope(audio), frames: nil, fps: 25)
            }
        }
    }

    /// Plays a cached filler right away (no synthesis wait). Returns false if none is ready.
    @discardableResult
    func sayFiller(_ text: String) -> Bool {
        guard let item = fillerCache[text] else { say(text); return true }
        let job = Task<Prepared?, Never> { item }
        queued.append(item.text)
        pending.append(job)
        pump()
        return true
    }

    func say(_ sentence: String) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let gen = generation
        let s = settings()
        queued.append(text)
        let job = Task<Prepared?, Never> { @MainActor in
            TurnClock.mark("voice: start \(text.prefix(30))")
            guard let audio = await self.voice.synthesize(text, settings: s), gen == self.generation else { return nil }
            TurnClock.mark(String(format: "voice: done (%.1fs of audio)", Double(audio.frameLength) / audio.format.sampleRate))
            return Prepared(text: text, audio: audio, envelope: PCM.envelope(audio), frames: nil, fps: 25)
        }
        pending.append(job)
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
                let job = self.pending.removeFirst()
                guard let item = await job.value, gen == self.generation else { continue }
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
                        TurnClock.mark(String(format: "face: speech starts in %.2fs", start - Date().timeIntervalSince1970))
                        self.primary.schedule(item.audio, atWallTime: start)
                        if self.monitorEnabled { self.monitor.schedule(item.audio, atWallTime: start) }
                        liveEnd = max(liveEnd, start + Double(item.audio.frameLength) / item.audio.format.sampleRate)
                        self.onSpoken?(item.text)
                        continue
                    }
                }
                TurnClock.mark("speaking (no live face)")
                let latency = self.primary.outputLatency
                self.avatar.begin(envelope: item.envelope, frames: item.frames, clipFPS: item.fps, delay: latency)
                if self.monitorEnabled { self.monitor.enqueue(item.audio) }
                await self.primary.play(item.audio)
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

    private func setSpeaking(_ v: Bool) {
        guard v != isSpeaking else { return }
        isSpeaking = v
        onSpeakingChanged?(v)
    }
}
