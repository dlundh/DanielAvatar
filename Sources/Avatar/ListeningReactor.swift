import AVFoundation
import Foundation

/// Listening like a person does: small nods at the natural pauses of whoever is talking (after they've spoken
/// for a while), never on a schedule, never while the avatar itself is speaking. Fed with the other side's audio.
@MainActor
final class ListeningReactor {
    var canReact: () -> Bool = { false }
    var react: () -> Void = {}

    private var noiseFloor: Float = 0.004
    private var speakingSince: Date?
    private var lastVoice = Date.distantPast
    private var lastReaction = Date.distantPast
    private var pauseHandled = true

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += ch[i] * ch[i] }
        level(sqrt(sum / Float(buffer.frameLength)))
    }

    private func level(_ rms: Float) {
        let now = Date()
        // Track the quiet level slowly so a noisy room doesn't count as talking.
        noiseFloor = rms < noiseFloor ? noiseFloor * 0.9 + rms * 0.1 : noiseFloor * 0.9995 + rms * 0.0005
        let voiced = rms > max(0.008, noiseFloor * 4)
        if voiced {
            if speakingSince == nil || now.timeIntervalSince(lastVoice) > 1.2 { speakingSince = now }
            lastVoice = now
            pauseHandled = false
            return
        }
        // A pause of 0.45–1 s after at least 2 s of talking: a natural moment to nod.
        let pause = now.timeIntervalSince(lastVoice)
        guard !pauseHandled, pause > 0.45, let since = speakingSince else { return }
        pauseHandled = true
        guard pause < 1.0, lastVoice.timeIntervalSince(since) > 2.0,
              now.timeIntervalSince(lastReaction) > 4.5, canReact(), Double.random(in: 0..<1) < 0.5 else { return }
        lastReaction = now
        react()
    }
}
