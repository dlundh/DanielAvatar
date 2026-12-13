import CoreGraphics
import Foundation
import Vision

/// Reads the meeting window (shared screens, names, Jira boards) a couple of times a second, on-device,
/// and works out whose turn the screen suggests it is.
///
/// Stand-ups are run from a shared board: the scrum master clicks a person's avatar and the board filters to
/// their tickets. When most of the visible ticket keys are the owner's — or the owner's full name is on the
/// shared screen — it's very likely the owner's turn, even if only a first name is said aloud.
@MainActor
final class ScreenWatcher: ObservableObject {
    enum Focus: Equatable { case none, owner, someoneElse }

    struct Reading: Equatable {
        var time = Date.distantPast
        var focus = Focus.none
        var boardLike = false
        var keys: [String] = []           // ticket keys visible on screen
        var ownerKeys: [String] = []      // of those, the owner's
        var ownerNameVisible = false
        var colleagueNameVisible = false
        var summary = "Nothing read from the screen yet."
    }

    @Published private(set) var reading = Reading()
    @Published private(set) var lastOwnerFocus = Date.distantPast
    @Published private(set) var lastOtherFocus = Date.distantPast

    /// The owner's open ticket keys (fetched when the meeting starts).
    var ownerTickets: Set<String> = []
    var ownerNames: [String] = []         // full name and aliases ("Daniel Lundh", "Lundh", "DL")
    var colleagueNames: [String] = []     // people who share the owner's first name
    var onFocusChange: ((Focus, Reading) -> Void)?

    private var busy = false
    private var lastRun = Date.distantPast
    private let interval: TimeInterval = 2.0

    /// Feed every captured frame; text is recognized at most every 2 s, off the main thread.
    func consider(_ image: CGImage) {
        guard !busy, Date().timeIntervalSince(lastRun) >= interval else { return }
        busy = true
        lastRun = Date()
        Task.detached(priority: .utility) { [weak self] in
            let lines = Self.recognize(image)
            await MainActor.run { self?.analyze(lines); self?.busy = false }
        }
    }

    /// Whether the screen pointed at the owner (or at someone else) within the last `seconds`.
    func ownerFocused(within seconds: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastOwnerFocus) < seconds && lastOwnerFocus >= lastOtherFocus
    }
    func otherFocused(within seconds: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastOtherFocus) < seconds && lastOtherFocus > lastOwnerFocus
    }

    nonisolated private static func recognize(_ image: CGImage) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate   // small text on a shared screen needs it; runs on the Neural Engine
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        let handler = VNImageRequestHandler(cgImage: image)
        try? handler.perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    private func analyze(_ lines: [String]) {
        var r = Reading()
        r.time = Date()
        let text = lines.joined(separator: "\n")
        let lower = text.lowercased()
        // Ticket keys like KTLO-2122 (OCR sometimes drops the dash or adds spaces).
        let pattern = #"\b([A-Z][A-Z0-9]{1,9})\s?-\s?(\d{1,6})\b"#
        var keys: [String] = []
        if let re = try? NSRegularExpression(pattern: pattern) {
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                keys.append("\(ns.substring(with: m.range(at: 1)))-\(ns.substring(with: m.range(at: 2)))")
            }
        }
        r.keys = Array(Set(keys)).sorted()
        r.ownerKeys = r.keys.filter { ownerTickets.contains($0) }
        let boardWords = ["board", "sprint", "backlog", "to do", "in progress", "in review", "done", "quick filters", "epic", "story points", "ready for qa"]
        r.boardLike = r.keys.count >= 3 || boardWords.filter { lower.contains($0) }.count >= 2
        r.ownerNameVisible = ownerNames.contains { name in
            name.count <= 3 ? lines.contains { $0.trimmingCharacters(in: .whitespaces) == name } : lower.contains(name.lowercased())
        }
        r.colleagueNameVisible = colleagueNames.contains { !$0.isEmpty && lower.contains($0.lowercased()) }

        // Whose turn does the screen suggest?
        let share = r.keys.isEmpty ? 0 : Double(r.ownerKeys.count) / Double(r.keys.count)
        if r.keys.count >= 2, !ownerTickets.isEmpty, share >= 0.6 {
            r.focus = .owner
        } else if r.boardLike, r.ownerNameVisible, !r.colleagueNameVisible {
            r.focus = .owner
        } else if r.keys.count >= 3, !ownerTickets.isEmpty, share < 0.25 {
            r.focus = .someoneElse
        } else if r.colleagueNameVisible, !r.ownerNameVisible {
            r.focus = .someoneElse
        }
        switch r.focus {
        case .owner:
            r.summary = r.ownerKeys.isEmpty ? "The shared screen shows your name." :
                "The shared board shows your tickets (\(r.ownerKeys.prefix(4).joined(separator: ", "))\(r.ownerKeys.count > 4 ? "…" : ""))."
            lastOwnerFocus = r.time
        case .someoneElse:
            r.summary = r.colleagueNameVisible ? "The shared screen shows someone else with your first name." :
                "The shared board shows someone else's tickets."
            lastOtherFocus = r.time
        case .none:
            r.summary = r.boardLike ? "A board is shared, but it isn't clear whose tickets these are." :
                (r.keys.isEmpty ? "No board or tickets on screen." : "Some tickets are visible.")
        }
        let changed = r.focus != reading.focus
        reading = r
        if changed { onFocusChange?(r.focus, r) }
    }
}

/// How a remark refers to the owner.
enum Addressing: Equatable {
    case byFullName        // "Daniel Lundh", "Lundh", "DL" — unambiguous
    case byFirstName       // "Daniel" — could be someone else with the same name
    case notNamed

    static func analyze(_ text: String, firstName: String, fullNames: [String]) -> Addressing {
        let lower = " " + text.lowercased() + " "
        func said(_ name: String) -> Bool {
            let n = name.lowercased().trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return false }
            return lower.range(of: #"[^a-z]"# + NSRegularExpression.escapedPattern(for: n) + #"[^a-z]"#, options: .regularExpression) != nil
        }
        if fullNames.contains(where: said) { return .byFullName }
        if said(firstName) { return .byFirstName }
        return .notNamed
    }

    /// Speech recognition often drops the question mark: recognise a question by how it starts.
    static func isQuestion(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return t.range(of: #"^(so |and |but |okay |ok |um |uh )?(what|why|how|when|where|who|which|whose|can|could|would|should|do|does|did|is|are|was|were|will|has|have|any|anyone|does anyone|did anyone)\b"#,
                       options: .regularExpression) != nil
    }

    /// Phrases that hand someone the floor in a stand-up.
    static func handsOverTurn(_ text: String) -> Bool {
        text.lowercased().range(of: #"\b(your turn|you're up|you are up|go ahead|over to you|what about you|how about you|next up|you next|take it away|floor is yours|update|yesterday|today|blocker|blockers|blocked|anything new|how's it going|how is it going|where are we|where are you|status|what have you got|what's new|over to)\b"#,
                                options: .regularExpression) != nil
    }
}
