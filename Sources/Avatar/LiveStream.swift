import CoreImage
import Foundation

/// Receives the live talking-head stream from the local engine and turns it into smooth 25 fps video.
///
/// The engine renders the face crop just ahead of real time and sends each frame with the wall-clock time
/// it's due. If the Mac couldn't render every frame, this blends between the nearest frames it did get,
/// then pastes the face back onto your photo on the GPU.
final class LiveStream: @unchecked Sendable {
    struct Info {
        let t0: Double
        let fps: Double
        let socketPath: String
        let basePath: String
        let M: [[Double]]      // 2x3 affine: 512 crop pixels -> photo pixels (y down)
    }

    let info: Info
    private let base: CIImage
    private let transform: CGAffineTransform
    private let mask: CIImage
    private var frames: [Int: CIImage] = [:]
    private let lock = NSLock()
    private var running = true
    private var fd: Int32 = -1
    private(set) var received = 0
    private var lastShown: CIImage?
    /// Display frames that had to hold a stale face because the next rendered frame hadn't arrived (a visible stall).
    private(set) var stalls = 0
    private(set) var shown = 0
    private(set) var gapSum = 0
    func takeStats() -> (received: Int, stalls: Int, shown: Int, avgGap: Double) {
        lock.lock(); defer { lock.unlock() }
        let r = (received, stalls, shown, shown > 0 ? Double(gapSum) / Double(shown) : 0)
        received = 0; stalls = 0; shown = 0; gapSum = 0
        return r
    }

    init?(info: Info) {
        guard let base = CIImage(contentsOf: URL(fileURLWithPath: info.basePath)), info.M.count == 2, info.M[0].count == 3 else { return nil }
        self.info = info
        self.base = base
        let H = base.extent.height
        let m = info.M
        let affine = CGAffineTransform(a: m[0][0], b: m[1][0], c: m[0][1], d: m[1][1], tx: m[0][2], ty: m[1][2])
        let flipCrop = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 512)
        let flipBase = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: H)
        transform = flipCrop.concatenating(affine).concatenating(flipBase)
        // Feathered paste-back mask in crop space (same idea as the model's own 90% mask).
        let square = CGRect(x: 0, y: 0, width: 512, height: 512)
        let inner = square.insetBy(dx: 30, dy: 30)
        mask = CIImage(color: .white).cropped(to: inner)
            .composited(over: CIImage(color: .black).cropped(to: square))
            .clampedToExtent().applyingGaussianBlur(sigma: 11).cropped(to: square)
        Thread.detachNewThread { [weak self] in self?.readLoop() }
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
        if fd >= 0 { close(fd) }
    }

    /// The composited photo for wall-clock time `t`, blending between rendered frames.
    func image(at t: Double) -> CIImage? {
        let f = (t - info.t0) * info.fps
        lock.lock()
        let keys = frames.keys
        let a = keys.filter { Double($0) <= f && Double($0) > f - 6 }.max()
        let b = keys.filter { Double($0) >= f && Double($0) < f + 6 }.min()
        let fa = a.flatMap { frames[$0] }, fb = b.flatMap { frames[$0] }
        shown += 1
        if let a, let b { gapSum += b - a } else if !frames.isEmpty { stalls += 1 }
        lock.unlock()

        var crop: CIImage?
        if let a, let b, let fa, let fb, a != b {
            let w = (f - Double(a)) / Double(b - a)
            crop = fa.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: fb, kCIInputTimeKey: w])
        } else {
            crop = fa ?? fb
        }
        guard let crop else { return lastShown ?? base }
        let warped = crop.transformed(by: transform)
        let m = mask.transformed(by: transform)
        let out = warped.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: m])
            .cropped(to: base.extent)
        lastShown = out
        return out
    }

    var hasFrames: Bool { lock.lock(); defer { lock.unlock() }; return !frames.isEmpty }

    // MARK: socket

    private func readLoop() {
        while isRunning {
            if fd < 0, !connect() { Thread.sleep(forTimeInterval: 0.5); continue }
            guard let hl = readUInt32(), let header = readBytes(Int(hl)),
                  let obj = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
                  let index = obj["i"] as? Int,
                  let jl = readUInt32(), let jpeg = readBytes(Int(jl)) else {
                if fd >= 0 { close(fd); fd = -1 }
                continue
            }
            guard let img = CIImage(data: jpeg) else { continue }
            lock.lock()
            frames[index] = img
            received += 1
            if frames.count > 90, let cutoff = frames.keys.max().map({ $0 - 75 }) {
                frames = frames.filter { $0.key >= cutoff }
            }
            lock.unlock()
        }
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func connect() -> Bool {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = info.socketPath.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if ok != 0 { close(s); return false }
        var size: Int32 = 1024 * 1024
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        Diagnostics.log("Live stream connected")
        fd = s
        return true
    }

    private func readBytes(_ n: Int) -> Data? {
        guard n > 0, n < 20_000_000 else { return nil }
        var data = Data(count: n)
        var got = 0
        let ok = data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) -> Bool in
            while got < n {
                let r = recv(fd, p.baseAddress! + got, n - got, 0)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? data : nil
    }

    private func readUInt32() -> UInt32? {
        guard let d = readBytes(4) else { return nil }
        return d.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
    }
}
