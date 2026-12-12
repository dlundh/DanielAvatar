import Foundation

enum Paths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ensure(base.appendingPathComponent("DanielAvatar", isDirectory: true))
    }()

    static var workspace: URL { ensure(support.appendingPathComponent("workspace", isDirectory: true)) }
    static var engineVenv: URL { support.appendingPathComponent("engine-venv", isDirectory: true) }
    static var voiceLab: URL { ensure(support.appendingPathComponent("voice", isDirectory: true)) }
    static var avatar: URL { ensure(support.appendingPathComponent("avatar", isDirectory: true)) }
    static var renders: URL { ensure(support.appendingPathComponent("renders", isDirectory: true)) }
    static var repos: URL { ensure(support.appendingPathComponent("repos", isDirectory: true)) }
    /// Recordings the owner provides to teach the avatar how they move and sound (one folder per session).
    static var training: URL { ensure(support.appendingPathComponent("training", isDirectory: true)) }
    /// The motion library built from all training sessions.
    static var motionLibrary: URL { support.appendingPathComponent("motion-library.npz") }
    static var meetings: URL { ensure(support.appendingPathComponent("meetings", isDirectory: true)) }
    static var knowledgeDB: URL { support.appendingPathComponent("knowledge.sqlite") }
    static var settingsFile: URL { support.appendingPathComponent("settings.json") }

    static var home: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// PATH for child processes: GUI apps start with a minimal PATH, so include the usual tool locations.
    static var toolPATH: String {
        ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .joined(separator: ":")
    }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func temporaryFile(_ ext: String, in dir: URL = renders) -> URL {
        dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }
}

/// Runs a command and collects its output. Used for git, `claude mcp`, the engine installer and similar.
enum Shell {
    struct Result { let status: Int32; let output: String }

    static func run(_ executable: String, _ args: [String], cwd: URL? = nil, env extra: [String: String] = [:]) async -> Result {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let cwd { p.currentDirectoryURL = cwd }
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = Paths.toolPATH
            env.removeValue(forKey: "ANTHROPIC_API_KEY")
            for (k, v) in extra { env[k] = v }
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            let collector = OutputCollector()
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil } else { collector.append(d) }
            }
            p.terminationHandler = { proc in
                pipe.fileHandleForReading.readabilityHandler = nil
                collector.append(pipe.fileHandleForReading.readDataToEndOfFile())
                cont.resume(returning: Result(status: proc.terminationStatus, output: collector.string))
            }
            do { try p.run() } catch {
                cont.resume(returning: Result(status: -1, output: error.localizedDescription))
            }
        }
    }

    /// Locates a tool the way a login shell would.
    static func which(_ name: String) -> String? {
        for dir in Paths.toolPATH.split(separator: ":") {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}

final class OutputCollector: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var string: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
