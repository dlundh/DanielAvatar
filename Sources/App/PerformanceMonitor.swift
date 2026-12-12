import AppKit
import Darwin
import Foundation

/// Watches how hard the Mac is working while the avatar runs, explains it, and steps in automatically to keep
/// the avatar smooth: pausing learning and background indexing first, then asking the face model to render
/// fewer (evenly spaced) frames, and undoing each step once there's room again.
@MainActor
final class PerformanceMonitor: ObservableObject {

    struct Snapshot: Equatable {
        var displayFPS = 0.0          // frames the app shows per second (target 30)
        var modelFPS = 0.0            // new face frames from the model per second
        var stallsPerSec = 0.0        // moments the face had to wait for the model
        var smoothFPS = 0.0           // what you perceive: shown frames that weren't stalls
        var engineMsPerFrame = 0.0
        var appCPU = 0.0              // % of one core
        var engineCPU = 0.0
        var learningCPU = 0.0
        var totalCPU = 0.0            // whole Mac, % of all cores
        var memoryUsedGB = 0.0
        var memoryTotalGB = 0.0
        var swapUsedGB = 0.0
        var pressure = 1              // 1 normal, 2 warning, 4 critical
        var thermal = ProcessInfo.ThermalState.nominal
        var live = false
    }

    enum Health: Int, Comparable {
        case good, strained, overloaded
        static func < (a: Health, b: Health) -> Bool { a.rawValue < b.rawValue }
        var title: String { ["Smooth", "Strained", "Overloaded"][rawValue] }
    }

    /// Automatic steps, in the order they're taken.
    enum Step: Int, CaseIterable, Comparable {
        case pauseLearning = 1, pauseIndexing, economy1, economy2
        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
        var text: String {
            switch self {
            case .pauseLearning: return "Paused learning from recordings (resumes automatically)"
            case .pauseIndexing: return "Paused knowledge indexing (resumes automatically)"
            case .economy1: return "Face renders fewer frames, evenly spaced (blended smoothly)"
            case .economy2: return "Face renders the minimum frames needed"
            }
        }
    }

    @Published private(set) var snap = Snapshot()
    @Published private(set) var health = Health.good
    @Published private(set) var reasons: [String] = []
    @Published private(set) var level = 0                 // how many steps are active
    @Published var automatic = true { didSet { if !automatic { apply(0) } } }

    /// The steps actually doing something right now (pauses only count if there was work to pause).
    var activeSteps: [Step] {
        Step.allCases.filter { step in
            guard step.rawValue <= level else { return false }
            switch step {
            case .pauseLearning: return app?.training.heldForPerformance ?? false
            case .pauseIndexing: return app?.knowledge.busy ?? false
            default: return true
            }
        }
    }
    /// Background work (learning, indexing) should wait while this is true.
    var holdBackground: Bool { level >= Step.pauseIndexing.rawValue }
    var holdLearning: Bool { level >= Step.pauseLearning.rawValue }

