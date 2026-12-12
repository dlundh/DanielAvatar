import AVFoundation

/// Turns text into audio in the avatar's voice: the owner's cloned voice (local engine),
/// Apple Personal Voice, or a built-in system voice.
@MainActor
final class VoiceSynth: ObservableObject {
    @Published private(set) var personalVoiceStatus: String = ""
    @Published var lastError: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var queueTail: Task<Void, Never>?
    weak var engine: LocalEngine?

    init() { refreshPersonalVoiceStatus() }

    func refreshPersonalVoiceStatus() {
        switch AVSpeechSynthesizer.personalVoiceAuthorizationStatus {
        case .authorized: personalVoiceStatus = personalVoices.isEmpty ? "Allowed, but no Personal Voice has been created yet" : "Ready"
        case .denied: personalVoiceStatus = "Denied in System Settings"
        case .unsupported: personalVoiceStatus = "Not supported on this Mac"
        default: personalVoiceStatus = "Not requested yet"
        }
    }

    func requestPersonalVoice() async {
        _ = await withCheckedContinuation { c in AVSpeechSynthesizer.requestPersonalVoiceAuthorization { c.resume(returning: $0) } }
        refreshPersonalVoiceStatus()
    }

    var personalVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.voiceTraits.contains(.isPersonalVoice) }
    }

    /// Natural-sounding English voices, best first: Premium, then Enhanced, then the compact defaults.
    /// Novelty voices (Zarvox, Trinoids, Bells…) are excluded.
    var systemVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") && !$0.voiceTraits.contains(.isPersonalVoice) && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { a, b in
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                let ua = a.language == "en-US", ub = b.language == "en-US"
                if ua != ub { return ua }
                return a.name < b.name
            }
    }

    /// True when only the compact (robotic) system voices are installed.
    var onlyCompactVoices: Bool { !systemVoices.contains { $0.quality != .default } }

    /// Synthesizes one sentence. Calls are serialized so sentences come out in order.
    func synthesize(_ text: String, settings: AppSettings) async -> AVAudioPCMBuffer? {
        let previous = queueTail
        let job = Task<AVAudioPCMBuffer?, Never> { @MainActor in
            await previous?.value
            return await self.render(text, settings: settings)
        }
        queueTail = Task { _ = await job.value }
        return await job.value
    }

    private func render(_ text: String, settings: AppSettings) async -> AVAudioPCMBuffer? {
        if settings.voiceEngine == .cloned, let profile = settings.voiceProfile, let engine {
            do {
                let url = try await engine.say(text, model: settings.cloneModel, reference: profile.referenceFile,
                                               referenceText: profile.referenceText, speed: settings.cloneSpeed)
                defer { try? FileManager.default.removeItem(at: url) }
                if let buf = PCM.read(url) { return buf }
            } catch {
                lastError = "Cloned voice failed (\(error.localizedDescription)); using the system voice."
            }
        }
        return await speakToBuffer(text, settings: settings)
    }

    private func voice(for settings: AppSettings) -> AVSpeechSynthesisVoice? {
        if settings.voiceEngine == .personal, let v = personalVoices.first { return v }
        if !settings.systemVoiceID.isEmpty, let v = AVSpeechSynthesisVoice(identifier: settings.systemVoiceID) { return v }
        return systemVoices.first ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    private func speakToBuffer(_ text: String, settings: AppSettings) async -> AVAudioPCMBuffer? {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice(for: settings)
        utterance.rate = Float(settings.speechRate)
        var parts: [AVAudioPCMBuffer] = []
        return await withCheckedContinuation { (c: CheckedContinuation<AVAudioPCMBuffer?, Never>) in
            var finished = false
            synthesizer.write(utterance) { buffer in
                guard !finished else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    finished = true
                    c.resume(returning: PCM.concat(parts))
                    return
                }
                if let converted = PCM.convert(pcm) { parts.append(converted) }
            }
        }
    }
}

/// Splits streaming text into speakable sentences.
struct SentenceSplitter {
    private var pending = ""
    /// Lets the very first chunk end at a comma so speech starts sooner.
    var eager = true
    private var emitted = false

