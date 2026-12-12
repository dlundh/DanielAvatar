import Foundation
import SwiftUI

/// Levels and unlocks for the avatar, earned by teaching it more about you.
///
/// Experience comes from the material itself (minutes of listening and talking, expressions, nods, your
/// voice, your face), not from model internals, so progress carries over to future avatar models: they're
/// trained from the same profile.
struct AvatarProgress: Equatable {
    struct Unlock: Identifiable, Equatable {
        let id: String
        let title: String
        let detail: String         // what the avatar can now do
        let hint: String           // how to unlock it
        let icon: String
        let xp: Int
        var unlocked: Bool
    }

    var xp: Int
    var level: Int
    var levelFloor: Int
    var nextLevelAt: Int?
    var unlocks: [Unlock]
    var version: Int

    static let thresholds = [0, 100, 250, 450, 700, 1000, 1400, 1900, 2500, 3200, 4000, 5000]
    static let titles = ["Photo", "Look-alike", "Sound-alike", "Good listener", "Expressive", "Natural",
                         "Convincing", "Familiar", "Uncanny", "Second self", "Digital twin", "Legend"]

    var title: String { Self.titles[min(level - 1, Self.titles.count - 1)] }
    var fractionToNext: Double {
        guard let next = nextLevelAt else { return 1 }
        return Double(xp - levelFloor) / Double(max(1, next - levelFloor))
    }
    var unlockedCount: Int { unlocks.filter(\.unlocked).count }

    @MainActor
    static func compute(app: AppModel) -> AvatarProgress {
        let lib = app.training.library ?? TrainingStudio.Library()
        let done = app.training.sessions.filter { $0.state == "done" && !$0.excluded }
        let hasPortrait = !app.settings.portraitPath.isEmpty
        let faceLab = !app.settings.portraitVideoPath.isEmpty
        let pose = FaceLab.PoseRange.load() != nil
        let voice = app.settings.voiceProfile != nil
        let voiceFromSession = done.contains(where: \.usedForVoice)
        let listenMin = lib.listenSeconds / 60, talkMin = lib.talkSeconds / 60
        let sessionKinds = Set(done.map(\.kind))

        var u: [Unlock] = [
            Unlock(id: "face", title: "Has your face", detail: "Animates from your own photo.", hint: "Choose a photo or record a Face Lab session.",
                   icon: "person.crop.square", xp: 50, unlocked: hasPortrait),
            Unlock(id: "facelab", title: "Best angle", detail: "Uses the best frame of your Face Lab video.", hint: "Record a Face Lab session in Avatar & Voice.",
                   icon: "camera.viewfinder", xp: 40, unlocked: faceLab),
            Unlock(id: "range", title: "Your head range", detail: "Turns and tilts within your own natural range.", hint: "Comes from a Face Lab session.",
                   icon: "arrow.left.and.right.circle", xp: 30, unlocked: pose),
            Unlock(id: "voice", title: "Speaks with your voice", detail: "Talks in your cloned voice.", hint: "Record a voice sample or a Reading session.",
                   icon: "waveform", xp: 100, unlocked: voice),
            Unlock(id: "voice2", title: "Studio voice", detail: "Voice cloned from a session recorded on camera.", hint: "Record a Reading aloud session.",
                   icon: "mic.badge.plus", xp: 40, unlocked: voiceFromSession),
            Unlock(id: "listen", title: "Listens like you", detail: "Your own sway and stillness while others talk.", hint: "Record a Listening session.",
                   icon: "ear", xp: 120, unlocked: listenMin >= 1),
            Unlock(id: "listen5", title: "Never repeats", detail: "5+ minutes of listening motion, so nothing looks looped.", hint: "Record more Listening or import meeting videos of you.",
                   icon: "infinity", xp: 120, unlocked: listenMin >= 5),
            Unlock(id: "expr", title: "Your expressions", detail: "Smiles, laughs and thinks with your own face.", hint: "Record an Expressions session.",
                   icon: "face.smiling", xp: 120, unlocked: lib.expressions.count >= 5),
            Unlock(id: "nods", title: "Your nods", detail: "Acknowledges you with your own nods.", hint: "Nod naturally in a Listening session.",
                   icon: "hand.thumbsup", xp: 60, unlocked: lib.reactions >= 3),
            Unlock(id: "talk", title: "Talks like you", detail: "Your brows and head emphasis while speaking.", hint: "Record a Talking session.",
                   icon: "person.wave.2", xp: 120, unlocked: talkMin >= 1),
            Unlock(id: "talk5", title: "Storyteller", detail: "5+ minutes of your speaking style.", hint: "Record more Talking or Free sessions.",
                   icon: "text.bubble", xp: 120, unlocked: talkMin >= 5),
            Unlock(id: "blink", title: "Your blink", detail: "Blinks at your own rate.", hint: "Comes with about a minute of any recording.",
                   icon: "eye", xp: 30, unlocked: lib.blinksPerMinute != nil),
            Unlock(id: "allround", title: "All-rounder", detail: "Learned from every kind of guided session.", hint: "Record Listening, Talking, Expressions and Reading.",
                   icon: "star.circle", xp: 100, unlocked: [.listening, .talking, .expressions, .reading].allSatisfy(sessionKinds.contains)),
            Unlock(id: "real", title: "In the wild", detail: "Learned from real footage of you.", hint: "Import a meeting recording or record a Free session.",
                   icon: "film.stack", xp: 80, unlocked: sessionKinds.contains(.imported) || sessionKinds.contains(.freestyle)),
            Unlock(id: "veteran", title: "Veteran", detail: "30+ minutes of you.", hint: "Keep adding recordings.",
                   icon: "rosette", xp: 250, unlocked: lib.totalSeconds >= 1800),
        ]
        u.sort { a, b in a.unlocked == b.unlocked ? false : a.unlocked && !b.unlocked }

        // XP: unlocks plus every minute of material (more material always helps).
        var xp = u.filter(\.unlocked).reduce(0) { $0 + $1.xp }
        xp += Int((lib.listenSeconds / 60 * 12).rounded()) + Int((lib.talkSeconds / 60 * 12).rounded())
        xp += lib.expressions.values.reduce(0, +) * 8 + lib.reactions * 4
        xp += Int((max(0, lib.totalSeconds - lib.listenSeconds - lib.talkSeconds) / 60 * 4).rounded())

        let idx = (thresholds.lastIndex(where: { $0 <= xp }) ?? 0)
        return AvatarProgress(xp: xp, level: idx + 1, levelFloor: thresholds[idx],
                              nextLevelAt: idx + 1 < thresholds.count ? thresholds[idx + 1] : nil,
                              unlocks: u, version: UserDefaults.standard.integer(forKey: "avatarVersion"))
    }

