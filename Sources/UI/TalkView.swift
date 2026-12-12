import SwiftUI

struct TalkView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var talk: TalkSession
    @EnvironmentObject var pipeline: SpeechPipeline
    @EnvironmentObject var listener: SpeechListener
    @State private var input = ""
    @FocusState private var focused: Bool

    var body: some View {
        HSplitView {
            VStack(spacing: 12) {
                AvatarPreview(engine: app.avatar)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(alignment: .bottomLeading) {
                        if pipeline.isSpeaking { StatusPill(text: "Speaking", color: .teal).padding(10) }
                        else if talk.thinking { StatusPill(text: talk.activity.isEmpty ? "Thinking…" : talk.activity, color: .orange).padding(10) }
                    }
                HStack(spacing: 10) {
                    Button {
                        talk.toggleHandsFree()
                    } label: {
                        Label(talk.handsFree ? "Listening" : "Talk hands-free", systemImage: talk.handsFree ? "mic.fill" : "mic")
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(talk.handsFree ? .red : .accentColor)
                    .controlSize(.large)

                    Button { talk.stopSpeaking() } label: { Label("Stop", systemImage: "stop.fill") }
                        .controlSize(.large)
                        .disabled(!pipeline.isSpeaking && !talk.thinking)

                    Toggle("Speak replies", isOn: $talk.speakReplies).toggleStyle(.switch)
                    Spacer()
                }
                if talk.handsFree {
                    Text(listener.partial.isEmpty ? (listener.muted ? "…" : "Go ahead, I'm listening.") : listener.partial)
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(2)
                }
                if let err = listener.lastError ?? app.voice.lastError {
                    Text(err).font(.caption).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            .padding()
            .frame(minWidth: 420, idealWidth: 560)

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if talk.messages.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Ask me anything about your business and code.").font(.headline)
                                    Text("I read your linked folders and repos, and use connected tools like Jira and GitHub. Try: “How does the booking flow work end to end?” or “What's blocking the current sprint?”")
                                        .foregroundStyle(.secondary)
                                }.padding()
                            }
                            ForEach(talk.messages) { m in MessageBubble(message: m).id(m.id) }
                        }
                        .padding()
                    }
                    .onChange(of: talk.messages) { _, msgs in if let last = msgs.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                Divider()
                HStack(alignment: .bottom) {
                    TextField("Message your avatar…", text: $input, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...6)
                        .focused($focused)
                        .onSubmit(send)
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                    Menu {
                        Button("New conversation") { talk.restart() }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).frame(width: 28)
                }
                .padding(12)
            }
            .frame(minWidth: 380)
        }
        .onAppear { focused = true }
    }

    private func send() {
        talk.send(input)
        input = ""
    }
}

struct MessageBubble: View {
    let message: ChatMessage
    var body: some View {
        switch message.role {
        case .system:
            Text(message.text).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(message.text).textSelection(.enabled).padding(10)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
            }
        case .avatar:
            HStack {
                let shown = BodyLanguage.stripForDisplay(message.text)
                Text(shown.isEmpty ? "…" : (try? AttributedString(markdown: shown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(shown))
                    .textSelection(.enabled).padding(10)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                Spacer(minLength: 40)
            }
        }
    }
}
