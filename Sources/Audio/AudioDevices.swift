import AVFoundation
import CoreAudio
import AudioToolbox

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let inputs: Int
    let outputs: Int
}

/// Core Audio device lookup, plus switching the system default microphone (used so meeting apps
/// set to "Default" hear the avatar through the virtual microphone, and hear you again afterwards).
enum AudioDevices {
    static func all() -> [AudioDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            AudioDevice(id: id, name: string(id, kAudioObjectPropertyName) ?? "Device \(id)",
                        uid: string(id, kAudioDevicePropertyDeviceUID) ?? "",
                        inputs: channels(id, scope: kAudioObjectPropertyScopeInput),
                        outputs: channels(id, scope: kAudioObjectPropertyScopeOutput))
        }
    }

    static func find(_ nameContains: String, output: Bool? = nil) -> AudioDevice? {
        all().first { d in
            d.name.localizedCaseInsensitiveContains(nameContains) &&
                (output == nil || (output! ? d.outputs > 0 : d.inputs > 0))
        }
    }

    static var defaultInput: AudioDeviceID { systemDevice(kAudioHardwarePropertyDefaultInputDevice) }
    static var defaultOutput: AudioDeviceID { systemDevice(kAudioHardwarePropertyDefaultOutputDevice) }

    /// True while an app (matched by bundle-ID prefix, helpers included) is recording audio — e.g. Teams during a call.
    static func appIsCapturing(bundlePrefix: String) -> Bool {
        func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        }
        var a = addr(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return false }
        for id in ids {
            var b = addr(kAudioProcessPropertyBundleID)
            var name: Unmanaged<CFString>?
            var ns = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &b, 0, nil, &ns, &name) == noErr,
                  let bid = name?.takeRetainedValue() as String?, bid.hasPrefix(bundlePrefix) else { continue }
            var r = addr(kAudioProcessPropertyIsRunningInput)
            var v: UInt32 = 0
            var vs = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &r, 0, nil, &vs, &v) == noErr, v != 0 { return true }
        }
        return false
    }

    // Crash safety: the Mac's microphone before a meeting switched it to the virtual mic, kept on disk
    // so a quit, crash or restart mid-meeting can put it back on the next launch.
    private static let savedMicKey = "micBeforeMeeting"
    static func rememberMicBeforeMeeting(_ id: AudioDeviceID) {
        if let d = all().first(where: { $0.id == id }) { UserDefaults.standard.set(d.uid, forKey: savedMicKey) }
    }
    static func forgetMicBeforeMeeting() { UserDefaults.standard.removeObject(forKey: savedMicKey) }

    /// At launch (no meeting running): if the Mac's microphone is still the virtual mic, switch it back.
    static func repairDefaultMicIfStuck(virtualName: String) {
        let current = all().first(where: { $0.id == defaultInput })
        guard let current, current.name.localizedCaseInsensitiveContains(virtualName) || current.name.localizedCaseInsensitiveContains("BlackHole") else {
            forgetMicBeforeMeeting(); return
        }
        let saved = UserDefaults.standard.string(forKey: savedMicKey).flatMap { uid in all().first(where: { $0.uid == uid && $0.inputs > 0 }) }
        let fallback = all().first(where: { $0.inputs > 0 && $0.name.localizedCaseInsensitiveContains("MacBook") })
            ?? all().first(where: { $0.inputs > 0 && !$0.name.localizedCaseInsensitiveContains("BlackHole") })
        if let target = saved ?? fallback, setDefaultInput(target.id) {
            Diagnostics.log("The Mac's microphone was left on \(current.name) after a meeting; switched it back to \(target.name)")
        }
        forgetMicBeforeMeeting()
    }

    @discardableResult
    static func setDefaultInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var dev = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
    }

    static func name(of id: AudioDeviceID) -> String { string(id, kAudioObjectPropertyName) ?? "Unknown" }

    private static func systemDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Plays the avatar's speech. One instance plays to the speakers (talk mode, local monitoring),
/// another plays into the virtual microphone during meetings.
final class AudioOut {
    private let engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
    private let shared: Bool
    private(set) var deviceID: AudioDeviceID?
    var volume: Float { get { player.volume } set { player.volume = newValue } }

