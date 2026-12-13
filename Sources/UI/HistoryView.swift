import AppKit
import SwiftUI

/// Meetings the avatar attended: executive summary, highlights, decisions, action items, and the full transcript.
struct HistoryView: View {
    @EnvironmentObject var history: MeetingHistory
    @State private var selection: String?
    @State private var search = ""

    private var filtered: [MeetingRecord] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return history.records }
        return history.records.filter { r in
            r.title.lowercased().contains(q) || r.executiveSummary.lowercased().contains(q)
                || r.transcript.contains { $0.text.lowercased().contains(q) }
        }
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search meetings", text: $search).textFieldStyle(.roundedBorder).padding(8)
                List(selection: $selection) {
                    if filtered.isEmpty {
                        Text("Meetings the avatar attends appear here with a summary you can read later.").foregroundStyle(.secondary)
                    }
                    ForEach(filtered) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(.headline).lineLimit(2)
                            Text("\(r.start.formatted(date: .abbreviated, time: .shortened)) · \(max(1, Int(r.duration / 60))) min")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(r.id)
                    }
                }
            }
            .frame(minWidth: 260, idealWidth: 300)

            Group {
                if let id = selection, let r = history.records.first(where: { $0.id == id }) {
                    RecordDetail(record: r)
                } else {
                    ContentUnavailableView("Select a meeting", systemImage: "clock.arrow.circlepath",
                                           description: Text("Catch up on meetings the avatar attended for you."))
                }
            }
            .frame(minWidth: 460)
        }
        .onAppear { history.reload(); if selection == nil { selection = history.records.first?.id } }
    }
}

private struct RecordDetail: View {
    @EnvironmentObject var history: MeetingHistory
    let record: MeetingRecord
    @State private var showTranscript = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.title).font(.title2.weight(.semibold))
                        Text("\(record.start.formatted(date: .complete, time: .shortened)) · \(max(1, Int(record.duration / 60))) min")
                            .foregroundStyle(.secondary)
                        if !record.attendees.isEmpty { Text(record.attendees.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Button { copyMarkdown() } label: { Label("Copy as Markdown", systemImage: "doc.on.doc") }
                    Menu { Button("Delete", role: .destructive) { history.delete(record) } } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize()
                }
                if !record.executiveSummary.isEmpty {
                    card("Executive summary", icon: "text.alignleft") { Text(record.executiveSummary).textSelection(.enabled) }
                }
                bullets("Highlights", icon: "sparkles", record.highlights)
                bullets("Decisions", icon: "checkmark.seal", record.decisions)
                bullets("Action items", icon: "checklist", record.actionItems)
                bullets("Open questions", icon: "questionmark.bubble", record.openQuestions)
                bullets("Said or promised for you", icon: "person.wave.2", record.saidForYou)
                bullets("Work started", icon: "hammer", record.tasks)
                bullets("Notes taken during the meeting", icon: "note.text", record.notes)
                if !record.brief.isEmpty {
                    DisclosureGroup("What the avatar prepared beforehand") { Text(record.brief).font(.callout).textSelection(.enabled) }
                }
                DisclosureGroup("Full transcript (\(record.transcript.count) lines)", isExpanded: $showTranscript) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(record.transcript.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .top, spacing: 8) {
                                Text(line.time.formatted(date: .omitted, time: .shortened)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(line.speaker).font(.caption.weight(.semibold)).frame(width: 90, alignment: .leading)
                                Text(line.text).font(.callout).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
            }
            .padding()
        }
    }

    @ViewBuilder private func bullets(_ title: String, icon: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            card(title, icon: icon) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items, id: \.self) { Text("• \($0)").textSelection(.enabled) }
                }
            }
        }
    }

    private func card<C: View>(_ title: String, icon: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func copyMarkdown() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MeetingHistory.markdown(record), forType: .string)
    }
}
