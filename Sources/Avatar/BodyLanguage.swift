import Foundation

/// The avatar's body language: head poses, nods and shakes, and expressions.
///
/// Two ways in:
/// - **Direct requests** ("look to the left", "nod", "tilt your head") are recognized on-device and done instantly.
/// - **Cues from Claude** like `[[nod]]` or `[[look left]]` inside its reply are stripped from the spoken text
///   and performed when that sentence is spoken.
enum BodyLanguage {
    static let actions = ["look left", "look right", "look up", "look down", "look center", "tilt left", "tilt right",
                          "nod", "double nod", "shake", "thinking", "smile", "serious", "surprised"]

    /// Text for the system prompt explaining the cues.
    static let promptGuide = """
    Body language: you control your avatar's head. Put cues in double brackets anywhere in a reply and they are \
    performed (silently) when that sentence is spoken: [[look left]], [[look right]], [[look up]], [[look down]], \
    [[look center]], [[tilt left]], [[tilt right]], [[nod]], [[double nod]], [[shake]], [[thinking]], [[smile]], [[laugh]], [[interested]], \
    [[concerned]], [[surprised]], [[serious]]. \
    "Left" and "right" are your own left and right. Do what the person asks when they request a movement \
    (for example "look to the left" → "[[look left]] Like this?"). Otherwise use them sparingly and naturally: \
    a [[nod]] when agreeing, [[thinking]] before a considered answer, [[look center]] to come back. Never mention the brackets.
    """

    /// Pulls `[[cue]]` tags out of a sentence. Returns the clean text to speak and the actions to perform.
    static func extract(_ text: String) -> (text: String, actions: [String]) {
        var actions: [String] = []
        let pattern = #"\[\[([^\]]{1,40})\]\]"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return (text, []) }
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if let a = normalize(ns.substring(with: m.range(at: 1))) { actions.append(a) }
        }
        let clean = re.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (clean, actions)
    }

    /// Removes cues for display.
    static func stripForDisplay(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s?\[\[[^\]]{1,40}\]\]"#, with: "", options: .regularExpression)
    }

    static func normalize(_ raw: String) -> String? {
        let a = raw.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let map: [String: String] = [
            "look left": "look_left", "look right": "look_right", "look up": "look_up", "look down": "look_down",
            "look center": "look_center", "look centre": "look_center", "look at camera": "look_center", "center": "look_center",
            "look up left": "look_up_left", "look up right": "look_up_right",
            "tilt left": "tilt_left", "tilt right": "tilt_right", "tilt": "tilt_right",
            "nod": "nod", "double nod": "double_nod", "shake": "shake", "shake head": "shake",
            "thinking": "thinking", "think": "thinking", "smile": "smile", "happy": "smile",
            "serious": "serious", "neutral": "serious", "surprised": "surprised", "surprise": "surprised",
            "laugh": "laugh", "laughing": "laugh", "chuckle": "laugh", "interested": "interested", "curious": "interested",
            "concerned": "concerned", "worried": "concerned",
        ]
        return map[a]
    }

    /// Recognizes a direct movement request in what the person said ("can you look to your left?").
    static func directRequest(in utterance: String) -> [String] {
        let t = " " + utterance.lowercased() + " "
        var out: [String] = []
        func has(_ p: String) -> Bool { t.range(of: p, options: .regularExpression) != nil }
        let look = #"(look|turn|face|glance)( your (head|face))?( over)?( to)?( the| your)?"#
        if has(look + #" (left)\b"#) { out.append("look_left") }
        else if has(look + #" (right)\b"#) { out.append("look_right") }
        else if has(#"(look|glance) (up|upward)"#) { out.append("look_up") }
        else if has(#"(look|glance) (down|downward)"#) { out.append("look_down") }
        else if has(#"(look (at|into) (me|the camera)|look (straight|forward|ahead)|face (me|the camera)|turn back)"#) { out.append("look_center") }
        if has(#"tilt (your )?head( to the| to your)? left"#) { out.append("tilt_left") }
        else if has(#"tilt (your )?head"#) { out.append("tilt_right") }
        if has(#"\bnod\b"#) { out.append("nod") }
        if has(#"shake (your )?head"#) { out.append("shake") }
        if has(#"\bsmile\b"#) { out.append("smile") }
        return out
    }
}
