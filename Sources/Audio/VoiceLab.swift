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
    /// Other steady clips you can audition and switch to (best first; the first one is in use after an analysis).
    @Published private(set) var candidates: [Candidate] = []

    struct Candidate: Identifiable, Equatable {
        let id = UUID()
        let file: URL
        let text: String
        let source: String          // which recording it came from
        let steadiness: String      // "very steady", "steady", "lively"
        let score: Double
    }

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
        var pitchTimes: [Double] = []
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
                if f % 3 == 0, let p = Self.pitch(samples, start: i, length: frame, sampleRate: sr) {
                    pitches.append(p); pitchTimes.append(Double(i) / sr)
                }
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

        // Pick the reference window: 8–15 s on word boundaries, full of speech, and above all *steady*: the voice
        // model copies the delivery of this clip, so a raised, excited moment in it turns up in random places later.
        let windows = Self.rankWindows(words: words, pitches: pitches, pitchTimes: pitchTimes, median: median, rangeST: rangeST)
        let best = windows.first
        let start = max(0, (best?.start ?? 1) - 0.15)
        let end = min(duration, (best?.end ?? min(duration, 13)) + 0.25)
        let stamp = Int(Date().timeIntervalSince1970)
        let refURL = Paths.voiceLab.appendingPathComponent("reference-\(stamp).wav")
        if let clip = PCM.slice(buffer, from: start, duration: end - start) {
            try? PCM.writeWAV(clip, to: refURL, sampleRate: 24_000)
        }
        var refText = best?.text ?? ""
        if refText.isEmpty { refText = await SpeechListener.transcribe(refURL) ?? "" }
        // Keep the next best (non-overlapping) windows to audition.
        var found: [Candidate] = []
        if let best { found.append(Candidate(file: refURL, text: refText, source: url.lastPathComponent, steadiness: best.label, score: best.score)) }
        for (n, w) in windows.dropFirst().prefix(2).enumerated() {
            let f = Paths.voiceLab.appendingPathComponent("reference-\(stamp)-\(n + 2).wav")
            if let clip = PCM.slice(buffer, from: max(0, w.start - 0.15), duration: min(duration, w.end + 0.25) - max(0, w.start - 0.15)),
               (try? PCM.writeWAV(clip, to: f, sampleRate: 24_000)) != nil {
                found.append(Candidate(file: f, text: w.text, source: url.lastPathComponent, steadiness: w.label, score: w.score))
            }
        }
        candidates = found
        status = "Done."
        return VoiceProfile(sampleFile: url.path, referenceFile: refURL.path, referenceText: refText,
                            medianPitchHz: median, pitchRangeSemitones: rangeST, wordsPerMinute: wpm,
                            pauseRatio: pauseRatio, loudnessDB: loudness, analyzedAt: Date())
    }

    struct Window { let start: Double; let end: Double; let text: String; let score: Double; let label: String }

    /// Ranks 8–15 s windows: dense speech, close to your usual pitch, narrow range, no raised/excited moments.
    /// Returns the best non-overlapping windows first.
    static func rankWindows(words: [(word: String, start: Double, end: Double)], pitches: [Double], pitchTimes: [Double],
                            median: Double, rangeST: Double) -> [Window] {
        guard !words.isEmpty else { return [] }
        func st(_ a: Double, _ b: Double) -> Double { 12 * log2(max(a, 1) / max(b, 1)) }
        var all: [Window] = []
        for a in 0..<words.count {
            var b = a
            while b + 1 < words.count, words[b + 1].end - words[a].start <= 15 { b += 1 }
            let span = words[b].end - words[a].start
            guard span >= 8 else { continue }
            let density = Double(b - a + 1) / span
            // Pitch inside the window.
            let inside = zip(pitchTimes, pitches).filter { $0.0 >= words[a].start && $0.0 <= words[b].end }.map(\.1).sorted()
            var steadiness = 0.0, label = "steady"
            if inside.count >= 8, median > 0 {
                let m = inside[inside.count / 2]
                let p10 = inside[Int(Double(inside.count) * 0.1)], p90 = inside[Int(Double(inside.count) * 0.9)]
                let offCentre = abs(st(m, median))                         // semitones away from your usual pitch
                let range = st(p90, p10)                                   // how much the pitch moves
                let raised = Double(inside.filter { st($0, median) > 5 }.count) / Double(inside.count)  // excited moments
                steadiness = -0.35 * offCentre - 0.12 * max(0, range - max(4, rangeST * 0.8)) - 8 * raised
                label = raised < 0.02 && range < max(5, rangeST) ? "very steady" : (raised < 0.06 ? "steady" : "lively")
            }
            let score = density + (span >= 10 ? 0.5 : 0) + steadiness
            all.append(Window(start: words[a].start, end: words[b].end,
                              text: words[a...b].map(\.word).joined(separator: " "), score: score, label: label))
        }
        var picked: [Window] = []
        for w in all.sorted(by: { $0.score > $1.score }) where !picked.contains(where: { w.start < $0.end && $0.start < w.end }) {
            picked.append(w)
            if picked.count == 3 { break }
        }
        return picked
    }

    /// Looks through several recordings (your voice sample and training sessions) for the steadiest clips.
    func searchAll(_ files: [URL]) async -> [Candidate] {
        var all: [Candidate] = []
        for (n, f) in files.enumerated() {
            status = "Looking for steady clips (\(n + 1) of \(files.count))…"
            if await analyze(f) != nil { all += candidates }
        }
        candidates = Array(all.sorted { $0.score > $1.score }.prefix(3))
        status = candidates.isEmpty ? "No clips of 8 seconds or more found." : "Found \(candidates.count) steady clips — listen and pick one."
        return candidates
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
