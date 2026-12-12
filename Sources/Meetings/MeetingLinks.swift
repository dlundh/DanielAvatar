import Foundation

enum MeetingPlatform: String, Codable, CaseIterable {
    case teams, zoom, meet

    var label: String {
        switch self {
        case .teams: return "Microsoft Teams"
        case .zoom: return "Zoom"
        case .meet: return "Google Meet"
        }
    }

    /// Apps whose audio and window the avatar captures for this platform.
    var bundleIDs: [String] {
        switch self {
        case .teams: return ["com.microsoft.teams2", "com.microsoft.teams"]
        case .zoom: return ["us.zoom.xos"]
        case .meet: return ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser"]
        }
    }

    /// Button titles the joiner presses on the pre-join screen.
    var joinButtonTitles: [String] {
        switch self {
        case .teams: return ["Join now", "Join"]
        case .zoom: return ["Join", "Join with Computer Audio", "Join Audio"]
        case .meet: return ["Join now", "Ask to join", "Switch here"]
        }
    }
}

struct MeetingLink: Equatable, Codable {
    let platform: MeetingPlatform
    let url: URL

    /// The link to open so the platform's own app takes over (Teams/Zoom desktop clients).
    var launchURL: URL {
        switch platform {
        case .teams:
            let s = url.absoluteString
                .replacingOccurrences(of: "https://teams.microsoft.com", with: "msteams:")
                .replacingOccurrences(of: "https://teams.live.com", with: "msteams:")
            return URL(string: s) ?? url
        case .zoom:
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let parts = url.path.split(separator: "/")
            if let idx = parts.firstIndex(where: { $0 == "j" || $0 == "w" }), idx + 1 < parts.count {
                var z = URLComponents(string: "zoommtg://zoom.us/join")!
                var items = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: String(parts[idx + 1]))]
                if let pwd = comps?.queryItems?.first(where: { $0.name == "pwd" })?.value { items.append(URLQueryItem(name: "pwd", value: pwd)) }
                z.queryItems = items
                return z.url ?? url
            }
            return url
        case .meet:
            return url
        }
    }

    private static let patterns: [(MeetingPlatform, String)] = [
        (.teams, #"https://teams\.(microsoft|live)\.com/(l/meetup-join|meet)/[^\s"<>]+"#),
        (.zoom, #"https://[\w.-]*zoom\.us/(j|w|my)/[^\s"<>]+"#),
        (.meet, #"https://meet\.google\.com/[a-z]{3,4}-[a-z]{3,4}-[a-z]{3,4}[^\s"<>]*"#),
    ]

    /// Finds the first video-meeting link in any of the given texts.
    static func find(in texts: [String?]) -> MeetingLink? {
        for text in texts.compactMap({ $0 }) {
            for (platform, pattern) in patterns {
                if let r = text.range(of: pattern, options: .regularExpression) {
                    var s = String(text[r])
                    while let last = s.last, ".,);>]".contains(last) { s.removeLast() }
                    if let url = URL(string: s) { return MeetingLink(platform: platform, url: url) }
                }
            }
        }
        return nil
    }
}
