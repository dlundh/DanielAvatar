import EventKit
import Foundation

struct UpcomingMeeting: Identifiable, Equatable {
    let id: String              // stable per occurrence: event id + start time
    let title: String
    let start: Date
    let end: Date
    let calendar: String
    let attendees: [String]
    let notes: String
    let link: MeetingLink?
    let source: String          // "Calendar" or the ICS feed host

    var context: MeetingContext { MeetingContext(title: title, start: start, end: end, attendees: attendees, notes: notes) }
}

/// Reads meetings from every account in macOS Calendar (Exchange/Microsoft 365, Google, iCloud…),
/// plus any private ICS feed links the user adds. Free, no OAuth apps to register.
@MainActor
final class CalendarService: ObservableObject {
    @Published private(set) var meetings: [UpcomingMeeting] = []
    @Published private(set) var access: String = "Not requested"
    @Published var lastError: String?
    /// The calendar accounts macOS shares with the app, e.g. ["iCloud", "Exchange — you@company.com"].
    @Published private(set) var accounts: [String] = []
    var hasMicrosoftAccount: Bool { accounts.contains { $0.hasPrefix("Exchange") || $0.localizedCaseInsensitiveContains("outlook") || $0.localizedCaseInsensitiveContains("microsoft") } }
    /// Meetings added by link in the app.
    var scheduledLinks: () -> [ScheduledLink] = { [] }
    /// Whether to look in Apple Mail for invitations that aren't calendar events.
    var scanMail: () -> Bool = { false }
    @Published private(set) var mailStatus = ""
    private var mailFound: [MailInvites.Found] = []
    private var lastMailScan = Date.distantPast
    private var mailScanning = false

    private let store = EKEventStore()
    private var refreshTimer: Timer?

    func requestAccess() async {
        do {
            let granted = try await store.requestFullAccessToEvents()
            access = granted ? "Allowed" : "Denied — allow it in System Settings › Privacy & Security › Calendars"
        } catch {
            access = "Error: \(error.localizedDescription)"
        }
    }

    func startAutoRefresh(icsFeeds: @escaping () -> [String]) {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh(icsFeeds: icsFeeds()) }
        }
    }

    func refresh(icsFeeds: [String], manual: Bool = false) async {
        var all: [UpcomingMeeting] = []
        let now = Date()
        let horizon = now.addingTimeInterval(7 * 24 * 3600)
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            access = "Allowed"
            let found = Set(store.calendars(for: .event).map { c -> String in
                let kind: String
                switch c.source.sourceType {
                case .exchange: kind = "Exchange"
                case .calDAV: kind = c.source.title.localizedCaseInsensitiveContains("icloud") ? "iCloud" : "CalDAV"
                case .local: kind = "On My Mac"
                case .subscribed: kind = "Subscribed"
                case .birthdays: kind = ""
                default: kind = "Other"
                }
                return kind.isEmpty ? "" : (kind == c.source.title || kind == "iCloud" ? kind : "\(kind) — \(c.source.title)")
            }).filter { !$0.isEmpty }.sorted()
            if found != Set(accounts).sorted() {
                accounts = found
                Diagnostics.log("Calendar accounts: \(found.joined(separator: ", "))")
            }
            let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-3600), end: horizon, calendars: nil)
            for e in store.events(matching: predicate) where !e.isAllDay && e.endDate > now {
                let link = MeetingLink.find(in: [e.url?.absoluteString, e.location, e.notes])
                let attendees = (e.attendees ?? []).compactMap { $0.name ?? $0.url.absoluteString.replacingOccurrences(of: "mailto:", with: "") }
                all.append(UpcomingMeeting(id: "\(e.calendarItemIdentifier)|\(Int(e.startDate.timeIntervalSince1970))",
                                           title: e.title ?? "Untitled", start: e.startDate, end: e.endDate,
                                           calendar: e.calendar.title, attendees: attendees, notes: Self.trimNotes(e.notes),
                                           link: link, source: "Calendar"))
            }
        }
        for feed in icsFeeds {
            all += await ICSFeed.fetch(feed, from: now.addingTimeInterval(-3600), to: horizon)
        }
        if scanMail() {
            // Mail is slow to search, so look at most every 5 minutes (or when asked to refresh by hand after a while).
            if !mailScanning, Date().timeIntervalSince(lastMailScan) > (manual ? 30 : 290) {
                mailScanning = true
                mailStatus = "Mail: looking for invitations…"
                let (found, error) = await MailInvites.scan()
                mailScanning = false
                lastMailScan = Date()
                if error == nil { mailFound = found }
                mailStatus = error.map { "Mail: \($0)" } ?? "Mail: \(found.count) invitation\(found.count == 1 ? "" : "s") with a meeting link in the last 2 days"
            }
            for f in mailFound where f.end > now {
                if all.contains(where: { $0.link?.url == f.link.url }) { continue }
                all.append(UpcomingMeeting(id: "mail|\(f.link.url.absoluteString)|\(Int(f.start.timeIntervalSince1970))", title: f.title,
                                           start: f.start, end: f.end, calendar: "From Mail", attendees: [], notes: "",
                                           link: f.link, source: "Mail"))
            }
        } else { mailStatus = ""; mailFound = [] }
        for s in scheduledLinks() {
            let end = s.start.addingTimeInterval(Double(s.minutes) * 60)
            guard end > now else { continue }
            // Skip it if the same meeting also arrived through a calendar.
            let link = MeetingLink.find(in: [s.link])
            if all.contains(where: { $0.link?.url == link?.url && abs($0.start.timeIntervalSince(s.start)) < 600 }) { continue }
            all.append(UpcomingMeeting(id: "link|\(s.id.uuidString)", title: s.title.isEmpty ? "\(link?.platform.label ?? "Online") meeting" : s.title,
                                       start: s.start, end: end, calendar: "Added by link", attendees: [], notes: "",
                                       link: link, source: "Link"))
        }
        meetings = all.filter { $0.end > now }.sorted { $0.start < $1.start }
    }

    nonisolated static func trimNotes(_ notes: String?) -> String {
        guard let notes else { return "" }
        // Drop the boilerplate join blocks that Teams/Zoom paste into invites.
        let cut = notes.components(separatedBy: "________________").first ?? notes
        return String(cut.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1500))
    }
}

