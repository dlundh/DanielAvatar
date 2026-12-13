import AVFoundation
import CoreMediaIO
import SystemExtensions
import CoreImage

/// Feeds avatar frames into the DanielAvatar Camera extension through its sink stream.
final class VirtualCameraFeeder: @unchecked Sendable {
    private var deviceID: CMIOObjectID = 0
    private var sinkStream: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private let lock = NSLock()
    private(set) var isConnected = false
    private var lastAttempt = Date.distantPast

    /// Called for every rendered frame; connects lazily once the extension is installed.
    func push(_ pixelBuffer: CVPixelBuffer) {
        lock.lock(); defer { lock.unlock() }
        if !isConnected {
            guard Date().timeIntervalSince(lastAttempt) > 3 else { return }
            lastAttempt = Date()
            guard connect() else { return }
        }
        guard let queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(AvatarShared.frameRate)),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
                                           makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                           sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sb).toOpaque())
    }

    private func connect() -> Bool {
        guard let dev = Self.devices().first(where: { Self.name(of: $0) == AvatarShared.cameraName }) else { return false }
        let streams = Self.streams(of: dev)
        guard streams.count >= 2 else { return false }
        deviceID = dev
        sinkStream = streams[1]
        var q: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(sinkStream, { _, _, _ in }, nil, &q)
        guard status == noErr, let q else { return false }
        queue = q.takeRetainedValue()
        guard CMIODeviceStartStream(deviceID, sinkStream) == noErr else { queue = nil; return false }
        isConnected = true
        return true
    }

    func disconnect() {
        lock.lock(); defer { lock.unlock() }
        if isConnected { CMIODeviceStopStream(deviceID, sinkStream) }
        isConnected = false
        queue = nil
    }

    static var isInstalled: Bool { devices().contains { name(of: $0) == AvatarShared.cameraName } }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func devices() -> [CMIOObjectID] {
        var addr = address(Int(kCMIOHardwarePropertyDevices))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    /// How many apps are showing DanielAvatar Camera (nil if the installed camera is too old to say).
    static var viewers: Int? {
        guard let id = devices().first(where: { name(of: $0) == AvatarShared.cameraName }) else { return nil }
        var addr = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(AvatarShared.viewersSelector),
                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        guard CMIOObjectHasProperty(id, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &value) == noErr,
              let value else { return nil }
        return Int(value.takeRetainedValue() as String)
    }

    private static func name(of id: CMIOObjectID) -> String? {
        var addr = address(Int(kCMIOObjectPropertyName))
        var name: Unmanaged<CFString>?
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(id, &addr, 0, nil, size, &used, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    private static func streams(of id: CMIOObjectID) -> [CMIOStreamID] {
        var addr = address(Int(kCMIODevicePropertyStreams))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOStreamID](repeating: 0, count: Int(size) / MemoryLayout<CMIOStreamID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(id, &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }
}

/// Installs / updates the camera system extension (app must run from /Applications).
@MainActor
final class CameraExtensionInstaller: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    @Published var status = ""
    /// Called after an install or update finishes (the app then needs a fresh start to talk to the new camera).
    var onCompleted: (() -> Void)?

    func activate() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications") else {
            status = "Move DanielAvatar to /Applications first (./build.sh --install does this)."
            return
        }
        status = "Requesting install…"
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: AvatarShared.extensionBundleID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in self.status = "Approve “DanielAvatar Camera” in System Settings › General › Login Items & Extensions › Camera Extensions." }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            self.status = result == .completed ? "Camera installed. Pick “DanielAvatar Camera” in Teams, Zoom and Meet." : "Will finish after a restart."
            if result == .completed { self.onCompleted?() }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in self.status = "Install failed: \(error.localizedDescription)" }
    }
}

/// "Take over": sends your real camera and microphone through the virtual devices, so you can step in
/// without touching the meeting app's settings.
final class Passthrough: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "com.dlundh.DanielAvatar.passthrough")
    private let audioEngine = AVAudioEngine()
    weak var avatar: AvatarEngine?

    /// `micSink` receives your microphone audio (the app plays it into the virtual microphone).
    func start(realMic: AudioDeviceID?, micSink: @escaping (AVAudioPCMBuffer) -> Void) {
        if session.inputs.isEmpty,
           let cam = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified)
               .devices.first(where: { $0.localizedName != AvatarShared.cameraName && !$0.localizedName.contains("Virtual") }),
           let input = try? AVCaptureDeviceInput(device: cam) {
            session.beginConfiguration()
            if session.canAddInput(input) { session.addInput(input) }
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
        }
        videoQueue.async { self.session.startRunning() }
        avatar?.setMode(.passthrough)

        // Mic → virtual microphone. The meeting app's input is the virtual mic, so this engine
        // reads the real microphone directly (not the system default, which points at the virtual mic).
        let input = audioEngine.inputNode
        let mic = realMic ?? AudioDevices.all().first(where: { $0.inputs > 0 && !$0.name.localizedCaseInsensitiveContains("BlackHole") })?.id
        if let mic, let unit = input.audioUnit {
            var dev = mic
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buffer, _ in micSink(buffer) }
        try? audioEngine.start()
    }

    func stop() {
        videoQueue.async { self.session.stopRunning() }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        avatar?.setMode(.avatar)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = sampleBuffer.imageBuffer else { return }
        avatar?.pushPassthrough(CIImage(cvPixelBuffer: pb))
    }
}

/// "Your voice follows the camera": with the meeting app's microphone set to the virtual mic once, this sends your
/// real microphone into it whenever you're on your own camera, and stops the moment the avatar takes over.
/// So switching the camera is the only switch — no microphone changes mid-call.
@MainActor
final class MicBridge {
    private let engine = AVAudioEngine()
    private let out = AudioOut()
    private(set) var running = false

    func start(virtualMic: AudioDeviceID) {
        guard !running else { return }
        // Your real microphone: the current default, unless that's the virtual mic itself.
        let current = AudioDevices.all().first { $0.id == AudioDevices.defaultInput }
        let real = (current.flatMap { $0.name.localizedCaseInsensitiveContains("BlackHole") ? nil : $0 }
                    ?? AudioDevices.all().first { $0.inputs > 0 && $0.outputs == 0 && !$0.name.localizedCaseInsensitiveContains("BlackHole") })?.id
        guard let real, let unit = engine.inputNode.audioUnit else { return }
        var dev = real
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        out.setDevice(virtualMic)
        let fmt = engine.inputNode.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return }
        let sink = out
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 512, format: fmt) { buffer, _ in sink.enqueue(buffer) }
        do { try engine.start(); running = true; Diagnostics.log("[meeting] Your microphone → virtual mic (you're on your own camera)") }
        catch { Diagnostics.log("[meeting] Couldn't send your microphone to the virtual mic: \(error.localizedDescription)") }
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        out.stop()
        running = false
        Diagnostics.log("[meeting] Your microphone no longer goes to the virtual mic")
    }
}
