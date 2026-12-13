import Foundation

/// Starts and talks to the optional local Python engine (voice cloning + neural talking head).
@MainActor
final class LocalEngine: ObservableObject {
    enum State: Equatable { case notInstalled, stopped, starting, running, failed(String) }

    @Published private(set) var state: State = .stopped
    @Published private(set) var voiceAvailable = false
    @Published private(set) var avatarAvailable = false
    @Published var installLog = ""
    @Published private(set) var installing = false
    @Published private(set) var lastInstallResult: String?
    /// True once a face has been loaded into the neural model in this engine run.
    @Published private(set) var avatarLoaded = false

    private var process: Process?
    /// The voice model runs in its own process so it never competes with the live face for Python's GIL.
    private var voiceProcess: Process?
    let voicePort = 47812
    let port = 47811
    let token = UUID().uuidString
    private var serverScript: URL? { Bundle.main.url(forResource: "engine_server", withExtension: "py", subdirectory: "Engine") }
    private var setupScript: URL? { Bundle.main.url(forResource: "engine_setup", withExtension: "sh", subdirectory: "Engine") }
    private var python: URL { Paths.engineVenv.appendingPathComponent("bin/python") }
    private var pidFile: URL { Paths.support.appendingPathComponent("engine.pid") }

    var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: python.path) }

    init() { state = isInstalled ? .stopped : .notInstalled }

    func install(components: [String] = ["voice", "avatar"]) async {
        guard let setupScript else { installLog = "Setup script missing from the app bundle."; return }
        installing = true
        lastInstallResult = nil
        stop()                                  // don't update packages under a running engine
        installLog = "Installing \(components.joined(separator: " and ")) into \(Paths.engineVenv.path)…\nThis downloads Python packages once; model weights download the first time each model is used.\n"
        let result = await Shell.run("/bin/bash", [setupScript.path, Paths.engineVenv.path] + components)
        installLog += result.output
        installing = false
        if result.status == 0 {
            state = .stopped
            await start()
            if case .running = state {
                lastInstallResult = "Installed and running."
            } else {
                lastInstallResult = "Installed, but the engine didn't start. Open Details for the log."
            }
        } else {
            state = .failed("Install failed (exit \(result.status)). Open Details for the log.")
            lastInstallResult = nil
        }
    }

    func start() async {
        if case .running = state { return }
        guard isInstalled, let serverScript else { state = .notInstalled; return }
        state = .starting
        killStaleEngine()
        let p = Process()
        p.executableURL = python
        p.arguments = [serverScript.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.toolPATH
        env["DA_ENGINE_TOKEN"] = token
        env["DA_ENGINE_PORT"] = String(port)
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        p.currentDirectoryURL = Paths.support
        let log = Paths.support.appendingPathComponent("engine.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { p.standardOutput = h; p.standardError = h }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self, self.process === proc else { return }   // ignore engines we already replaced
                self.process = nil
                if case .running = self.state { self.state = .failed("Engine stopped (exit \(proc.terminationStatus)). See engine.log") }
                else if case .starting = self.state { self.state = .failed("Engine failed to start. See engine.log") }
            }
        }
        do { try p.run() } catch { state = .failed(error.localizedDescription); return }
        process = p
        startVoiceProcess(script: serverScript)
        try? String([p.processIdentifier, voiceProcess?.processIdentifier ?? 0].map(String.init).joined(separator: "\n"))
            .write(to: pidFile, atomically: true, encoding: .utf8)
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(500))
            if let h = try? await get("/health") {
                voiceAvailable = h["voice_available"] as? Bool ?? false
                avatarAvailable = h["avatar_available"] as? Bool ?? false
                // Wait for the separate voice process too (it loads its own Python runtime).
                for _ in 0..<40 {
                    if (try? await get("/health", port: voicePort)) != nil { break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                state = .running
                return
            }
        }
        state = .failed("Engine didn't answer. See engine.log")
    }

    private func startVoiceProcess(script: URL) {
        let v = Process()
        v.executableURL = python
        v.arguments = [script.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Paths.toolPATH
        env["DA_ENGINE_TOKEN"] = token
        env["DA_ENGINE_PORT"] = String(voicePort)
        env["PYTHONUNBUFFERED"] = "1"
        v.environment = env
        v.currentDirectoryURL = Paths.support
        let log = Paths.support.appendingPathComponent("voice-engine.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) { v.standardOutput = h; v.standardError = h }
        try? v.run()
        voiceProcess = v
    }

    func stop() {
        avatarLoaded = false
        let p = process
        process = nil
        p?.terminate()
        voiceProcess?.terminate()
        voiceProcess = nil
        try? FileManager.default.removeItem(at: pidFile)
        if isInstalled { state = .stopped }
    }

    /// An engine left over from an earlier run of the app would hold the port; end it first.
    private func killStaleEngine() {
        guard process == nil, let text = try? String(contentsOf: pidFile, encoding: .utf8) else { return }
        for line in text.split(whereSeparator: \.isNewline) { if let pid = Int32(line), pid > 0 { kill(pid, SIGTERM) } }
        try? FileManager.default.removeItem(at: pidFile)
        Thread.sleep(forTimeInterval: 0.4)
    }

    func ensureRunning() async -> Bool {
        if case .running = state { return true }
        await start()
        if case .running = state { return true }
        return false
    }

    // MARK: API

    /// Speaks `text` in the cloned voice; returns the path of the rendered WAV.
    func say(_ text: String, model: String, reference: String, referenceText: String, speed: Double) async throws -> URL {
        let out = Paths.temporaryFile("wav")
        let body: [String: Any] = ["text": text, "model": model, "ref_audio": reference, "ref_text": referenceText,
                                   "speed": speed, "out": out.path]
        let r = try await post("/voice/say", body, timeout: 120)
        guard let path = r["out"] as? String else { throw EngineError.message(r["error"] as? String ?? "no audio") }
        return URL(fileURLWithPath: path)
    }

    /// Loads the cloned-voice model ahead of time (the first load takes several seconds).
    func warmVoice(model: String, reference: String, referenceText: String) async {
        _ = try? await post("/voice/warm", ["model": model, "ref_audio": reference, "ref_text": referenceText], timeout: 180)
        Diagnostics.log("Voice model warmed")
    }

    struct VoiceChunk {
        let wav: URL
        let seconds: Double
        let startTime: Double?   // on the live avatar's clock (wall time), when live
        let contiguous: Bool     // continues the previous chunk with no gap
    }

    /// Generates speech in the cloned voice and yields it in small pieces as soon as each is ready.
    /// With `live`, each piece is also spliced into the live avatar's timeline.
    func streamVoice(_ text: String, model: String, reference: String, referenceText: String, speed: Double, live: Bool) -> AsyncThrowingStream<VoiceChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    guard await self.ensureRunning() else { throw EngineError.message("The local engine isn't running") }
                    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(self.voicePort)/voice/stream")!)
                    req.httpMethod = "POST"
                    req.setValue(self.token, forHTTPHeaderField: "X-DA-Token")
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.timeoutInterval = 120
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "text": text, "model": model, "ref_audio": reference, "ref_text": referenceText,
                        "live": live, "out_dir": Paths.renders.path, "chunk_size": 25, "speed": speed,
                        // Streamed: the first audio arrives in ~0.5 s however long the sentence is (whole-sentence
                        // generation took 0.8–2.4 s before anything could play).
                        "stream": true,
                    ])
                    let (bytes, _) = try await URLSession.shared.bytes(for: req)
                    for try await line in bytes.lines {
                        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                        if let err = obj["error"] as? String { throw EngineError.message(err) }
                        if obj["done"] != nil { break }
                        guard let path = obj["wav"] as? String else { continue }
                        continuation.yield(VoiceChunk(wav: URL(fileURLWithPath: path), seconds: obj["seconds"] as? Double ?? 0,
                                                      startTime: obj["start_time"] as? Double, contiguous: obj["contiguous"] as? Bool ?? false))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func loadAvatar(photo: String) async throws {
        avatarLoaded = false
        _ = try await post("/avatar/load", ["photo": photo], timeout: 180)
        avatarLoaded = true
    }

    /// Renders a lip-synced clip of the portrait speaking `wav`.
    func render(wav: URL, headMotion: Double = 1.0, emotion: String? = nil) async throws -> URL {
        let out = Paths.temporaryFile("mp4")
        var body: [String: Any] = ["wav": wav.path, "out": out.path, "head_motion": headMotion]
        if let emotion { body["emotion"] = emotion }
        let r = try await post("/avatar/render", body, timeout: 300)
        guard let path = r["out"] as? String else { throw EngineError.message(r["error"] as? String ?? "no video") }
        return URL(fileURLWithPath: path)
    }

    // MARK: live talking head

    func liveStart(photo: String, restart: Bool) async throws -> LiveStream.Info {
        let sock = Paths.support.appendingPathComponent("live.sock").path
        var body: [String: Any] = ["photo": photo, "socket": sock, "head_motion": 1.0, "restart": restart]
        if let pose = FaceLab.PoseRange.load() {
            body["pose_range"] = ["yaw": pose.yaw, "yaw_left": pose.yawLeft ?? pose.yaw, "yaw_right": pose.yawRight ?? pose.yaw,
                                  "pitch_up": pose.pitchUp, "pitch_down": pose.pitchDown, "roll": pose.roll]
        }
        if FileManager.default.fileExists(atPath: Paths.motionLibrary.path) { body["library"] = Paths.motionLibrary.path }
        let r = try await post("/live/start", body, timeout: 120)
        guard let t0 = r["t0"] as? Double, let base = r["base"] as? String, let m = r["M"] as? [[Double]] else {
            throw EngineError.message(r["error"] as? String ?? "live avatar didn't start")
        }
        avatarLoaded = true
        return LiveStream.Info(t0: t0, fps: r["fps"] as? Double ?? 25, socketPath: sock, basePath: base, M: m)
    }

    /// Splices speech into the live stream; returns the wall-clock time its first sample is due.
    func liveSpeak(wav: URL) async throws -> Double {
        try await liveSplice(wav: wav).start
    }

    /// Splices audio into the live face; returns when it's due and whether it directly follows the previous piece.
    func liveSplice(wav: URL, notBefore: Double? = nil) async throws -> (start: Double, contiguous: Bool) {
        var body: [String: Any] = ["wav": wav.path]
        if let notBefore { body["not_before"] = notBefore }
        let r = try await post("/live/speak", body, timeout: 10)
        guard let t = r["start_time"] as? Double else { throw EngineError.message(r["error"] as? String ?? "no start time") }
        return (t, r["contiguous"] as? Bool ?? false)
    }

    /// Embeds texts on the GPU in one batch (384-dim, normalized). nil if the engine isn't available.
    nonisolated func embed(_ texts: [String]) async -> [[Float]]? {
        guard !texts.isEmpty else { return [] }
        let (port, token) = await MainActor.run { (self.port, self.token) }
        guard await MainActor.run(body: { if case .running = self.state { return true }; return false }) else { return nil }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/embed")!)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-DA-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        guard let bodyData = try? JSONSerialization.data(withJSONObject: ["texts": texts]) else { return nil }
        req.httpBody = bodyData
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dim = obj["dim"] as? Int, let b64 = obj["vectors"] as? String, let raw = Data(base64Encoded: b64) else { return nil }
        let floats = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard dim > 0, floats.count == dim * texts.count else { return nil }
        return stride(from: 0, to: floats.count, by: dim).map { Array(floats[$0..<($0 + dim)]) }
    }

    func measurePose(video: URL) async throws -> [String: Double] {
        let r = try await post("/pose/measure", ["video": video.path], timeout: 180)
        var out: [String: Double] = [:]
        for (k, v) in r { if let d = v as? Double { out[k] = d } else if let i = v as? Int { out[k] = Double(i) } }
        return out
    }

    /// Head poses, nods and expressions on the live avatar, at a wall-clock time (nil = right away).
    func liveGesture(_ actions: [String], at: Double? = nil, hold: Bool = false) {
        guard !actions.isEmpty else { return }
        var body: [String: Any] = ["actions": actions, "hold": hold]
        if let at { body["at"] = at }
        Task { _ = try? await post("/live/gesture", body, timeout: 3) }
    }

    /// A small listening reaction (the owner's own nod once they've recorded some listening material).
    func liveReact(_ kind: String = "ack") { Task { _ = try? await post("/live/react", ["kind": kind], timeout: 3) } }

    /// While an answer is being worked out: the face looks slightly up and away (until the first word).
    func liveThink(_ on: Bool) { Task { _ = try? await post("/live/think", ["on": on], timeout: 3) } }

    /// Asks the live face to render fewer frames (economy 0-2) when the Mac is overloaded.
    func liveQuality(economy: Int, jpeg: Int) { Task { _ = try? await post("/live/quality", ["economy": economy, "jpeg": jpeg], timeout: 3) } }

    /// Loads a freshly built motion library into the running live avatar.
    func liveLibrary(_ path: String) async -> [String: Any] { (try? await post("/live/library", ["path": path], timeout: 30)) ?? [:] }

    // MARK: training

    /// Queues a recording for processing into motion data; returns the job id.
    func trainProcess(id: String, video: URL, out: URL, kind: String, segments: [[String: Any]]) async throws -> String {
        let r = try await post("/train/process", ["id": id, "video": video.path, "out": out.path, "kind": kind, "segments": segments], timeout: 10)
        return r["id"] as? String ?? id
    }

    func trainCancel(id: String?) async { _ = try? await post("/train/cancel", id.map { ["id": $0] } ?? [:], timeout: 5) }

    func trainStatus(id: String) async throws -> [String: Any] { try await post("/train/status", ["id": id], timeout: 5) }

    /// Combines all processed sessions into the motion library (and reloads it into the live avatar).
    func trainBuild() async throws -> [String: Any] {
        try await post("/train/build", ["dir": Paths.training.path, "out": Paths.motionLibrary.path], timeout: 180)
    }

    func livePause(_ paused: Bool) { Task { _ = try? await post("/live/pause", ["paused": paused], timeout: 3) } }

    func liveCancel() { Task { _ = try? await post("/live/cancel", [:], timeout: 3) } }

    func liveStop() async {
        avatarLoaded = false
        _ = try? await post("/live/stop", [:], timeout: 5)
    }

    func liveStatus() async -> [String: Any] { (try? await post("/live/status", [:], timeout: 2)) ?? [:] }

    enum EngineError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    private func get(_ path: String, port p: Int? = nil) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(p ?? port)\(path)")!)
        req.setValue(token, forHTTPHeaderField: "X-DA-Token")
        req.timeoutInterval = 2
        let (data, _) = try await URLSession.shared.data(for: req)
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private func post(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        guard await ensureRunning() else { throw EngineError.message("The local engine isn't running") }
        let target = path.hasPrefix("/voice/") ? voicePort : port
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(target)\(path)")!)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-DA-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw EngineError.message(obj["error"] as? String ?? "HTTP \(http.statusCode)")
        }
        return obj
    }
}
