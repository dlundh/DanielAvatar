import Foundation

/// Everything the user configures, saved as JSON in Application Support.
struct AppSettings: Codable, Equatable {
    // Identity / persona
    var ownerName = "Daniel"
    var ownerRole = "Senior software engineer and entrepreneur"
    var speakingStyle = "Friendly, direct and concise. Speaks in short spoken sentences, not lists."
    var standInRules = """
    You are standing in for the owner in a live conversation. Never agree to deadlines, prices, contracts, hiring, or spending on the owner's behalf — say you'll confirm with them. \
    If you don't know something, say so and offer to follow up. Don't invent facts about the code base or the business; look them up in the knowledge sources first.
    """

    // Brain
    var claudePath = ""
    var chatModel = "sonnet"
    var meetingModel = "sonnet"
    var useFastBrain = true

    // Voice
    enum VoiceEngine: String, Codable, CaseIterable, Identifiable { case cloned, personal, system; var id: String { rawValue } }
    var voiceEngine: VoiceEngine = .system
    var systemVoiceID = ""
    var speechRate: Double = 0.5            // AVSpeechUtterance rate (0...1)
    var cloneModel = "mlx-community/chatterbox-turbo-8bit"
    var cloneSpeed: Double = 1.0
    var voiceProfile: VoiceProfile?

    // Avatar
    enum RendererKind: String, Codable, CaseIterable, Identifiable { case puppet, neural; var id: String { rawValue } }
    var renderer: RendererKind = .puppet
    var portraitPath = ""
    var portraitVideoPath = ""             // best clip from the Face Lab (neural avatar source)
    var background = "blur"                 // blur | studio | none

    // Meetings
    var autoJoinByDefault = false
    var discloseByDefault = true
    var disclosureLine = "Hi everyone, this is Daniel's AI assistant joining on his behalf. Daniel is following along and can step in."
    var respondPolicy: RespondPolicy = .smart
    /// Meetings whose title or invite contains this word are joined automatically (e.g. "avatar").
    var autoJoinKeyword = "avatar"
    /// Work asked for in meetings starts right away (on a new local branch, never pushed); off (default) = you approve each one.
    var startTasksAutomatically = false
    /// When someone in a meeting asks to see the work: share the task's work view right away (on), or ask you first (off, default).
    var autoApproveWorkShare = false
    var monitorLocally = true
    var joinLeadSeconds = 45
    var icsFeeds: [String] = []
    /// Meetings added by their join link and time (when the meeting's calendar isn't on this Mac).
    var scheduledLinks: [ScheduledLink] = []
    /// Also list meeting invitations found in Apple Mail (texts with a join link and a time, e.g. personal Teams invites).
    var findInvitesInMail = false
    /// In a call with just one other person, reply without waiting for your name.
    var replyFreelyOneOnOne = true
    /// Say a short hello after joining (when the AI disclosure line isn't being said instead).
    var greetOnJoin = true
    /// In a meeting you joined yourself: choosing DanielAvatar Camera brings the avatar in; your own camera takes it out.
    var autoTakeOverMeetings = true
    /// With the meeting app's microphone set to the virtual mic: your real voice goes through it while you're on your
    /// own camera, the avatar's voice while DanielAvatar Camera is chosen. One switch: the camera.
    var voiceFollowsCamera = true
    /// Teams calls from these people (names or emails, comma-separated) are answered with the avatar.
    var answerCalls = false
    var answerCallsFrom = ""
    /// The Teams account the avatar uses on this Mac (as shown in Teams' window titles). Blank = any meeting window.
    var avatarTeamsAccount = ""
    enum RespondPolicy: String, Codable, CaseIterable, Identifiable {
        case addressed, smart, questions, conversational
        var id: String { rawValue }
        var label: String {
            switch self {
            case .addressed: return "Only when addressed by name"
            case .smart: return "When addressed, or to answer an open question it knows (recommended)"
            case .questions: return "When addressed or asked a question"
            case .conversational: return "Like a normal participant"
            }
        }
    }

    /// Other ways people refer to the owner that are unambiguous ("Alex Kim", "Kim", "AK"), comma-separated.
    var ownerAliases = ""
    /// Colleagues who share the owner's first name ("Daniel Smith"), comma-separated. Then a bare first name
    /// isn't enough to answer: the avatar waits for a clearer cue (full name, the shared board, the context).
    var sameFirstNameColleagues = ""
    /// Keep the meeting mic muted except while the avatar is actually speaking.
    var muteWhenNotSpeaking = true
    /// In stand-ups, give an update when the shared board turns to your tickets.
    var standupMode = true

    // Devices
    var virtualMicName = "BlackHole 2ch"

    // Knowledge
    var allowWebSearch = true
    var enabledMCPServers: [String] = []

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: Paths.settingsFile) else { return AppSettings() }
        if let s = try? JSONDecoder().decode(AppSettings.self, from: data) { return s }
        // Settings saved by an older version lack newer keys: keep everything saved, add defaults for the rest.
        guard let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaultsData = try? JSONEncoder().encode(AppSettings()),
              var merged = (try? JSONSerialization.jsonObject(with: defaultsData)) as? [String: Any] else { return AppSettings() }
        for (k, v) in saved { merged[k] = v }
        guard let mergedData = try? JSONSerialization.data(withJSONObject: merged),
              let s = try? JSONDecoder().decode(AppSettings.self, from: mergedData) else { return AppSettings() }
        return s
    }

    /// Unambiguous names for the owner: full name plus aliases.
    var ownerFullNames: [String] {
        var names = ownerAliases.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if ownerName.contains(" ") {
            names.insert(ownerName, at: 0)
            // "Daniel L" (how people tell two Daniels apart).
            let parts = ownerName.split(separator: " ")
            if let last = parts.last?.first, parts.count >= 2 { names.append("\(parts[0]) \(last)") }
        }
        return names
    }
    var ownerFirstName: String { ownerName.split(separator: " ").first.map(String.init) ?? ownerName }
    var colleaguesWithMyName: [String] {
        sameFirstNameColleagues.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: Paths.settingsFile, options: .atomic) }
    }
}

/// What the Voice Lab learned from the owner's recording.
struct VoiceProfile: Codable, Equatable {
    var sampleFile: String          // full recording
    var referenceFile: String       // best 8–15 s clip, used for cloning
    var referenceText: String       // transcript of the reference clip
    var medianPitchHz: Double
    var pitchRangeSemitones: Double
    var wordsPerMinute: Double
    var pauseRatio: Double          // share of the recording that is silence
    var loudnessDB: Double
    var analyzedAt: Date

    var pitchDescription: String {
        switch medianPitchHz {
        case ..<110: return "low"
        case ..<165: return "medium-low"
        case ..<210: return "medium"
        default: return "high"
        }
    }

    var paceDescription: String {
        switch wordsPerMinute {
        case ..<120: return "unhurried"
        case ..<160: return "conversational"
        case ..<190: return "brisk"
        default: return "fast"
        }
    }

    /// Maps the owner's natural pace to AVSpeechUtterance's rate scale (0.5 ≈ 160–170 wpm).
    var suggestedSystemRate: Double { min(0.62, max(0.38, 0.5 * wordsPerMinute / 165)) }
    var suggestedCloneSpeed: Double { min(1.4, max(0.9, wordsPerMinute / 150)) }
}

/// A meeting the owner scheduled by pasting its link (e.g. a Teams invite on an account macOS Calendar doesn't have).
struct ScheduledLink: Codable, Equatable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var link: String
    var start: Date
    var minutes: Int = 30
}
