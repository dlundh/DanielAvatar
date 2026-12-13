import CoreImage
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
        var people: [String] = []          // name labels on the participant tiles (may include your own)
        var others: Int?                   // how many other people seem to be in the call (nil = can't tell)
        var otherNamesake: String?         // someone else on the call with your first name
        var waiting = false                // still in the lobby / pre-join screen, or alone in the call
        var ended = false                  // "You left the meeting", "Meeting ended", "Rejoin"…
    }

    @Published private(set) var reading = Reading()
    @Published private(set) var lastOwnerFocus = Date.distantPast
    @Published private(set) var lastOtherFocus = Date.distantPast

    /// The owner's open ticket keys (fetched when the meeting starts).
    var ownerTickets: Set<String> = []
    var ownerNames: [String] = []         // full name and aliases ("Alex Kim", "Kim", "AK")
    var colleagueNames: [String] = []     // people who share the owner's first name
    var onFocusChange: ((Focus, Reading) -> Void)?
    /// The avatar's own display name in the meeting app (its tile label is not another person).
    var selfName = ""
    var firstName = ""
    /// Smoothed: changes only after two readings agree, so a flicker doesn't flip the reply rules.
    @Published private(set) var othersInCall: Int?
    @Published private(set) var namesakeInCall: String?
    /// In the lobby or on the pre-join screen: nobody can hear the avatar yet.
    @Published private(set) var inLobby = false
    /// The meeting window shows that the call is over (you left in the meeting app, or it ended).
    @Published private(set) var callEnded = false
    /// When the current people count was first seen (greet only once it has held a few seconds).
    private(set) var othersSince = Date.distantFuture
    private var pendingOthers: Int??

    private var busy = false
    private var lastRun = Date.distantPast
    private let interval: TimeInterval = 2.0

    /// The biggest face in the meeting window (usually the person talking) is smiling.
    @Published private(set) var speakerSmiling = false
    var onSpeakerSmile: (() -> Void)?

    /// Feed every captured frame; text is recognized at most every 2 s, off the main thread.
    func consider(_ image: CGImage) {
        guard !busy, Date().timeIntervalSince(lastRun) >= interval else { return }
        busy = true
        lastRun = Date()
        Task.detached(priority: .utility) { [weak self] in
            let lines = Self.recognize(image)
            let smiling = Self.biggestFaceSmiles(image)
            await MainActor.run {
                guard let self else { return }
                self.analyze(lines)
                if smiling, !self.speakerSmiling { self.onSpeakerSmile?() }
                self.speakerSmiling = smiling
                self.busy = false
            }
        }
    }

    nonisolated private static let faceDetector = CIDetector(ofType: CIDetectorTypeFace, context: nil,
                                                              options: [CIDetectorAccuracy: CIDetectorAccuracyLow])

    nonisolated private static func biggestFaceSmiles(_ image: CGImage) -> Bool {
        guard let det = faceDetector else { return false }
        let faces = det.features(in: CIImage(cgImage: image), options: [CIDetectorSmile: true]).compactMap { $0 as? CIFaceFeature }
        guard let big = faces.max(by: { $0.bounds.width < $1.bounds.width }),
              big.bounds.width > CGFloat(image.width) * 0.08 else { return false }
        return big.hasSmile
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
        countPeople(lines, into: &r)
        if callEnded != r.ended { callEnded = r.ended; if r.ended { Diagnostics.log("[meeting] The meeting window says the call is over") } }
        if inLobby != r.waiting { inLobby = r.waiting; Diagnostics.log("[meeting] \(r.waiting ? "Waiting to be let in (lobby or pre-join screen)" : "In the meeting") ") }
        if pendingOthers == .some(r.others) { if othersInCall != r.others { othersSince = Date(); othersInCall = r.others; Diagnostics.log("[meeting] People in the call besides the avatar: \(r.others.map(String.init) ?? "unknown") (\(r.people.joined(separator: ", ")))") } }
        pendingOthers = .some(r.others)
        if let n = r.otherNamesake { namesakeInCall = n }
        let changed = r.focus != reading.focus
        reading = r
        if changed { onFocusChange?(r.focus, r) }
    }
}

