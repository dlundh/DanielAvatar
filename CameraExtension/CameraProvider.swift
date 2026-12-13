import Foundation
import CoreMediaIO
import CoreVideo
import IOKit.audio
import os.log

private let log = Logger(subsystem: "com.dlundh.DanielAvatar.CameraExtension", category: "camera")

/// The virtual camera. It exposes two streams:
///  - a **source** stream that meeting apps (Teams, Zoom, Meet) read like any webcam, and
///  - a **sink** stream the DanielAvatar app writes the avatar's frames into.
/// When the app isn't sending frames, the camera shows a dark standby frame.
final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: CameraStreamSource!
    private var sinkStream: CameraStreamSink!

    private var videoDescription: CMFormatDescription!
    private var bufferPool: CVPixelBufferPool!
    private let bufferAuxAttributes: NSDictionary = [kCVPixelBufferPoolAllocationThresholdKey: 8]

    private let queue = DispatchQueue(label: "com.dlundh.DanielAvatar.camera", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var sourceClients = 0
    private var sinkClient: CMIOExtensionClient?

    private var latestFrame: CVPixelBuffer?
    private var latestFrameAt: TimeInterval = 0
    private var placeholder: CVPixelBuffer?

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: UUID(uuidString: "6C1E7A0E-3D7B-4C47-9A10-DA0A7A7A0001")!,
                                     legacyDeviceID: nil, source: self)

        let width = AvatarShared.width, height = AvatarShared.height
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                       width: width, height: height, extensions: nil, formatDescriptionOut: &videoDescription)
        let attrs: NSDictionary = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs, &bufferPool)

        let frameDuration = CMTime(value: 1, timescale: Int32(AvatarShared.frameRate))
        let format = CMIOExtensionStreamFormat(formatDescription: videoDescription, maxFrameDuration: frameDuration,
                                               minFrameDuration: frameDuration, validFrameDurations: nil)
        sourceStream = CameraStreamSource(localizedName: "\(localizedName) Video", streamID: UUID(), format: format, owner: self)
        sinkStream = CameraStreamSink(localizedName: "\(localizedName) Input", streamID: UUID(), format: format, owner: self)
        do {
            try device.addStream(sourceStream.stream)
            try device.addStream(sinkStream.stream)
        } catch {
            log.error("Could not add streams: \(error.localizedDescription, privacy: .public)")
        }
    }

    static let viewersProperty = CMIOExtensionProperty(rawValue: AvatarShared.viewersProperty)
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel, Self.viewersProperty] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let props = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { props.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { props.model = AvatarShared.cameraModel }
        if properties.contains(Self.viewersProperty) {
            let n = sourceClients   // a momentarily stale count is fine
            props.setPropertyState(CMIOExtensionPropertyState(value: "\(n)" as NSString), forProperty: Self.viewersProperty)
        }
        return props
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: streaming

    func startSource() { queue.async { self.sourceClients += 1; self.updateTimer() } }
    func stopSource() { queue.async { self.sourceClients = max(0, self.sourceClients - 1); self.updateTimer() } }
    func startSink(client: CMIOExtensionClient) { queue.async { self.sinkClient = client; self.updateTimer() } }
    func stopSink() { queue.async { self.sinkClient = nil; self.latestFrame = nil; self.updateTimer() } }

    private func updateTimer() {
        let needed = sourceClients > 0 || sinkClient != nil
        if needed, timer == nil {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(AvatarShared.frameRate), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        } else if !needed, let t = timer {
            t.cancel()
            timer = nil
        }
    }

    private func tick() {
        if let client = sinkClient { consume(from: client) }
        if sourceClients > 0 { sendFrame() }
    }

    private func consume(from client: CMIOExtensionClient) {
        sinkStream.stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequence, _, _, _ in
            guard let self, let sampleBuffer else { return }
            if let image = CMSampleBufferGetImageBuffer(sampleBuffer) {
                self.queue.async {
                    self.latestFrame = image
                    self.latestFrameAt = ProcessInfo.processInfo.systemUptime
                }
            }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let output = CMIOExtensionScheduledOutput(sequenceNumber: sequence,
                                                      hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
            self.sinkStream.stream.notifyScheduledOutputChanged(output)
        }
    }

    private func sendFrame() {
        let fresh = ProcessInfo.processInfo.systemUptime - latestFrameAt < 2.0
        guard let pixelBuffer = (fresh ? latestFrame : nil) ?? standbyFrame() else { return }

        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        guard let format else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(AvatarShared.frameRate)),
                                        presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
                                                        makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                                        sampleTiming: &timing, sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else { return }
        sourceStream.stream.send(sampleBuffer, discontinuity: [], hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
    }

    /// A dark slate frame with a soft vignette, shown while the app isn't feeding the camera.
    private func standbyFrame() -> CVPixelBuffer? {
        if let placeholder { return placeholder }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, bufferPool, bufferAuxAttributes, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let cx = Double(width) / 2, cy = Double(height) / 2, maxD = sqrt(cx * cx + cy * cy)
            for y in 0..<height {
                let row = base + y * rowBytes
                for x in 0..<width {
                    let dx = Double(x) - cx, dy = Double(y) - cy
                    let v = 1.0 - 0.55 * (sqrt(dx * dx + dy * dy) / maxD)
                    row[x * 4 + 0] = UInt8(58 * v)   // B
                    row[x * 4 + 1] = UInt8(38 * v)   // G
                    row[x * 4 + 2] = UInt8(26 * v)   // R
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        placeholder = buffer
        return buffer
    }
}

final class CameraStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private weak var owner: CameraDeviceSource?

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, owner: CameraDeviceSource) {
        self.format = format
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }
    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { props.frameDuration = CMTime(value: 1, timescale: Int32(AvatarShared.frameRate)) }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { owner?.startSource() }
    func stopStream() throws { owner?.stopSource() }
}

final class CameraStreamSink: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private weak var owner: CameraDeviceSource?
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, owner: CameraDeviceSource) {
        self.format = format
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }
    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
         .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { props.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { props.frameDuration = CMTime(value: 1, timescale: Int32(AvatarShared.frameRate)) }
        if properties.contains(.streamSinkBufferQueueSize) { props.sinkBufferQueueSize = 1 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { props.sinkBuffersRequiredForStartup = 1 }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else { throw NSError(domain: "DanielAvatarCamera", code: 1) }
        owner?.startSink(client: client)
    }

    func stopStream() throws { owner?.stopSink() }
}

final class CameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: CameraDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = CameraDeviceSource(localizedName: AvatarShared.cameraName)
        do { try provider.addDevice(deviceSource.device) } catch {
            log.error("Could not add device: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let props = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { props.manufacturer = "DanielAvatar" }
        return props
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}