    weak var app: AppModel?
    private var timer: Timer?
    private var badSince: Date?
    private var goodSince: Date?
    private var lastCPU: [Int32: (Double, Date)] = [:]
    private var tick = 0
    private var procPids: (app: Int32, engine: [Int32], learning: [Int32]) = (getpid(), [], [])
    private var hostPrevTicks: (used: UInt64, total: UInt64)?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.sample() }
        }
    }

    // MARK: sampling

    private func sample() async {
        guard let app else { return }
        tick += 1
        var s = snap
        let d = app.avatar.takeStats()
        let dt = max(0.2, CACurrentMediaTime() - d.since)
        s.displayFPS = Double(d.frames) / dt
        if let live = app.avatar.liveStream {
            s.live = true
            let st = live.takeStats()
            s.modelFPS = Double(st.received) / dt
            s.stallsPerSec = Double(st.stalls) / dt
            s.smoothFPS = max(0, Double(st.shown - st.stalls) / dt)
        } else {
            s.live = false
            s.modelFPS = 0
            s.stallsPerSec = 0
            s.smoothFPS = s.displayFPS
        }
        if tick % 2 == 0 {
            if s.live, let ms = (await app.engine.liveStatus())["ms_per_frame"] as? Double { s.engineMsPerFrame = ms }
            await sampleProcesses(&s)
        }
        sampleMemory(&s)
        s.thermal = ProcessInfo.processInfo.thermalState
        snap = s
        govern(s)
    }

    private func sampleProcesses(_ s: inout Snapshot) async {
        // One cheap `ps` call finds the engine and learning processes and their CPU use.
        let r = await Shell.run("/bin/ps", ["-Ao", "pid=,pcpu=,command="])
        var engine = 0.0, learning = 0.0, appCPU = 0.0
        let me = getpid()
        for line in r.output.split(separator: "\n") {
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), let cpu = Double(parts[1]) else { continue }
            let cmd = parts[2]
            if pid == me { appCPU = cpu }
            else if cmd.contains("training.py") { learning += cpu }
            else if cmd.contains("engine_server.py") { engine += cpu }
        }
        s.appCPU = appCPU
        s.engineCPU = engine
        s.learningCPU = learning
        s.totalCPU = hostCPU() ?? s.totalCPU
    }

    private func hostCPU() -> Double? {
        var info = processor_info_array_t(bitPattern: 0)
        var count: mach_msg_type_number_t = 0
        var ncpu: natural_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &count) == KERN_SUCCESS, let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(count) * MemoryLayout<integer_t>.stride)) }
        var used: UInt64 = 0, total: UInt64 = 0
        for i in 0..<Int(ncpu) {
            let base = Int(CPU_STATE_MAX) * i
            func t(_ k: Int32) -> UInt64 { UInt64(UInt32(bitPattern: info[base + Int(k)])) }
            let u = t(CPU_STATE_USER) + t(CPU_STATE_SYSTEM) + t(CPU_STATE_NICE)
            used += u
            total += u + t(CPU_STATE_IDLE)
        }
        defer { hostPrevTicks = (used, total) }
        guard let prev = hostPrevTicks, total > prev.total else { return nil }
        return Double(used - prev.used) / Double(total - prev.total) * 100
    }

    private func sampleMemory(_ s: inout Snapshot) {
        s.memoryTotalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        if kr == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            let used = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * page
            s.memoryUsedGB = used / 1_073_741_824
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { s.swapUsedGB = Double(swap.xsu_used) / 1_073_741_824 }
        var level: Int32 = 1
        var lsize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &lsize, nil, 0) == 0 { s.pressure = Int(level) }
    }

    // MARK: deciding

    private func govern(_ s: Snapshot) {
        var why: [String] = []
        var h = Health.good
        var fluency = false    // the face itself is stuttering (rendering fewer frames helps)
        if s.live {
            if s.stallsPerSec > 1.5 { why.append(String(format: "The face waited for the model %.0f× a second (it renders %.0f new frames/s)", s.stallsPerSec, s.modelFPS)); h = max(h, .strained); fluency = true }
            if s.smoothFPS < 25 && s.displayFPS > 0 { why.append(String(format: "Smooth frames: %.0f/s — below 25", s.smoothFPS)); h = max(h, .strained); fluency = true }
            if s.stallsPerSec > 6 || s.smoothFPS < 18 { h = .overloaded }
        }
        if s.displayFPS > 0 && s.displayFPS < 25 { why.append(String(format: "The app itself drew only %.0f frames/s", s.displayFPS)); h = max(h, .strained); fluency = true }
        if s.pressure >= 2 { why.append(s.pressure >= 4 ? "Memory is critically full — macOS is compressing and swapping heavily" : "Memory is under pressure (\(String(format: "%.1f", s.swapUsedGB)) GB swapped to disk)"); h = max(h, s.pressure >= 4 ? .overloaded : .strained) }
        if s.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { why.append("The Mac is hot and slowing itself down"); h = max(h, .strained) }
        if s.learningCPU > 50 { why.append(String(format: "Learning from recordings is using %.0f%% CPU", s.learningCPU)) }
        if s.totalCPU > 85 { why.append(String(format: "The CPU is %.0f%% busy overall", s.totalCPU)) }
        reasons = why
        health = h
        // Learning that starts while we're already holding back waits too.
        if level >= Step.pauseLearning.rawValue, h > .good, let t = app?.training, t.isLearning { t.holdForPerformance(true) }

        guard automatic else { return }
        let now = Date()
        if h > .good, !fluency, level > Step.pauseIndexing.rawValue {
            // The face is fine again; only memory/heat is the issue: give the face its frames back gradually.
            if goodSince == nil { goodSince = now }
            if let g = goodSince, now.timeIntervalSince(g) >= 20 { apply(level - 1); goodSince = now }
            return
        }
        if h > .good {
            goodSince = nil
            if badSince == nil { badSince = now }
            // Step up quickly when overloaded, a little more patiently when only strained.
            let wait: TimeInterval = h == .overloaded ? 2 : 5
            // Memory or heat alone: pausing background work helps; rendering fewer face frames doesn't.
            let ceiling = fluency ? Step.allCases.count : Step.pauseIndexing.rawValue
            if let b = badSince, now.timeIntervalSince(b) >= wait, level < ceiling {
                // Learning and indexing go first only if they're actually running; otherwise go straight to the face.
                var next = level + 1
                if next == Step.pauseLearning.rawValue, !(app?.training.isLearning ?? false), s.learningCPU < 5 { next += 1 }
                if next == Step.pauseIndexing.rawValue, !(app?.knowledge.busy ?? false) { next += 1 }
                if next <= ceiling { apply(next) }
                badSince = now
            }
        } else {
            badSince = nil
            if goodSince == nil { goodSince = now }
            // Undo one step after 30 s of smooth running.
            if let g = goodSince, now.timeIntervalSince(g) >= 30, level > 0 {
                apply(level - 1)
                goodSince = now
            }
        }
    }

    private func apply(_ newLevel: Int) {
        guard newLevel != level, let app else { return }
        let old = level
        level = newLevel
        let economy = max(0, newLevel - Step.pauseIndexing.rawValue)
        let oldEconomy = max(0, old - Step.pauseIndexing.rawValue)
        if economy != oldEconomy { app.engine.liveQuality(economy: economy, jpeg: economy > 0 ? 82 : 88) }
        if newLevel >= Step.pauseLearning.rawValue, old < Step.pauseLearning.rawValue { app.training.holdForPerformance(true) }
        if newLevel < Step.pauseLearning.rawValue, old >= Step.pauseLearning.rawValue { app.training.holdForPerformance(false) }
        Diagnostics.log("Performance: level \(old) → \(newLevel) (\(health.title); \(reasons.joined(separator: "; ")))")
    }
}
