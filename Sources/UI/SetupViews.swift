import SwiftUI

struct SetupView: View {
    @EnvironmentObject var app: AppModel
    @State private var tick = 0

    var body: some View {
        Form {
            Section {
                ForEach(app.checks) { c in
                    HStack(alignment: .top) {
                        Image(systemName: c.ok ? "checkmark.circle.fill" : "circle").foregroundStyle(c.ok ? .green : .orange).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.title).font(.headline)
                            Text(c.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !c.ok, !["fast", "portrait", "voice"].contains(c.id) {
                            Button(fixLabel(c.id)) { Task { await app.fix(c.id); tick += 1 } }
                        }
                    }
                }
            } header: {
                HStack { Text("Checklist"); Spacer(); Button("Re-check") { Task { await app.recheck(); tick += 1 } }.buttonStyle(.borderless) }
            }
            .id(tick)

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("One-time setup in each meeting app").font(.headline)
                    Text("• **Camera:** choose “DanielAvatar Camera” in Teams (Settings › Devices), Zoom (Settings › Video) and Meet (Settings › Video). When the avatar isn't running, that camera shows a dark standby frame, so switch back to your FaceTime camera if you're joining yourself.")
                    Text("• **Microphone:** set the meeting app's microphone to **Default** (or “System default”). DanielAvatar switches the system default to the virtual microphone while the avatar is in a call and switches it back afterwards.")
                    Text("• **Speaker:** leave it on your normal speakers or headphones; the avatar hears the meeting by capturing the app's audio directly.")
                }
                .font(.callout)
            } header: { Text("Meeting apps") }

            Section {
                TextField("Claude CLI path (blank = find automatically)", text: $app.settings.claudePath)
                Picker("Model for talking", selection: $app.settings.chatModel) { modelOptions }
                Picker("Model in meetings", selection: $app.settings.meetingModel) { modelOptions }
                Toggle("Use Apple's on-device model for instant decisions", isOn: $app.settings.useFastBrain)
                Picker("Virtual microphone (the avatar's voice goes here)", selection: $app.settings.virtualMicName) {
                    ForEach(Self.loopbackDevices(current: app.settings.virtualMicName), id: \.self) { Text($0).tag($0) }
                }
                .help("A loopback device the meeting app uses as its microphone, such as BlackHole 2ch. Pick the same device as the microphone in Teams, Zoom or Meet.")
                Stepper("Join \(app.settings.joinLeadSeconds) s before start", value: $app.settings.joinLeadSeconds, in: 0...300, step: 15)
                Toggle("Also play the avatar's voice on this Mac during meetings", isOn: $app.settings.monitorLocally)
                    .help("A copy for you to listen to. If your AirPods are shared with your phone, this can pull them over to the Mac.")
                Text("DanielAvatar runs your own `claude` command (Claude Code), signed in with your Claude plan, so its answers count toward your plan's usage. It never reads or stores your Claude credentials.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Brain & devices") }
        }
        .formStyle(.grouped)
        // Re-check whenever you come back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Only re-test screen recording if you just went to grant it (testing can show a system prompt).
            Task { if app.screenPermissionRequested { await app.recheck() } else { await app.checkClaude() }; tick += 1 }
        }
    }

    @ViewBuilder private var modelOptions: some View {
        Text("Sonnet (fast)").tag("sonnet")
        Text("Opus (deepest)").tag("opus")
        Text("Haiku (fastest)").tag("haiku")
    }

    /// Devices that can both play and record — loopback drivers like BlackHole — listed first; the rest after.
    static func loopbackDevices(current: String) -> [String] {
        let all = AudioDevices.all()
        let loopback = all.filter { $0.inputs > 0 && $0.outputs > 0 }.map(\.name)
        let outputs = all.filter { $0.outputs > 0 && !loopback.contains($0.name) }.map(\.name)
        var names = loopback + outputs
        if !current.isEmpty, !names.contains(current) { names.insert(current, at: 0) }
        return names
    }

    private func fixLabel(_ id: String) -> String {
        switch id {
        case "camera": return "Install camera"
        case "screen": return app.screenPermissionRequested ? "Relaunch" : "Allow"
        case "mic": return "Install BlackHole…"
        case "claude": return "Install Claude Code…"
        case "github": return app.githubUser == nil ? "Connect GitHub…" : "Give the avatar access"
        default: return "Allow"
        }
    }
}

