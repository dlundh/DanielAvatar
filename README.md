# DanielAvatar

A macOS app (SwiftUI, macOS 26+) that gives you an **AI avatar of yourself**: your face, your voice, and a brain that knows your business and code. You can talk to it directly, by voice or text, or **send it into a Teams, Zoom or Google Meet call as your stand-in**. While it's in the call, you can watch it and steer it.

It's built to cost nothing beyond what you already pay for. The thinking runs through **your own Claude subscription**, via the Claude Code CLI. Everything else runs **on your Mac**: speech recognition, the voice clone, the face animation, Apple's on-device model, and the knowledge index.

## What it does

| | |
|---|---|
| **Talk** | Hands-free voice conversation or text chat with your avatar. Ask how a service works, what's blocking a sprint, or why a decision was made. It reads your linked repos and documents, and uses Jira, GitHub and similar tools. |
| **Face Lab** | You record a 22-second guided webcam session. Every frame is checked for head angle, sharpness, lighting, eyes open and mouth closed. The best still and the best 4–6 s of natural video become your avatar. |
| **Voice Lab** | You record or import about a minute of your voice. It measures pitch, pace, pauses and loudness, picks the cleanest 10–15 s, and clones your voice locally. |
| **Meetings** | It reads every calendar in macOS Calendar plus private ICS feeds, finds Teams, Zoom and Meet links, and joins at start time. It presses *Join* for you, listens to the call, and decides when to speak. |
| **Live Console** | Shows the meeting window, the avatar's outgoing video and a running transcript. From here you can add private notes, *Correct now*, *Say exactly this*, approve replies before they're spoken, or **Take over**, which sends your real camera and mic through. |
| **Knowledge** | You add folders, documents and Git repos. They're indexed on-device (semantic plus keyword search), and Claude can also read them directly. Jira, Confluence, GitHub (read-only, via your `gh` login), Notion and Linear come in as MCP connectors. |
| **Disclosure** | A per-meeting setting. When on, the avatar speaks a short "I'm Daniel's AI assistant" line and shows an *AI stand-in* badge on the video. |

## How it works

```
 meeting app audio ──ScreenCaptureKit──► Speech (on-device STT) ──► Apple Foundation Model: "should I answer?" + quick ack
                                                                          │
 your notes / corrections ──────────────────────────────────────────────► Claude (your `claude` CLI, stream-json)
                                                                          │   reads repos/docs, Jira/GitHub via MCP
                                                                          ▼
                            sentences ──► voice (clone via mlx-audio · Personal Voice · system) ──► BlackHole ──► meeting mic
                                       └► face (built-in Vision puppet · neural talking head) ──► DanielAvatar Camera ──► meeting camera
```

- **Brain:** the app runs `claude -p --input-format stream-json --output-format stream-json` as a long-lived session, so usage counts against your Claude plan. It never touches your credentials. It allows read-only tools only (Read/Grep/Glob, web search and your MCP connectors); editing files and shell commands are blocked.
- **Fast brain:** Apple's on-device Foundation Model makes the split-second calls in meetings (whether to speak, and a short "Good question, let me check" acknowledgement) while Claude works on the real answer.
- **Voice:** [mlx-audio](https://github.com/Blaizzy/mlx-audio), using the MIT-licensed Chatterbox Turbo model, clones your voice from the Voice Lab clip. Apple Personal Voice and the system voices are fallbacks.
- **Face:** the built-in renderer animates your still (jaw, mouth, blinks, head sway) with Vision and Core Image, with no download. The optional neural renderer is [ampixa-talkinghead](https://github.com/Ampixa/talkinghead), Apache-2.0, distilled from Ditto and LivePortrait, which runs in real time with Core ML on Apple silicon. It animates your Face Lab video clip.
- **Camera:** a CoreMediaIO **camera system extension** ("DanielAvatar Camera") with a sink stream the app writes frames into.
- **Microphone:** [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole), free. During a call the app sets it as the system default input and switches it back when the call ends.

## Build

Requirements: an Apple-silicon Mac running macOS 26+, Xcode, `brew install xcodegen`, and the [Claude Code CLI](https://claude.com/claude-code) signed in with your Claude plan.

```bash
./build.sh --install   # full build with the camera extension (needs a paid Apple Developer team), installs to /Applications
./build.sh --local     # quick local build without the camera-extension entitlement; everything else works
```

On first run, go to **Setup** and work through the checklist: microphone and speech, calendars, screen and audio recording, Accessibility, the camera extension, BlackHole, and the optional local AI engine. Then, once in each meeting app, pick **DanielAvatar Camera** as the camera and **Default** as the microphone.

## Notes

- Disclosure is on by default. Your workplace or local law may require telling people they're talking to an AI, or that the call is being transcribed.
- In meetings, the avatar is told never to commit you to deadlines, prices or spending. It says it'll confirm with you instead. You can change these rules under **Persona**.
- Meeting summaries (decisions, action items, anything said on your behalf) are saved to `~/Library/Application Support/DanielAvatar/meetings/`.

MIT License.
