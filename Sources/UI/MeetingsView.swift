import SwiftUI

struct MeetingsView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var calendar: CalendarService
    @EnvironmentObject var agent: MeetingAgent
    var openConsole: () -> Void
    @State private var pasted = ""
    @State private var pastedTitle = ""
    @State private var newFeed = ""
    @State private var schedLink = ""
    @State private var schedTitle = ""
    @State private var schedStart = Date().addingTimeInterval(15 * 60)
    @State private var schedMinutes = 30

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
                HStack {
                    Toggle("Answer Teams calls from", isOn: $app.settings.answerCalls)
                    TextField("names or emails, comma-separated", text: $app.settings.answerCallsFrom,
                              prompt: Text(app.settings.ownerName)).frame(width: 260)
                }
                .help("Call the avatar's Teams account from your phone and the Mac picks up with video; with DanielAvatar Camera as Teams' camera, the avatar takes the call. Anyone not listed is left ringing.")
                if app.settings.answerCalls {
                    Text("Reach your avatar from anywhere: video-call its Teams account. Keep this Mac awake and plugged in, with Teams and DanielAvatar open, and set Teams' default camera to DanielAvatar Camera and microphone to \(app.settings.virtualMicName). Blank list = your name only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("My voice follows the camera", isOn: $app.settings.voiceFollowsCamera)
                    .help("Set the meeting app's microphone to \(app.settings.virtualMicName) once. While you're on your own camera, your real voice goes through it; when you pick DanielAvatar Camera, the avatar's voice does. DanielAvatar must be running for your voice to be heard.")
                if app.settings.voiceFollowsCamera {
                    Text("Set Teams' microphone to “\(app.settings.virtualMicName)” once. Then the camera is the only switch: your own camera = your voice, DanielAvatar Camera = the avatar's. Keep DanielAvatar open during those meetings, or Teams will hear silence.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Step in when I choose “DanielAvatar Camera” in a meeting", isOn: $app.settings.autoTakeOverMeetings)
                    .help("In a meeting you've joined yourself, pick DanielAvatar Camera (and BlackHole 2ch as the microphone) and the avatar takes over within a few seconds. Switch back to your own camera and it steps out — you stay in the call.")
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
                HStack {
                    TextField("Teams, Zoom or Meet link from the invite", text: $schedLink)
                    TextField("Title (optional)", text: $schedTitle).frame(width: 180)
                }
                HStack {
                    DatePicker("Starts", selection: $schedStart, in: Date().addingTimeInterval(-3600)...).labelsHidden()
                    Picker("Length", selection: $schedMinutes) {
                        ForEach([15, 30, 45, 60, 90], id: \.self) { Text("\($0) min").tag($0) }
                    }.frame(width: 140)
                    Spacer()
                    Button("Schedule the avatar") {
                        app.settings.scheduledLinks.append(ScheduledLink(title: schedTitle, link: schedLink, start: schedStart, minutes: schedMinutes))
                        schedLink = ""; schedTitle = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(MeetingLink.find(in: [schedLink]) == nil)
                }
                Text("For an invite in a calendar this Mac doesn't have: in Teams, open the meeting, choose Copy link (or copy “Join the meeting now” from the invite), paste it here with the time. The avatar joins on time.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Schedule by link") }

            Section {
                if calendar.access == "Allowed", !calendar.hasMicrosoftAccount {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No Microsoft (Teams/Outlook) calendar on this Mac yet").font(.callout.weight(.semibold))
                            Text("Teams meetings show up here once the account that receives the invites is added in System Settings › Internet Accounts › Microsoft Exchange (work or personal Outlook/Teams accounts both work), with Calendars turned on. Or schedule by link above.")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Open Internet Accounts…") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
                            }
                        }
                    }
                }
                if calendar.meetings.isEmpty {
                    Text(calendar.access == "Allowed" ? "No meetings in the next 7 days." : "Allow calendar access in Setup, or add an ICS feed below.")
                        .foregroundStyle(.secondary)
                }
                ForEach(calendar.meetings) { m in
                    HStack {
                        MeetingRow(meeting: m, openConsole: openConsole)
                        if m.source == "Link", let id = UUID(uuidString: String(m.id.dropFirst(5))) {
                            Button(role: .destructive) { app.settings.scheduledLinks.removeAll { $0.id == id } } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("Remove this scheduled meeting")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Upcoming")
                    Spacer()
                    Button { Task { await calendar.refresh(icsFeeds: app.settings.icsFeeds, manual: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                }
            }

            Section {
                Toggle("Find meeting invitations in Apple Mail", isOn: $app.settings.findInvitesInMail)
                    .help("For invites that arrive as an email with a link and a time but never become calendar events (personal Teams “Share meeting invite”). Only recent emails containing a Teams, Zoom or Meet link are read, and only their title, time and link are used. Apple Mail needs to be open.")
                if !calendar.mailStatus.isEmpty { Text(calendar.mailStatus).font(.caption).foregroundStyle(.secondary) }
                Text("Reads every inbox in Apple Mail — iCloud, Gmail, Outlook, work mail. For Gmail, add your Google account in Internet Accounts with Mail and Calendars on: Google Calendar invitations then arrive as calendar events, and shared links in Gmail are found here.")
                    .font(.caption).foregroundStyle(.secondary)
                if !calendar.accounts.isEmpty {
                    LabeledContent("Reading", value: calendar.accounts.joined(separator: " · ")).font(.callout)
                }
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