struct PersonaView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var memory: AvatarMemory
    @State private var newMemory = ""
    @State private var newScope: AvatarMemory.Scope = .everywhere

    var body: some View {
        Form {
            Section {
                if memory.entries.isEmpty {
                    Text("Nothing yet. Tell the avatar in Talk (“from now on, keep stand-up updates under a minute”), press Remember in the Live Console, or add a line here.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(memory.entries) { e in
                    HStack(alignment: .firstTextBaseline) {
                        Text(e.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        Picker("", selection: Binding(get: { e.scope }, set: { var c = e; c.scope = $0; memory.update(c) })) {
                            ForEach(AvatarMemory.Scope.allCases) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().frame(width: 130)
                        Button(role: .destructive) { memory.remove(e.id) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Forget this")
                    }
                }
                HStack {
                    TextField("Something to remember, e.g. “Always open pull requests as drafts”", text: $newMemory)
                        .onSubmit(addMemory)
                    Picker("", selection: $newScope) { ForEach(AvatarMemory.Scope.allCases) { Text($0.label).tag($0) } }
                        .labelsHidden().frame(width: 130)
                    Button("Add", action: addMemory).disabled(newMemory.trimmingCharacters(in: .whitespaces).count < 4)
                }
                Text("Your standing directions and feedback. The avatar follows them when it talks with you (Everywhere), in meetings, and in work it does with Claude Code (Work) — including sessions you pick up in Claude desktop. Only you add to this; nothing said by others in a meeting is saved here.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("What the avatar remembers") }

            Section {
                TextField("Your name", text: $app.settings.ownerName)
                TextField("Role", text: $app.settings.ownerRole)
                TextField("How you speak", text: $app.settings.speakingStyle, axis: .vertical).lineLimit(2...4)
            } header: { Text("Who the avatar is") }
            Section {
                TextEditor(text: $app.settings.standInRules).font(.callout).frame(minHeight: 110)
                    .scrollContentBackground(.hidden).padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.45)))
                Picker("Speak up", selection: $app.settings.respondPolicy) {
                    ForEach(AppSettings.RespondPolicy.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Keep the meeting mic muted except while the avatar is speaking", isOn: $app.settings.muteWhenNotSpeaking)
                Toggle("Stand-ups: give my update when the shared board shows my tickets", isOn: $app.settings.standupMode)
            } header: { Text("Rules in meetings") }
            Section {
                TextField("Other names people use for you", text: $app.settings.ownerAliases, prompt: Text("e.g. Alex Kim, Kim, AK"))
                TextField("Colleagues with your first name", text: $app.settings.sameFirstNameColleagues, prompt: Text("e.g. Daniel Smith"))
                Toggle("In a call with just one other person, reply without waiting for my name", isOn: $app.settings.replyFreelyOneOnOne)
                Toggle("Say hello after joining (when the AI disclosure isn't said)", isOn: $app.settings.greetOnJoin)
                Text("A full name or alias always counts as you. When someone shares your first name, a bare “\(app.settings.ownerFirstName)” isn't enough: the avatar also looks at the shared screen (whose tickets the board shows, whose name is on it) and stays quiet when it isn't clearly you, so you can answer from the console.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("How people address you") }
            Section {
                TextField("What it says when it joins", text: $app.settings.disclosureLine, axis: .vertical).lineLimit(2...3)
                Text("Spoken once when disclosure is on for that meeting, along with an “AI stand-in” badge on the video. Many workplaces and some laws require telling people they're talking to an AI or being transcribed; keep it on unless you're sure it isn't needed.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Disclosure") }
        }
        .formStyle(.grouped)
    }

    private func addMemory() {
        if memory.add(newMemory, scope: newScope, source: "you") != nil { newMemory = "" }
    }
}