    /// The next few things to unlock, cheapest effort first.
    var nextUnlocks: [Unlock] { Array(unlocks.filter { !$0.unlocked }.prefix(3)) }
}

/// What changed when the avatar improved, shown as a celebration.
struct LevelUp: Identifiable, Equatable {
    let id = UUID()
    let level: Int
    let title: String
    let leveledUp: Bool
    let version: Int
    let newAbilities: [String]
}

/// A small level badge for the avatar video.
struct LevelChip: View {
    let progress: AvatarProgress
    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                Circle().stroke(.white.opacity(0.25), lineWidth: 3)
                Circle().trim(from: 0, to: progress.fractionToNext).stroke(.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(progress.level)").font(.caption.weight(.bold)).foregroundStyle(.white)
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 0) {
                Text(progress.title).font(.caption.weight(.semibold))
                Text("v\(max(1, progress.version)) · \(progress.xp) XP").font(.caption2).opacity(0.8)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.black.opacity(0.45), in: Capsule())
    }
}

/// The "your avatar just improved" banner over the video.
struct LevelUpBanner: View {
    let event: LevelUp
    let dismiss: () -> Void
    @State private var appear = false

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: event.leveledUp ? "sparkles" : "arrow.up.circle.fill")
                    .font(.title).foregroundStyle(.yellow)
                    .symbolEffect(.bounce, value: appear)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.leveledUp ? "Level \(event.level) — \(event.title)!" : "Avatar upgraded to v\(event.version)")
                        .font(.title3.weight(.bold))
                    Text("You're now talking to an improved avatar (v\(event.version)).").font(.callout).opacity(0.9)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }.buttonStyle(.plain).opacity(0.8)
            }
            if !event.newAbilities.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(event.newAbilities, id: \.self) { a in
                        Label(a, systemImage: "checkmark.seal.fill").font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .padding(14)
        .frame(maxWidth: 520)
        .background(
            LinearGradient(colors: [.purple.opacity(0.85), .blue.opacity(0.85)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 12)
        .scaleEffect(appear ? 1 : 0.8)
        .opacity(appear ? 1 : 0)
        .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { appear = true } }
    }
}
