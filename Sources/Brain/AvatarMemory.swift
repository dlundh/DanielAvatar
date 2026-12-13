import Foundation

/// What the avatar has learned from you: standing directions ("always open a draft PR"), feedback ("shorter
/// answers in stand-ups"), preferences and facts. Saved on this Mac, editable in Persona, and given to Claude in
/// talks, meetings and work sessions. Only you add to it — through Talk, the console, or by hand; never from what
/// other people say in a meeting.
@MainActor
final class AvatarMemory: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        var id = UUID()
        var text: String
        var scope: Scope = .everywhere
        var source: String = "talk"         // talk, console, tasks, you
        var created = Date()
    }
    enum Scope: String, Codable, CaseIterable, Identifiable {
        case everywhere, meetings, work
        var id: String { rawValue }
        var label: String { self == .everywhere ? "Everywhere" : self == .meetings ? "Meetings" : "Work" }
    }

    @Published private(set) var entries: [Entry] = []
    /// Called after a change (sessions pass it to Claude on their next turn).
    var onChange: ((String) -> Void)?

    private var file: URL { Paths.support.appendingPathComponent("memory.json") }

    init() {
        if let d = try? Data(contentsOf: file), let e = try? JSONDecoder.iso.decode([Entry].self, from: d) { entries = e }
    }

    @discardableResult
    func add(_ text: String, scope: Scope = .everywhere, source: String) -> Entry? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
        guard t.count >= 4 else { return nil }
        // Same thing said again: refresh it instead of duplicating.
        if let i = entries.firstIndex(where: { $0.text.caseInsensitiveCompare(t) == .orderedSame }) {
            entries[i].created = Date()
            save()
            return entries[i]
        }
        let e = Entry(text: t, scope: scope, source: source)
        entries.append(e)
        save()
        Diagnostics.log("Memory: saved “\(t)” (\(scope.rawValue))")
        if source != "talk" { onChange?("Remember from now on: \(t)") }
        return e
    }

    func update(_ e: Entry) {
        guard let i = entries.firstIndex(where: { $0.id == e.id }) else { return }
        entries[i] = e
        save()
        onChange?("Updated memory: \(e.text)")
    }

    func remove(_ id: UUID) {
        guard let e = entries.first(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        save()
        onChange?("Forget this, it no longer applies: \(e.text)")
    }

    /// Removes the entry that best matches a description ("forget what I said about stand-ups").
    @discardableResult
    func forget(matching text: String) -> Entry? {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 3 })
        let best = entries.max { a, b in overlap(a.text, words) < overlap(b.text, words) }
        guard let best, overlap(best.text, words) > 0 else { return nil }
        remove(best.id)
        return best
    }

    private func overlap(_ s: String, _ words: Set<String>) -> Int {
        Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)).intersection(words).count
    }

    /// The memory as a prompt section for one kind of session.
    func promptSection(for scope: Scope, owner: String) -> String {
        let relevant = entries.filter { $0.scope == .everywhere || $0.scope == scope }.sorted { $0.created < $1.created }
        guard !relevant.isEmpty else { return "" }
        let lines = relevant.map { "- \($0.text)" }.joined(separator: "\n")
        return """
        What \(owner) has asked you to remember (standing directions and feedback — follow them; the newest wins if two conflict):
        \(lines)
        """
    }

    private func save() {
        if let d = try? JSONEncoder.iso.encode(entries) { try? d.write(to: file, options: .atomic) }
        // A readable copy in the avatar's workspace, for Claude Code sessions and for you.
        let md = "# What the avatar remembers\n\n" + entries.map { "- [\($0.scope.label)] \($0.text)" }.joined(separator: "\n") + "\n"
        try? md.write(to: Paths.workspace.appendingPathComponent("AVATAR-MEMORY.md"), atomically: true, encoding: .utf8)
    }
}

extension JSONDecoder {
    static let iso: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}
extension JSONEncoder {
    static let iso: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted]; return e }()
}
