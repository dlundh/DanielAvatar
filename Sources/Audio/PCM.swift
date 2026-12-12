import AVFoundation
import Accelerate

/// Helpers for moving audio between the synthesizers, the avatar, the meeting tap and the speakers.
enum PCM {
    /// The one format the app uses internally: 48 kHz mono float.
    static let standard = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat = standard) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        guard buffer.frameLength > 0, let converter = AVAudioConverter(from: buffer.format, to: format) else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4096
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil ? out : nil
    }

    static func concat(_ buffers: [AVAudioPCMBuffer], format: AVAudioFormat = standard) -> AVAudioPCMBuffer? {
        let total = buffers.reduce(0) { $0 + Int($1.frameLength) }
        guard total > 0, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)),
              let dst = out.floatChannelData?[0] else { return nil }
        var offset = 0
        for b in buffers {
            guard let src = b.floatChannelData?[0] else { continue }
            dst.advanced(by: offset).update(from: src, count: Int(b.frameLength))
            offset += Int(b.frameLength)
        }
        out.frameLength = AVAudioFrameCount(offset)
        return out
    }

    static func samples(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let p = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(buffer.frameLength)))
    }

    static func buffer(from samples: [Float], sampleRate: Double = 48_000) -> AVAudioPCMBuffer? {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(max(1, samples.count))),
              let dst = out.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: samples.count) }
        out.frameLength = AVAudioFrameCount(samples.count)
        return out
    }

    /// Mouth-opening envelope: RMS loudness per video frame, normalized to 0…1.
    static func envelope(_ buffer: AVAudioPCMBuffer, fps: Double = 30) -> [Float] {
        let s = samples(buffer)
        let hop = max(1, Int(buffer.format.sampleRate / fps))
        var env: [Float] = []
        env.reserveCapacity(s.count / hop + 1)
        var i = 0
        while i < s.count {
            let n = min(hop, s.count - i)
            var rms: Float = 0
            s.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + i, 1, &rms, vDSP_Length(n)) }
            env.append(rms)
            i += hop
        }
        let peak = max(env.max() ?? 0, 0.02)
        // Compress so quiet syllables still move the mouth; smooth so it doesn't flicker.
        var smoothed: [Float] = []
        var prev: Float = 0
        for v in env {
            let x = min(1, pow(v / peak, 0.6))
            prev = x > prev ? prev + (x - prev) * 0.7 : prev + (x - prev) * 0.35
            smoothed.append(prev)
        }
        return smoothed
    }

    static func read(_ url: URL) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return nil }
        do { try file.read(into: buf) } catch { return nil }
        return convert(buf)
    }

    static func writeWAV(_ buffer: AVAudioPCMBuffer, to url: URL, sampleRate: Double? = nil) throws {
        var source = buffer
        if let sr = sampleRate, sr != buffer.format.sampleRate,
           let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1), let c = convert(buffer, to: fmt) { source = c }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: source.format.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: source)
    }

    static func slice(_ buffer: AVAudioPCMBuffer, from start: Double, duration: Double) -> AVAudioPCMBuffer? {
        let s = samples(buffer)
        let sr = buffer.format.sampleRate
        let a = max(0, Int(start * sr)), b = min(s.count, a + Int(duration * sr))
        guard b > a else { return nil }
        return self.buffer(from: Array(s[a..<b]), sampleRate: sr)
    }

    /// Converts a ScreenCaptureKit / capture-session audio sample buffer to the standard format.
    static func from(sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = sampleBuffer.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return nil }
        var asbd = asbdPtr.pointee
        guard let fmt = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else { return nil }
        return convert(pcm)
    }
}
