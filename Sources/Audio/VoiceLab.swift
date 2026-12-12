import AVFoundation
import Accelerate

/// Records or imports the owner's voice, analyzes it, and prepares a clean reference clip for cloning.
@MainActor
final class VoiceLab: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var status = ""
    @Published private(set) var analyzing = false

    static let script = """
    Hi, this is a sample of my natural speaking voice. I'm recording it so my assistant can sound like me in meetings. \
    Let me walk you through how a typical week goes. On Monday I usually review what shipped and what's still blocked. \
    Then I check in with the team, answer questions about the code base, and figure out what we should prioritize next. \
    Honestly, the best part of the job is solving a tricky problem with someone, and the worst part is waiting on a slow build. \
    If you have questions, just ask. I'm happy to dig into the details, or keep it high level if that's more useful.
    """

    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private var currentFile: URL?

    func startRecording() {
        let url = Paths.voiceLab.appendingPathComponent("sample-\(Int(Date().timeIntervalSince1970)).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        do {
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.isMeteringEnabled = true
            r.record()
            recorder = r
            currentFile = url
            isRecording = true
            status = "Recording… read the script at your normal pace."
            meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let r = self.recorder else { return }
                    r.updateMeters()
                    self.level = max(0, min(1, (r.averagePower(forChannel: 0) + 50) / 50))
                    self.elapsed = r.currentTime
                }
            }
        } catch {
            status = "Couldn't start recording: \(error.localizedDescription)"
        }
    }

    func stopRecording() -> URL? {
        recorder?.stop()
        meter?.invalidate()
        isRecording = false
        level = 0
        recorder = nil
        return currentFile
    }

    /// Copies an existing recording (any format AVFoundation reads) into the lab as WAV.
    func importRecording(_ url: URL) -> URL? {
        guard let buf = PCM.read(url) else { status = "Couldn't read that file."; return nil }
        let dest = Paths.voiceLab.appendingPathComponent("import-\(Int(Date().timeIntervalSince1970)).wav")
        do { try PCM.writeWAV(buf, to: dest) } catch { status = error.localizedDescription; return nil }
        return dest
    }

    /// Measures pitch, pace, pauses and loudness, and cuts the best 8–15 s reference clip.
    func analyze(_ url: URL) async -> VoiceProfile? {
        analyzing = true
        defer { analyzing = false }
        status = "Analyzing your voice…"
        guard let buffer = PCM.read(url) else { status = "Couldn't read the recording."; return nil }
        let samples = PCM.samples(buffer)
        let sr = buffer.format.sampleRate
        let duration = Double(samples.count) / sr
        guard duration >= 10 else { status = "Record at least 10 seconds (30–60 is better)."; return nil }

        // Frame-level features (40 ms frames, 10 ms hop).
        let frame = Int(0.04 * sr), hop = Int(0.01 * sr)
        var rmsDB: [Float] = []
        var pitches: [Double] = []
        var i = 0
        while i + frame < samples.count {
            var rms: Float = 0
            samples.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i, 1, &rms, vDSP_Length(frame)) }
            let db = 20 * log10(max(rms, 1e-6))
            rmsDB.append(db)
            i += hop
        }
        let loudest = rmsDB.sorted()[Int(Double(rmsDB.count) * 0.95)]
        let voicedThreshold = loudest - 25
        var voiced = 0
        i = 0
        var f = 0
        while i + frame < samples.count, f < rmsDB.count {
            if rmsDB[f] > voicedThreshold {
                voiced += 1
                if f % 3 == 0, let p = Self.pitch(samples, start: i, length: frame, sampleRate: sr) { pitches.append(p) }
            }
            i += hop; f += 1
        }
        let pauseRatio = 1 - Double(voiced) / Double(max(1, rmsDB.count))
        let sortedP = pitches.sorted()
        let median = sortedP.isEmpty ? 0 : sortedP[sortedP.count / 2]
        let p10 = sortedP.isEmpty ? 0 : sortedP[Int(Double(sortedP.count) * 0.1)]
        let p90 = sortedP.isEmpty ? 0 : sortedP[Int(Double(sortedP.count) * 0.9)]
        let rangeST = p10 > 0 ? 12 * log2(p90 / p10) : 0
        let voicedDB = rmsDB.filter { $0 > voicedThreshold }
        let loudness = Double(voicedDB.reduce(0, +)) / Double(max(1, voicedDB.count))

        status = "Transcribing…"
        let words = await SpeechListener.transcribeWithTimings(url)
        let speakingTime = max(1, duration * (1 - pauseRatio * 0.5))
        let wpm = words.isEmpty ? 150 : Double(words.count) / speakingTime * 60

        // Pick the reference window: 8–15 s, starting and ending on word boundaries, densest in speech.
        var best: (start: Double, end: Double, text: String, score: Double)?
        if !words.isEmpty {
            for a in 0..<words.count {
                var b = a
                while b + 1 < words.count, words[b + 1].end - words[a].start <= 15 { b += 1 }
                let span = words[b].end - words[a].start
                guard span >= 8 else { continue }
                let wordsIn = Double(b - a + 1)
                let score = wordsIn / span + (span >= 10 ? 0.5 : 0)
                if best == nil || score > best!.score {
                    best = (words[a].start, words[b].end, words[a...b].map(\.word).joined(separator: " "), score)
                }
            }
        }
        let start = max(0, (best?.start ?? 1) - 0.15)
        let end = min(duration, (best?.end ?? min(duration, 13)) + 0.25)
        let refURL = Paths.voiceLab.appendingPathComponent("reference.wav")
        if let clip = PCM.slice(buffer, from: start, duration: end - start) {
            try? PCM.writeWAV(clip, to: refURL, sampleRate: 24_000)
        }
        var refText = best?.text ?? ""
        if refText.isEmpty { refText = await SpeechListener.transcribe(refURL) ?? "" }

        status = "Done."
        return VoiceProfile(sampleFile: url.path, referenceFile: refURL.path, referenceText: refText,
                            medianPitchHz: median, pitchRangeSemitones: rangeST, wordsPerMinute: wpm,
                            pauseRatio: pauseRatio, loudnessDB: loudness, analyzedAt: Date())
    }

    /// Autocorrelation pitch estimate (70–400 Hz), nil if the frame isn't clearly voiced.
    private static func pitch(_ s: [Float], start: Int, length: Int, sampleRate: Double) -> Double? {
        let minLag = Int(sampleRate / 400), maxLag = min(length - 1, Int(sampleRate / 70))
        guard maxLag > minLag else { return nil }
        var energy: Float = 0
        s.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + start, 1, &energy, vDSP_Length(length)) }
        guard energy > 0 else { return nil }
        var bestLag = 0
        var bestCorr: Float = 0
        s.withUnsafeBufferPointer { p in
            let base = p.baseAddress! + start
            for lag in minLag...maxLag {
                var c: Float = 0
                vDSP_dotpr(base, 1, base + lag, 1, &c, vDSP_Length(length - lag))
                if c > bestCorr { bestCorr = c; bestLag = lag }
            }
        }
        guard bestLag > 0, bestCorr / energy > 0.45 else { return nil }
        return sampleRate / Double(bestLag)
    }
}