    /// `sharedEngine`: play through another engine (the microphone's, so Apple's echo cancellation knows what
    /// the speakers are playing and removes it from what the microphone hears).
    init(sharedEngine: AVAudioEngine? = nil) {
        engine = sharedEngine ?? AVAudioEngine()
        shared = sharedEngine != nil
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: PCM.standard)
        // A meeting app changing the device's format stops the engine; bring it back on the same device.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, !self.shared, Date().timeIntervalSince(self.lastRebuild) > 2 else { return }
            self.lastRebuild = Date()
            Diagnostics.log("Audio out: device configuration changed; restarting output")
            self.rebuild()
            _ = DACatchObjC { self.player.play() }
        }
    }
    private var configObserver: NSObjectProtocol?
    private var lastRebuild = Date.distantPast
    deinit { if let o = configObserver { NotificationCenter.default.removeObserver(o) } }

    /// Routes output to a specific device (nil = system default).
    func setDevice(_ id: AudioDeviceID?) {
        guard !shared, id != deviceID else { return }
        let wasRunning = engine.isRunning
        _ = DACatchObjC { self.player.stop() }
        engine.stop()
        deviceID = id
        if var dev = id ?? Optional(AudioDevices.defaultOutput), let unit = engine.outputNode.audioUnit {
            let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
            var now = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &now, &size)
            let name = AudioDevices.all().first { $0.id == now }?.name ?? "?"
            Diagnostics.log("Audio out → device \(dev): status \(st), now playing to \(name)")
        }
        _ = DACatchObjC { self.engine.connect(self.engine.mainMixerNode, to: self.engine.outputNode, format: nil) }
        lastRebuild = Date()
        if wasRunning { try? start() }
    }

    func start() throws {
        if engine.isRunning, player.isPlaying { return }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        // Stopping the engine (e.g. to switch to the virtual microphone) halts the player too, but it can
        // still report isPlaying — so buffers queue up and are never heard. Always restart it with the engine.
        try playSafely()
    }

    /// AVAudioPlayerNode.play() raises an Objective-C exception (which would freeze and crash the app) if the
    /// engine stopped underneath it — e.g. a meeting app reconfiguring the device. Catch it and rebuild once.
    private func playSafely() throws {
        if let err = DACatchObjC({ self.player.play() }) {
            Diagnostics.log("Audio out: player couldn't start (\(err.localizedDescription)); rebuilding the output")
            rebuild()
            if let err2 = DACatchObjC({ self.player.play() }) {
                Diagnostics.log("Audio out: still couldn't start (\(err2.localizedDescription))")
                throw err2
            }
        }
    }

    /// Reconnects the player and output and restarts the engine on the current device.
    private func rebuild() {
        _ = DACatchObjC {
            self.player.stop()
            if !self.shared { self.engine.stop() }
            self.engine.disconnectNodeOutput(self.player)
            self.engine.connect(self.player, to: self.engine.mainMixerNode, format: PCM.standard)
            if !self.shared { self.engine.connect(self.engine.mainMixerNode, to: self.engine.outputNode, format: nil) }
        }
        if !shared, let id = deviceID, let unit = engine.outputNode.audioUnit {
            var dev = id
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        engine.prepare()
        try? engine.start()
    }

    /// Schedules safely: scheduling on a player whose engine stopped also raises an exception.
    private func scheduleSafely(_ work: @escaping () -> Void) -> Bool {
        if let err = DACatchObjC(work) {
            Diagnostics.log("Audio out: couldn't queue audio (\(err.localizedDescription))")
            return false
        }
        return true
    }

    /// Plays a buffer and returns when it has been heard (or when `stop()` is called).
    func play(_ buffer: AVAudioPCMBuffer) async {
        guard let buf = PCM.convert(buffer) else { return }
        do { try start() } catch { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ok = scheduleSafely {
                self.player.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in c.resume() }
            }
            if !ok { c.resume() }
        }
    }

    /// Fire-and-forget playback (used for the local monitor copy).
    func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard let buf = PCM.convert(buffer), (try? start()) != nil else { return }
        _ = scheduleSafely { self.player.scheduleBuffer(buf, completionHandler: nil) }
    }

    /// Schedules a buffer to be heard at wall-clock time `wallTime` (Unix seconds), compensating for device latency.
    func schedule(_ buffer: AVAudioPCMBuffer, atWallTime wallTime: Double) {
        guard let buf = PCM.convert(buffer), (try? start()) != nil else { return }
        let delta = wallTime - Date().timeIntervalSince1970 - outputLatency
        if delta <= 0.005 {
            _ = scheduleSafely { self.player.scheduleBuffer(buf, completionHandler: nil) }
        } else {
            let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: delta)
            _ = scheduleSafely { self.player.scheduleBuffer(buf, at: AVAudioTime(hostTime: host), options: [], completionHandler: nil) }
        }
    }

    func stop() { _ = DACatchObjC { self.player.stop() } }

    /// Seconds of audio the device adds before the listener hears it.
    var outputLatency: TimeInterval { engine.outputNode.presentationLatency }
}
