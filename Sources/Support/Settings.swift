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
    var respondPolicy: RespondPolicy = .addressed
    var monitorLocally = true
    var joinLeadSeconds = 45
    var icsFeeds: [String] = []
    enum RespondPolicy: String, Codable, CaseIterable, Identifiable {
        case addressed, questions, conversational
        var id: String { rawValue }
        var label: String {
            switch self {
            case .addressed: return "Only when addressed by name"
            case .questions: return "When addressed or asked a question"
            case .conversational: return "Like a normal participant"
            }
        }
    }

    // Devices
    var virtualMicName = "BlackHole 2ch"

    // Knowledge
    var allowWebSearch = true
    var enabledMCPServers: [String] = []

    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: Paths.settingsFile),
              let s = try? JSONDecoder().decode(AppSettings.self, from: data) else { return AppSettings() }
        return s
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
    var suggestedCloneSpeed: Double { min(1.3, max(0.8, wordsPerMinute / 160)) }
}