/// Minimal ICS reader for private calendar feed links (Outlook "publish calendar", Google "secret address").
enum ICSFeed {
    static func fetch(_ urlString: String, from: Date, to: Date) async -> [UpcomingMeeting] {
        let normalized = urlString.replacingOccurrences(of: "webcal://", with: "https://")
        guard let url = URL(string: normalized), let (data, _) = try? await URLSession.shared.data(from: url) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n ", with: "").replacingOccurrences(of: "\n ", with: "")
        var out: [UpcomingMeeting] = []
        for block in text.components(separatedBy: "BEGIN:VEVENT").dropFirst() {
            let body = block.components(separatedBy: "END:VEVENT").first ?? ""
            var fields: [String: String] = [:]
            var attendees: [String] = []
            for line in body.split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let keyPart = String(line[..<colon]), value = String(line[line.index(after: colon)...])
                let key = keyPart.split(separator: ";").first.map(String.init) ?? keyPart
                if key == "ATTENDEE" {
                    if let cn = keyPart.range(of: #"CN=([^;:]+)"#, options: .regularExpression) {
                        attendees.append(String(keyPart[cn].dropFirst(3)).replacingOccurrences(of: "\"", with: ""))
                    }
                } else if fields[key] == nil {
                    fields[key] = value
                }
                if key == "DTSTART" || key == "DTEND" { fields[key + "_TZ"] = keyPart }
            }
            guard let s = parseDate(fields["DTSTART"], params: fields["DTSTART_TZ"]),
                  s >= from, s <= to else { continue }
            let e = parseDate(fields["DTEND"], params: fields["DTEND_TZ"]) ?? s.addingTimeInterval(1800)
            let desc = unescape(fields["DESCRIPTION"] ?? "")
            let loc = unescape(fields["LOCATION"] ?? "")
            out.append(UpcomingMeeting(id: "\(fields["UID"] ?? UUID().uuidString)|\(Int(s.timeIntervalSince1970))",
                                       title: unescape(fields["SUMMARY"] ?? "Untitled"), start: s, end: e,
                                       calendar: url.host ?? "ICS", attendees: attendees,
                                       notes: CalendarService.trimNotes(desc),
                                       link: MeetingLink.find(in: [fields["URL"], loc, desc]), source: url.host ?? "ICS"))
        }
        return out
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\,", with: ",").replacingOccurrences(of: "\\;", with: ";")
    }

    private static func parseDate(_ value: String?, params: String?) -> Date? {
        guard let value else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if value.hasSuffix("Z") {
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        } else if value.count == 8 {
            return nil   // all-day
        } else {
            if let p = params, let r = p.range(of: #"TZID=([^;:]+)"#, options: .regularExpression),
               let tz = TimeZone(identifier: String(p[r].dropFirst(5))) { f.timeZone = tz } else { f.timeZone = .current }
            f.dateFormat = "yyyyMMdd'T'HHmmss"
        }
        return f.date(from: value)
    }
}