extension ScreenWatcher {
    private static let uiWords: Set<String> = ["chat", "people", "react", "reactions", "view", "rooms", "apps", "more", "camera", "mic",
        "share", "leave", "record", "recording", "microsoft", "teams", "meeting", "join", "mute", "unmute", "raise", "hand", "edit",
        "window", "help", "file", "options", "settings", "participants", "invite", "copy", "link", "everyone", "spotlight", "pin",
        "gallery", "together", "speaker", "focus", "captions", "transcript", "notes", "whiteboard", "breakout", "end", "call",
        "zoom", "google", "meet", "present", "presenting", "is", "you", "your", "the", "and", "of", "to", "in", "for", "with",
        "waiting", "lobby", "admit", "start", "stop", "video", "audio", "screen", "new", "today", "tomorrow", "story", "points",
        "progress", "done", "review", "backlog", "sprint", "board", "epic", "filters", "quick", "ready", "qa", "status", "assignee",
        "macbook", "pro", "air", "speakers", "speaker", "microphone", "blackhole", "iphone", "ipad", "airpods", "headphones", "headset",
        "external", "built-in", "display", "noise", "suppression", "default", "system", "virtual", "danielavatar", "camera", "facetime", "hd"]

    /// Participant tiles carry a name label ("Alex Kim", "Sam Lee (Guest)"). Count them to tell a one-on-one
    /// from a group call. Readings while a busy screen is shared are skipped (too much other text).
    fileprivate func countPeople(_ lines: [String], into r: inout Reading) {
        // Lobby, pre-join screen or an empty call: there's nobody to talk to yet.
        let lower = lines.joined(separator: " ").lowercased()
        let endedPhrases = ["you left the meeting", "you left the call", "meeting ended", "meeting has ended", "call ended",
                            "the call has ended", "you've left", "you have left", "how was the call", "how was your call",
                            "rate your call", "this meeting has been ended", "removed from the meeting"]
        r.ended = endedPhrases.contains(where: lower.contains) || (lower.contains("rejoin") && !lower.contains("leave"))
        if r.ended { r.others = 0; return }
        let lobby = ["let you in soon", "should let you in", "waiting for someone to let you in", "you're in the lobby", "in the lobby",
                     "asking to be let in", "will let you in", "waiting for the host", "please wait, the meeting host", "ready to join?",
                     "choose your video and audio options", "join now"]
        let alone = ["waiting for others to join", "you're the only one here", "no one else is here", "you are the only one"]
        if lobby.contains(where: lower.contains) { r.waiting = true; r.others = 0; return }
        if alone.contains(where: lower.contains) { r.waiting = false; r.others = 0; return }
        // An explicit count, when the app shows one ("3 participants", "People (3)", "In this meeting (3)").
        let joined = lines.joined(separator: "\n")
        for pattern in [#"(?i)\b(\d{1,3})\s+participants?\b"#, #"(?i)\bpeople\s*\(?(\d{1,3})\)?"#, #"(?i)in this meeting\s*\((\d{1,3})\)"#] {
            if let m = joined.range(of: pattern, options: .regularExpression),
               let n = Int(joined[m].filter(\.isNumber)), n >= 1, n < 500 {
                r.others = n - 1
            }
        }
        let busyScreen = r.boardLike || lines.count > 45
        var names: [String] = []
        var overflow = 0
        for raw in lines {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let m = line.range(of: #"^\+(\d{1,3})$"#, options: .regularExpression) { overflow += Int(line[m].dropFirst()) ?? 0; continue }
            line = line.replacingOccurrences(of: #"\s*\((guest|external|organizer|presenter|host|me|you)\)"#, with: "", options: [.regularExpression, .caseInsensitive])
            let words = line.split(separator: " ")
            guard (2...4).contains(words.count), line.count <= 40 else { continue }
            let looksLikeName = words.allSatisfy { w in
                guard let f = w.first, f.isUppercase, f.isLetter else { return false }
                return w.allSatisfy { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "." } && !Self.uiWords.contains(w.lowercased())
            }
            if looksLikeName { names.append(line) }
        }
        r.people = names
        let first = firstName.lowercased()
        let mine = Set(ownerNames.map { $0.lowercased() } + [selfName.lowercased()])
        r.otherNamesake = names.first { n in
            let l = n.lowercased()
            return !first.isEmpty && l.hasPrefix(first + " ") && !mine.contains(l)
        }
        guard r.others == nil, !busyScreen else { if busyScreen && r.others == nil { r.others = othersInCall }; return }
        guard !names.isEmpty else { return }
        // Your own tile may be labelled with your name; don't count it as another person.
        let selfCount = names.filter { $0.lowercased() == selfName.lowercased() }.count
        let others = names.count - (selfCount >= 1 && names.count >= 2 ? 1 : 0) + overflow
        r.others = max(1, others)
    }
}

/// How a remark refers to the owner.
enum Addressing: Equatable {
    case byFullName        // "Alex Kim", "Kim", "AK" — unambiguous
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
