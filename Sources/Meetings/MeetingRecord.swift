import Foundation

/// Everything kept about a meeting the avatar attended, for reading later as if you'd been there.
struct MeetingRecord: Codable, Identifiable, Hashable {
    struct Line: Codable, Hashable {
        var time: Date
        var speaker: String
        var text: String
    }

    var id: String
    var title: String
    var start: Date
    var end: Date
    var attendees: [String]
    var invite: String                 // the invite's description
    var brief: String = ""             // what the avatar prepared beforehand
    var executiveSummary: String = ""
    var highlights: [String] = []
    var decisions: [String] = []
    var actionItems: [String] = []
    var openQuestions: [String] = []
    var saidForYou: [String] = []      // what the avatar said or promised on your behalf
    var tasks: [String] = []           // work it started
    var notes: [String] = []           // running notes taken during the meeting
    var transcript: [Line] = []

    var duration: TimeInterval { end.timeIntervalSince(start) }
}

/// Saved meeting records (Application Support/DanielAvatar/meetings/records).
@MainActor
final class MeetingHistory: ObservableObject {
    @Published private(set) var records: [MeetingRecord] = []
    private var dir: URL { Paths.ensure(Paths.meetings.appendingPathComponent("records", isDirectory: true)) }

    init() { reload() }

    func reload() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        records = files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? dec.decode(MeetingRecord.self, from: $0) } }
            .sorted { $0.start > $1.start }
    }

    func save(_ r: MeetingRecord) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let safe = r.id.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "-")
        if let d = try? enc.encode(r) { try? d.write(to: dir.appendingPathComponent("\(safe).json"), options: .atomic) }
        reload()
    }

    func delete(_ r: MeetingRecord) {
        let safe = r.id.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "-")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(safe).json"))
        reload()
    }

    /// The record as markdown (to share or keep elsewhere).
    static func markdown(_ r: MeetingRecord) -> String {
        func list(_ title: String, _ items: [String]) -> String { items.isEmpty ? "" : "## \(title)\n\n" + items.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        var md = "# \(r.title)\n\n\(f.string(from: r.start)) · \(Int(r.duration / 60)) min · \(r.attendees.joined(separator: ", "))\n\n"
        if !r.executiveSummary.isEmpty { md += "## Executive summary\n\n\(r.executiveSummary)\n\n" }
        md += list("Highlights", r.highlights) + list("Decisions", r.decisions) + list("Action items", r.actionItems)
            + list("Open questions", r.openQuestions) + list("Said or promised on your behalf", r.saidForYou) + list("Work started", r.tasks)
            + list("Notes taken during the meeting", r.notes)
        md += "## Transcript\n\n" + r.transcript.map { "**\($0.speaker)**: \($0.text)" }.joined(separator: "\n\n")
        return md
    }
}
