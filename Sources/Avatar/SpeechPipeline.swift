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

    func say(_ sentence: String) {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let gen = generation
        let s = settings()
        queued.append(text)
        let job = Task<Prepared?, Never> { @MainActor in
            guard let audio = await self.voice.synthesize(text, settings: s), gen == self.generation else { return nil }
            var frames: [CIImage]?
            var fps = 25.0
            if s.renderer == .neural, self.engine.avatarAvailable {
                let wav = Paths.temporaryFile("wav")
                if (try? PCM.writeWAV(audio, to: wav, sampleRate: 16_000)) != nil,
                   let clip = try? await self.engine.render(wav: wav),
                   let decoded = await ClipDecoder.frames(of: clip) {
                    frames = decoded.frames
                    fps = decoded.fps
                    try? FileManager.default.removeItem(at: clip)
                }
                try? FileManager.default.removeItem(at: wav)
            }
            return Prepared(text: text, audio: audio, envelope: PCM.envelope(audio), frames: frames, fps: fps)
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
            while !self.pending.isEmpty, gen == self.generation {
                let job = self.pending.removeFirst()
                guard let item = await job.value, gen == self.generation else { continue }
                if !self.queued.isEmpty { self.queued.removeFirst() }
                self.nowSaying = item.text
                self.setSpeaking(true)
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
