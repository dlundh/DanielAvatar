import AppKit
import Foundation

/// Finds meeting invitations in Apple Mail that never became calendar events — e.g. personal Teams'
/// "Share meeting invite", which emails plain text: a title, a date and time, and a join link.
///
/// Opt-in. Only messages from the last few days that contain a Teams, Zoom or Meet link are looked at,
/// and only the title, time and link are kept (in memory). Nothing else from your mail is read into the app or stored.
enum MailInvites {
    struct Found: Equatable { var title: String; var start: Date; var end: Date; var link: MeetingLink; var subject: String }

    /// Runs off the main thread: Mail's scripting can take a few seconds.
    static func scan(days: Int = 2) async -> (found: [Found], error: String?) {
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.apple.mail" }) else {
            return ([], "Apple Mail isn't open")
        }
        // Mail does the filtering itself (much faster than reading every message from here).
        let script = """
        set sep to (ASCII character 30)
        set rs to (ASCII character 31)
        set out to ""
        with timeout of 240 seconds
        tell application "Mail"
            repeat with acc in accounts
                try
                    set mbx to mailbox "INBOX" of acc
                    set hits to (messages of mbx whose date received > ((current date) - \(days) * days) and (content contains "teams." or content contains "zoom.us/j" or content contains "meet.google.com"))
                    repeat with m in hits
                        try
                            set c to content of m as string
                            if (length of c) > 3000 then set c to text 1 thru 3000 of c
                            set out to out & (subject of m) & sep & c & rs
                        end try
                    end repeat
                end try
            end repeat
        end tell
        end timeout
        return out
        """
        return await Task.detached(priority: .utility) { () -> ([Found], String?) in
            var err: NSDictionary?
            guard let result = NSAppleScript(source: script)?.executeAndReturnError(&err).stringValue else {
                let msg = (err?[NSAppleScript.errorMessage] as? String) ?? "Mail couldn't be read"
                return ([], msg)
            }
            let found = result.split(separator: "\u{1F}").compactMap { rec -> Found? in
                let parts = rec.split(separator: "\u{1E}", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return nil }
                return parse(subject: parts[0], body: parts[1])
            }
            return (found, nil)
        }.value
    }

    /// "You're invited to <title>\n<date>\n<start> - <end> (TZ)\n<link>" and similar invite texts.
    static func parse(subject: String, body: String) -> Found? {
        guard let link = MeetingLink.find(in: [body]) else { return nil }
        let text = body.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
        var title = subject.trimmingCharacters(in: .whitespaces)
        if let r = text.range(of: #"(?i)invited to\s+([^\n]+)"#, options: .regularExpression) {
            title = String(text[r]).replacingOccurrences(of: #"(?i)^invited to\s+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Dates: join the lines before the link (date on one line, times on the next) and let the system read them.
        let head = text.components(separatedBy: link.url.absoluteString).first ?? text
        let flat = head.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "–", with: "-")
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        let matches = detector.matches(in: flat, range: NSRange(flat.startIndex..., in: flat)).filter { $0.date != nil }
        guard !matches.isEmpty else { return nil }
        // Prefer a match that includes a time of day; fall back to combining a day with a time.
        let cal = Calendar.current
        var start: Date?
        var end: Date?
        for m in matches {
            guard let d = m.date else { continue }
            let hasTime = cal.component(.hour, from: d) != 12 || cal.component(.minute, from: d) != 0 || (flat as NSString).substring(with: m.range).range(of: #"\d:\d\d|\d\s*(am|pm)"#, options: [.regularExpression, .caseInsensitive]) != nil
            if start == nil, hasTime {
                start = d
                if m.duration > 0 { end = d.addingTimeInterval(m.duration) }
            } else if start != nil, end == nil, hasTime, d > start! {
                end = d
            }
        }
        // "Saturday, December 12, 2026" + "9:05 pm - 9:35 pm": the times may come out on today's date; move them to the stated day.
        if let s = start, let day = matches.compactMap(\.date).first, !cal.isDate(s, inSameDayAs: day),
           (flat as NSString).substring(with: matches[0].range).range(of: #"\d:\d\d"#, options: .regularExpression) == nil {
            let t = cal.dateComponents([.hour, .minute], from: s)
            if let moved = cal.date(bySettingHour: t.hour ?? 0, minute: t.minute ?? 0, second: 0, of: day) {
                if let e = end { end = moved.addingTimeInterval(e.timeIntervalSince(s)) }
                start = moved
            }
        }
        guard let s = start else { return nil }
        return Found(title: title.isEmpty ? "\(link.platform.label) meeting" : title, start: s,
                     end: end.flatMap { $0 > s ? $0 : nil } ?? s.addingTimeInterval(30 * 60), link: link, subject: subject)
    }
}
