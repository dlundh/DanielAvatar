import Foundation

/// Rewrites text the way a person would say it, so the voice doesn't trip over things only meant to be read:
/// ticket keys, version numbers, URLs, symbols and leftover formatting. The transcript keeps the original text.
enum SpokenText {
    static func forVoice(_ text: String) -> String {
        var t = text
        // Pull request / issue numbers: "#482" → "number four eighty-two".
        t = replace(#"(?<![\w&])#(\d{1,6})\b"#, in: t) { m in "number " + sayNumberLikeAnID(m[1]) }
        // Formatting that slipped through: **bold**, `code`, # headings, bullets.
        t = t.replacingOccurrences(of: #"[*_`#]+"#, with: "", options: .regularExpression)
        // Links are never read out.
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "a link", options: .regularExpression)
        // Ticket keys: "KTLO-2139" → "K T L O twenty-one thirty-nine".
        t = replace(#"\b([A-Z]{2,10})-(\d{1,6})\b"#, in: t) { m in
            spell(m[1]) + " " + sayNumberLikeAnID(m[2])
        }
        // Versions: "v2.3.1" → "version 2 point 3 point 1".
        t = replace(#"\bv(\d+(?:\.\d+)+)\b"#, in: t) { m in "version " + m[1].replacingOccurrences(of: ".", with: " point ") }
        let words: [(String, String)] = [
            (#"\be\.g\.,?"#, "for example,"), (#"\bi\.e\.,?"#, "that is,"), (#"\betc\."#, "and so on"),
            (#"\bvs\.?(?=\s)"#, "versus"), (#"\s&\s"#, " and "), (#"(\d)\s?%"#, "$1 percent"),
            (#"\s->\s|\s→\s"#, ", then "), (#"\s/\s"#, " or "), (#"\(([^)]{1,60})\)"#, ", $1,"),
        ]
        for (pattern, spoken) in words {
            t = t.replacingOccurrences(of: pattern, with: spoken, options: [.regularExpression, .caseInsensitive])
        }
        t = t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+([,.!?])"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #",\s*,"#, with: ",", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

    private static func spell(_ letters: String) -> String { letters.map(String.init).joined(separator: " ") }

    /// IDs are said in pairs, like people do: 2139 → "twenty-one thirty-nine", 482 → "four eighty-two", 7 → "seven".
    static func sayNumberLikeAnID(_ digits: String) -> String {
        let d = Array(digits)
        func two(_ s: String) -> String {
            guard let n = Int(s) else { return s }
            if s.count == 2, s.first == "0" { return "oh " + words(n) }
            return words(n)
        }
        switch d.count {
        case 1, 2: return words(Int(digits) ?? 0)
        case 3: return words(Int(String(d[0])) ?? 0) + " " + two(String(d[1...2]))
        case 4: return two(String(d[0...1])) + " " + two(String(d[2...3]))
        default: return d.map { words(Int(String($0)) ?? 0) }.joined(separator: " ")
        }
    }

    private static func words(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .spellOut
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }

    private static func replace(_ pattern: String, in text: String, _ make: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        var out = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            var groups: [String] = []
            for i in 0..<m.numberOfRanges {
                groups.append(Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "")
            }
            if let r = Range(m.range, in: out) { out.replaceSubrange(r, with: make(groups)) }
        }
        return out
    }
}