    mutating func push(_ delta: String) -> [String] {
        pending += delta
        var out: [String] = []
        if eager, !emitted, let r = firstClauseBoundary() {
            let clause = Self.clean(String(pending[..<r]))
            pending = String(pending[r...])
            if !clause.isEmpty { out.append(clause); emitted = true }
        }
        while let r = nextBoundary() {
            let sentence = String(pending[..<r]).trimmingCharacters(in: .whitespacesAndNewlines)
            pending = String(pending[r...])
            if !sentence.isEmpty { out.append(Self.clean(sentence)) }
        }
        if !out.isEmpty { emitted = true }
        return out.filter { !$0.isEmpty }
    }

    private func firstClauseBoundary() -> String.Index? {
        guard pending.count >= 28 else { return nil }
        var i = pending.index(pending.startIndex, offsetBy: 24)
        while i < pending.endIndex {
            let ch = pending[i]
            let next = pending.index(after: i)
            if ",;:—".contains(ch), next < pending.endIndex, pending[next].isWhitespace { return next }
            i = next
        }
        return nil
    }

    mutating func flush() -> String? {
        let s = Self.clean(pending.trimmingCharacters(in: .whitespacesAndNewlines))
        pending = ""
        return s.isEmpty ? nil : s
    }

    private func nextBoundary() -> String.Index? {
        var i = pending.startIndex
        while i < pending.endIndex {
            let ch = pending[i]
            let next = pending.index(after: i)
            if ".!?".contains(ch) || ch == "\n" {
                if next < pending.endIndex, pending[next].isWhitespace {
                    let length = pending.distance(from: pending.startIndex, to: i)
                    if length >= 12 || ch == "\n" { return next }
                }
            }
            i = next
        }
        // Long run without punctuation: break at a comma so speech can start.
        if pending.count > 220, let comma = pending.lastIndex(of: ",") { return pending.index(after: comma) }
        return nil
    }

    /// Splits a long sentence at natural pauses (commas, semicolons, dashes, "and"/"but"/"so"/"because")
    /// into pieces of roughly a dozen words, so each piece is quick to voice and speech never runs dry.
    /// The first piece of a reply: short (about 4–7 words, ending at a natural pause where possible), because
    /// how fast it's voiced decides how soon the avatar starts talking. The rest follows in normal phrases.
    static func openingPhrases(_ sentence: String) -> [String] {
        let words = sentence.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count > 9 else { return [sentence] }
        var cut = 0
        for i in 3..<min(8, words.count - 3) where words[i].last.map({ ",;:—".contains($0) }) == true { cut = i + 1; break }
        if cut == 0 {
            let joiners: Set<String> = ["and", "but", "so", "because", "which", "while", "then", "or", "that", "with", "for", "to"]
            if let j = (4..<min(8, words.count - 3)).first(where: { joiners.contains(words[$0].lowercased()) }) { cut = j } else { cut = 6 }
        }
        let head = words[..<cut].joined(separator: " ")
        let tail = words[cut...].joined(separator: " ")
        return [head] + phrases(tail)
    }

    static func phrases(_ sentence: String, maxWords: Int = 14) -> [String] {
        let words = sentence.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count > maxWords else { return [sentence] }
        var out: [String] = []
        var current: [String] = []
        let joiners: Set<String> = ["and", "but", "so", "because", "which", "while", "then", "or"]
        for (i, w) in words.enumerated() {
            let lower = w.lowercased()
            let remaining = words.count - i
            // Break before a joining word, or after punctuation, once the piece has some substance.
            if current.count >= 6, remaining >= 4, joiners.contains(lower) {
                out.append(current.joined(separator: " ")); current = []
            }
            current.append(w)
            let punct = w.last.map { ",;:—".contains($0) } ?? false
            if (current.count >= 6 && punct && remaining > 3) || current.count >= maxWords + 4 {
                out.append(current.joined(separator: " ")); current = []
            }
        }
        if !current.isEmpty {
            if current.count < 3, let last = out.popLast() { out.append(last + " " + current.joined(separator: " ")) }
            else { out.append(current.joined(separator: " ")) }
        }
        return out
    }

    /// Strips markdown and symbols that shouldn't be read aloud.
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[*_`#>|]+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"^\s*([-•]|\d+\.)\s+"#, with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
