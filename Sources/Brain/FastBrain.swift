import Foundation
import FoundationModels

@Generable
struct TurnDecision {
    @Guide(description: "true if the assistant should speak now; false if people are talking among themselves or the remark doesn't call for a reply")
    var shouldRespond: Bool

    @Guide(description: "If shouldRespond is true: a very short, natural spoken acknowledgement of 2 to 6 words to say right away while preparing the full answer, such as 'Good question.' or 'Sure, let me check.' Otherwise empty.")
    var acknowledgement: String
}

/// Apple's on-device model: free, instant, private. Used for split-second decisions in meetings
/// (should the avatar speak? what quick acknowledgement covers the wait?) so Claude only gets the real questions.
enum FastBrain {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static var availabilityDescription: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "Ready"
        case .unavailable(let reason): return "Unavailable (\(reason))"
        @unknown default: return "Unavailable"
        }
    }

    static func decide(owner: String, policy: AppSettings.RespondPolicy, recent: String, latest: String) async -> TurnDecision? {
        guard isAvailable else { return nil }
        let rule: String
        switch policy {
        case .addressed: rule = "Respond only if the latest remark is addressed to \(owner) (by name or clearly directed at them)."
        case .smart: rule = "Respond if the latest remark is addressed to \(owner), or is an open question to the whole group that nobody else has answered."
        case .questions: rule = "Respond if the latest remark is addressed to \(owner) or asks a question the group expects \(owner) to answer."
        case .conversational: rule = "Respond when a normal engaged participant would; stay quiet during side conversations."
        }
        let session = LanguageModelSession(instructions: """
        You decide when an AI stand-in for \(owner) should speak in a live meeting. \(rule) \
        Never respond to remarks the stand-in itself made.
        """)
        let prompt = "Recent conversation:\n\(recent.suffix(1500))\n\nLatest remark:\n\(latest)"
        do { return try await session.respond(to: prompt, generating: TurnDecision.self).content } catch { return nil }
    }

    /// Fallback when the on-device model isn't available.
    static func heuristic(owner: String, policy: AppSettings.RespondPolicy, latest: String) -> Bool {
        let lower = latest.lowercased()
        let named = owner.split(separator: " ").contains { lower.contains($0.lowercased()) }
        switch policy {
        case .addressed: return named
        case .smart: return named || latest.contains("?")
        case .questions: return named || latest.contains("?")
        case .conversational: return named || latest.contains("?") || latest.split(separator: " ").count > 25
        }
    }

    static func quickSummary(_ text: String, instruction: String) async -> String? {
        guard isAvailable else { return nil }
        let session = LanguageModelSession(instructions: instruction)
        return try? await session.respond(to: String(text.suffix(8000))).content
    }
}
