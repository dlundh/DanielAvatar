import SwiftUI

/// Toggle for the resources overlay; its colour shows the avatar's health at a glance.
struct PerformanceButton: View {
    @EnvironmentObject var perf: PerformanceMonitor
    @Binding var show: Bool

    var body: some View {
        Button { show.toggle() } label: {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 8, height: 8)
                Image(systemName: "gauge.with.dots.needle.67percent")
                if perf.snap.live { Text("\(Int(perf.snap.smoothFPS.rounded())) fps").monospacedDigit() }
            }
        }
        .help(show ? "Hide the resources overlay" : "Show how hard your Mac is working and why")
    }

    private var color: Color {
        switch perf.health {
        case .good: return .green
        case .strained: return .yellow
        case .overloaded: return .red
        }
    }
}

/// What the Mac is doing for the avatar, why it might stutter, and what DanielAvatar is doing about it.
struct ResourcesOverlay: View {
    @EnvironmentObject var perf: PerformanceMonitor
    @EnvironmentObject var training: TrainingStudio

    var body: some View {
        let s = perf.snap
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Circle().fill(healthColor).frame(width: 9, height: 9)
                Text(perf.health.title).font(.headline)
                Spacer()
                Text(s.live ? "\(Int(s.smoothFPS.rounded())) smooth fps" : "\(Int(s.displayFPS.rounded())) fps").font(.headline.monospacedDigit())
            }
            if s.live {
                Meter(label: "Smoothness", value: s.smoothFPS / 30, text: String(format: "%.0f / 30 fps", s.smoothFPS), good: s.smoothFPS >= 25)
                Meter(label: "Face model", value: min(1, s.modelFPS / 25),
                      text: String(format: "%.0f new frames/s · %.0f ms each", s.modelFPS, s.engineMsPerFrame), good: s.stallsPerSec < 1.5)
            }
            Meter(label: "CPU (whole Mac)", value: s.totalCPU / 100, text: String(format: "%.0f%%", s.totalCPU), good: s.totalCPU < 85)
            Meter(label: "Memory", value: s.memoryTotalGB > 0 ? s.memoryUsedGB / s.memoryTotalGB : 0,
                  text: String(format: "%.1f of %.0f GB", s.memoryUsedGB, s.memoryTotalGB) + (s.swapUsedGB > 0.5 ? String(format: " · %.1f GB swap", s.swapUsedGB) : ""),
                  good: s.pressure < 2)
            HStack(spacing: 10) {
                proc("App", s.appCPU)
                proc("Face & voice", s.engineCPU)
                if s.learningCPU > 1 || training.isLearning { proc("Learning", s.learningCPU) }
                Spacer()
                Label(thermalText, systemImage: "thermometer.medium").foregroundStyle(s.thermal.rawValue >= 2 ? .orange : .secondary)
            }
            .font(.caption)
            if !perf.reasons.isEmpty {
                Divider().overlay(.white.opacity(0.3))
                Text("Why it may stutter").font(.caption.weight(.semibold))
                ForEach(perf.reasons, id: \.self) { Text("• \($0)").font(.caption) }
            }
            if !perf.activeSteps.isEmpty {
                Divider().overlay(.white.opacity(0.3))
                Text("Keeping it smooth").font(.caption.weight(.semibold))
                ForEach(perf.activeSteps, id: \.self) { Label($0.text, systemImage: "wand.and.stars").font(.caption) }
            }
            Toggle("Adjust automatically", isOn: $perf.automatic).toggleStyle(.switch).controlSize(.mini).font(.caption)
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: 320)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 12))
    }

    private func proc(_ name: String, _ cpu: Double) -> some View {
        Text("\(name) \(Int(cpu.rounded()))%").monospacedDigit()
    }

    private var healthColor: Color {
        switch perf.health {
        case .good: return .green
        case .strained: return .yellow
        case .overloaded: return .red
        }
    }

    private var thermalText: String {
        switch perf.snap.thermal {
        case .nominal: return "Cool"
        case .fair: return "Warm"
        case .serious: return "Hot"
        case .critical: return "Too hot"
        @unknown default: return "—"
        }
    }
}

private struct Meter: View {
    let label: String
    let value: Double
    let text: String
    let good: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.caption)
                Spacer()
                Text(text).font(.caption.monospacedDigit()).opacity(0.9)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(good ? Color.green : (value > 0.95 || !good ? Color.orange : Color.yellow))
                        .frame(width: max(3, g.size.width * min(1, max(0, value))))
                }
            }
            .frame(height: 5)
        }
    }
}
