import SwiftUI

struct TalkView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var talk: TalkSession
    @EnvironmentObject var pipeline: SpeechPipeline
    @EnvironmentObject var listener: SpeechListener
    @State private var input = ""
    @FocusState private var focused: Bool
    @AppStorage("talkChatHeight") private var chatHeight: Double = 240
    @State private var dragStart: Double?
    @AppStorage("showResources") private var showResources = false

    var body: some View {
        GeometryReader { page in
        let videoWidth = page.size.width - 32
        let videoHeight = max(180, min(videoWidth * 9 / 16, page.size.height - chatHeight - 130))
        VStack(spacing: 0) {
            // The avatar across the full width; the chat sits below and can be resized by its handle.
            VStack(spacing: 10) {
                AvatarPreview(engine: app.avatar, fill: true)
                    .frame(width: videoWidth, height: videoHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        if app.avatarWaking {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Waking up your avatar…").font(.callout.weight(.medium))
                            }
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                        }
                    }
                    .animation(.easeInOut(duration: 0.4), value: app.avatarWaking)
                    .overlay(alignment: .bottomLeading) {
                        if pipeline.isSpeaking { StatusPill(text: "Speaking", color: .teal).padding(10) }
                        else if talk.thinking { StatusPill(text: talk.activity.isEmpty ? "Thinking…" : talk.activity, color: .orange).padding(10) }
                    }
                    .overlay(alignment: .topLeading) { LevelChip(progress: app.progress).padding(10) }
                    .overlay(alignment: .topTrailing) {
                        if showResources { ResourcesOverlay().padding(10) }
                    }
                    .overlay(alignment: .top) {
                        if let e = app.levelUp {
                            LevelUpBanner(event: e) { withAnimation { app.levelUp = nil } }
                                .padding(.top, 48)
                                .task(id: e.id) {
                                    try? await Task.sleep(for: .seconds(12))
                                    if app.levelUp?.id == e.id { withAnimation { app.levelUp = nil } }
                                }
                        }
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
                    PerformanceButton(show: $showResources)
                    if talk.handsFree {
                        Text(listener.partial.isEmpty ? (listener.muted ? "…" : "Go ahead, I'm listening.") : listener.partial)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if let err = listener.lastError ?? app.voice.lastError {
                        Text(err).font(.caption).foregroundStyle(.orange).lineLimit(1)
                    }
                }
            }
            .padding([.horizontal, .top])
            .padding(.bottom, 8)

            // Drag handle between the video and the chat.
            ZStack {
                Divider()
                Capsule().fill(.tertiary).frame(width: 40, height: 5)
            }
            .frame(height: 12)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    if dragStart == nil { dragStart = chatHeight }
                    chatHeight = min(600, max(120, (dragStart ?? chatHeight) - g.translation.height))
                }
                .onEnded { _ in dragStart = nil })

            // Conversation below.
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
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    }
                    .onChange(of: talk.messages) { _, msgs in if let last = msgs.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                Divider()
                HStack(alignment: .bottom) {
                    TextField("Message your avatar…", text: $input, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        .focused($focused)
                        .onSubmit(send)
                        .inputBox(focused: focused)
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
            .frame(minHeight: 100, maxHeight: .infinity)
        }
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
