import AVFoundation
import Speech

/// On-device speech-to-text. Listens either to the microphone (talking to the avatar) or to
/// audio fed in from a meeting app. Emits one finished utterance each time the speaker pauses.
@MainActor
final class SpeechListener: ObservableObject {
    @Published private(set) var partial = ""
    @Published private(set) var isListening = false
    @Published var lastError: String?

    var onUtterance: ((String) -> Void)?
    /// Called as words are recognized, before the speaker pauses (used to detect interruptions).
    var onPartial: ((String) -> Void)?
    /// While true, audio is ignored (the avatar is talking in talk mode).
    var muted = false { didSet { if muted { resetUtterance() } } }
    /// How long a pause ends an utterance.
    var endpointSilence: TimeInterval = 0.9

    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var taskGeneration = 0
    private var requestStarted = Date()
    private var lastChange = Date()
    private var tick: Timer?
    private let engine = AVAudioEngine()
    private var usingMic = false

    init(locale: Locale = Locale(identifier: "en-US")) {
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        return speech && mic
    }

    func startMicrophone() {
        guard !isListening else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { lastError = "No microphone available"; return }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buffer, _ in
            guard let converted = PCM.convert(buffer) else { return }
            Task { @MainActor in self?.feed(converted) }
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            lastError = "Microphone: \(error.localizedDescription)"
            return
        }
        usingMic = true
        begin()
    }

    /// Start without the microphone; audio arrives through `feed(_:)`.
    func startExternal() {
        guard !isListening else { return }
        usingMic = false
        begin()
    }

    func stop() {
        tick?.invalidate(); tick = nil
        if usingMic {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        task?.cancel(); task = nil
        request = nil
        partial = ""
        isListening = false
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard isListening, !muted else { return }
        request?.append(buffer)
    }

    private func begin() {
        guard let recognizer, recognizer.isAvailable else { lastError = "Speech recognition isn't available"; return }
        isListening = true
        newRequest()
        tick = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkEndpoint() }
        }
    }

    private func newRequest() {
        guard let recognizer else { return }
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        requestStarted = Date()
        taskGeneration += 1
        let generation = taskGeneration
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            Task { @MainActor in
                guard let self, generation == self.taskGeneration else { return }
                if let text, text != self.partial {
                    self.partial = text
                    self.lastChange = Date()
                    self.onPartial?(text)
                }
                if isFinal { self.finishUtterance() }
                else if error != nil, self.isListening { self.finishUtterance() }
            }
        }
    }

    private func checkEndpoint() {
        guard isListening else { return }
        let quiet = Date().timeIntervalSince(lastChange)
        if !partial.isEmpty, quiet > endpointSilence {
            finishUtterance()
        } else if partial.isEmpty, Date().timeIntervalSince(requestStarted) > 50 {
            newRequest()   // recognition requests are capped at about a minute
        }
    }

    private func finishUtterance() {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        if isListening { newRequest() }
        if !text.isEmpty { onUtterance?(text) }
    }

    /// Drops whatever has been heard so far in the current utterance.
    func discardCurrent() { resetUtterance() }

    private func resetUtterance() {
        partial = ""
        if isListening { newRequest() }
    }

    /// One-shot transcription of a recorded file (Voice Lab).
    static func transcribe(_ url: URL) async -> String? {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else { return nil }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        return await withCheckedContinuation { c in
            var done = false
            recognizer.recognitionTask(with: req) { result, error in
                guard !done else { return }
                if let result, result.isFinal { done = true; c.resume(returning: result.bestTranscription.formattedString) }
                else if error != nil { done = true; c.resume(returning: result?.bestTranscription.formattedString) }
            }
        }
    }

    /// Word timings for a recorded file, used to cut a clean reference clip with a matching transcript.
    static func transcribeWithTimings(_ url: URL) async -> [(word: String, start: Double, end: Double)] {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else { return [] }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        return await withCheckedContinuation { c in
            var done = false
            recognizer.recognitionTask(with: req) { result, error in
                guard !done else { return }
                if let result, result.isFinal {
                    done = true
                    c.resume(returning: result.bestTranscription.segments.map { ($0.substring, $0.timestamp, $0.timestamp + $0.duration) })
                } else if error != nil {
                    done = true
                    c.resume(returning: result?.bestTranscription.segments.map { ($0.substring, $0.timestamp, $0.timestamp + $0.duration) } ?? [])
                }
            }
        }
    }
}
