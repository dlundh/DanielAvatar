import SwiftUI

struct MeetingsView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var calendar: CalendarService
    @EnvironmentObject var agent: MeetingAgent
    var openConsole: () -> Void
    @State private var pasted = ""
    @State private var pastedTitle = ""
    @State private var newFeed = ""

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Paste a Teams, Zoom or Meet link to join now", text: $pasted)
                    TextField("Title (optional)", text: $pastedTitle).frame(width: 180)
                    Button("Join now") {
                        Task { await app.joinLink(pasted, title: pastedTitle); pasted = "" }
                    }
                    .disabled(MeetingLink.find(in: [pasted]) == nil || agent.isActive)
                }
                HStack {
                    Button { openConsole(); Task { await app.joinCurrentMeeting(.teams) } } label: {
                        Label("Take over the Teams meeting open now", systemImage: "person.crop.square.badge.video")
                    }
                    .disabled(agent.isActive)
                    Text("Start or join a meeting in Teams yourself, then press this: the avatar joins in with its face and voice.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Join every meeting that has a link automatically", isOn: $app.settings.autoJoinByDefault)
                HStack {
                    Text("Also join invites that mention")
                    TextField("keyword", text: $app.settings.autoJoinKeyword).frame(width: 120)
                    Text("in the title or description").foregroundStyle(.secondary)
                }
                Toggle("Start work asked for in meetings right away (new local branch, never pushed)", isOn: $app.settings.startTasksAutomatically)
                Toggle("Show the work when someone asks, without asking me first", isOn: $app.settings.autoApproveWorkShare)
                    .help("Off: you approve each request (Live Console or the notification). Either way only that task's editor window or activity log is shown — never the rest of your screen.")
                Toggle("Disclose that it's an AI stand-in by default", isOn: $app.settings.discloseByDefault)
            } header: { Text("Join") }

            Section {
                if calendar.meetings.isEmpty {
                    Text(calendar.access == "Allowed" ? "No meetings in the next 7 days." : "Allow calendar access in Setup, or add an ICS feed below.")
                        .foregroundStyle(.secondary)
                }
                ForEach(calendar.meetings) { m in
                    MeetingRow(meeting: m, openConsole: openConsole)
                }
            } header: {
                HStack {
                    Text("Upcoming")
                    Spacer()
                    Button { Task { await calendar.refresh(icsFeeds: app.settings.icsFeeds) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                }
            }

            Section {
                Text("Every account added in System Settings › Internet Accounts (Microsoft 365/Exchange, Google, iCloud) shows up automatically. You can also paste a private calendar feed (Outlook “Publish calendar” ICS link, or Google “Secret address in iCal format”).")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(app.settings.icsFeeds, id: \.self) { feed in
                    HStack {
                        Text(URL(string: feed)?.host ?? feed).lineLimit(1)
                        Spacer()
                        Button(role: .destructive) { app.settings.icsFeeds.removeAll { $0 == feed } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("https://… .ics", text: $newFeed)
                    Button("Add feed") { app.settings.icsFeeds.append(newFeed); newFeed = "" }
                        .disabled(!(newFeed.hasPrefix("http") || newFeed.hasPrefix("webcal")))
                    Button("Internet Accounts…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
                    }
                }
            } header: { Text("Calendars & accounts") }
        }
        .formStyle(.grouped)
    }
}

struct MeetingRow: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var agent: MeetingAgent
    let meeting: UpcomingMeeting
    var openConsole: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.start, format: .dateTime.weekday(.abbreviated).hour().minute()).font(.callout.monospacedDigit())
                Text(meeting.start.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 110, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title).font(.headline)
                HStack(spacing: 6) {
                    if let link = meeting.link { StatusPill(text: link.platform.label, color: .blue) } else { StatusPill(text: "No video link") }
                    Text(meeting.calendar).font(.caption).foregroundStyle(.secondary)
                    if !meeting.attendees.isEmpty {
                        Text("· \(meeting.attendees.count) people").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if meeting.link != nil {
                VStack(alignment: .trailing, spacing: 4) {
                    Toggle("Avatar joins", isOn: Binding(get: { app.isAutoJoin(meeting) }, set: { app.setAutoJoin(meeting.id, $0) }))
                    Toggle("Disclose AI", isOn: Binding(get: { app.disclose(for: meeting.id) }, set: { app.setDisclose(meeting.id, $0) }))
                        .font(.caption)
                }
                .toggleStyle(.switch).controlSize(.small)
                Button("Join now") { openConsole(); Task { await app.joinNow(meeting) } }
                    .disabled(agent.isActive)
            }
        }
        .padding(.vertical, 4)
    }
}
