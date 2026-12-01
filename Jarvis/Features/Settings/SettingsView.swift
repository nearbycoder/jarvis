import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var confirmDeleteReverb = false

    var body: some View {
        @Bindable var app = app
        @Bindable var speech = app.speech
        Form {
            Section {
                NavigationLink {
                    AccountView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: app.auth.isSignedIn ? "person.crop.circle.fill.badge.checkmark" : "person.crop.circle.badge.plus")
                            .font(.title)
                            .foregroundStyle(app.auth.isSignedIn ? .green : .accentColor)
                        VStack(alignment: .leading) {
                            Text(app.auth.isSignedIn ? (app.auth.account?.email ?? "Signed in") : "Sign in with ChatGPT")
                                .font(.headline)
                            Text(app.auth.account?.planLabel ?? "Use your ChatGPT subscription")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Account")
            }

            Section {
                Picker("Default model", selection: $app.defaultModelId) {
                    Text("Automatic").tag("")
                    ForEach(app.availableModels) { Text($0.name).tag($0.id) }
                }
                LabeledContent("Agent harness") {
                    switch app.piStatus {
                    case .running: Label("Pi · running", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .starting: Label("Pi · starting", systemImage: "hourglass")
                    case .stopped: Label("Pi · idle", systemImage: "pause.circle")
                    case .failed: Label("Pi · error", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                if case .failed(let message) = app.piStatus {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    Button("Restart Harness", systemImage: "arrow.clockwise") { Task { try? await app.ensurePi() } }
                }
            } header: {
                Text("AI")
            } footer: {
                Text("Requests go through the Pi agent harness to ChatGPT. Assistants can override the model.")
            }

            Section {
                Picker("Talk mode", selection: $app.talkMode) {
                    ForEach(TalkMode.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                Toggle("Listen for follow-ups", isOn: $app.followUpWindow)
                    .disabled(app.talkMode != .tap)
                Toggle("Speak replies", isOn: $app.speakResponses)
                Toggle("Listen while replying", isOn: $app.bargeIn)
                    .disabled(!app.speakResponses || app.talkMode == .pushToTalk)
                Toggle("Queue requests instead of interrupting", isOn: $app.queueTalkOver)
                    .disabled(!app.speakResponses)
                Toggle("Run heavy tasks in background", isOn: $app.backgroundProcessing)
                Toggle("Show response timing", isOn: $app.showTiming)
                VStack(alignment: .leading) {
                    LabeledContent("End of speech after", value: "\(app.silenceTimeout.formatted(.number.precision(.fractionLength(1)))) s")
                    Slider(value: $app.silenceTimeout, in: 0.6...3, step: 0.1)
                }
                Picker("Spoken language", selection: Binding(get: { speech.language ?? "auto" },
                                                             set: { speech.language = $0 == "auto" ? nil : $0 })) {
                    Text("Detect automatically").tag("auto")
                    ForEach(VoiceLanguage.allCases) { Text("\($0.flag) \($0.name)").tag($0.rawValue) }
                }
            } header: {
                Text("Conversation")
            } footer: {
                Text("Tap to talk listens until you stop speaking. Hands-free keeps the conversation going until you stop it. Push to talk listens only while you hold the orb (or the space bar) and sends when you let go; holding it over a reply pauses the reply while you talk. The mic button next to the message field mutes the microphone: replies keep playing and nothing it hears can interrupt them. “Listen for follow-ups” leaves the mic open for a few seconds after each spoken reply. Talking over a reply pauses it; if Jarvis decides it was background noise or its own voice, the reply continues. With queueing on, a new request waits until the current reply finishes — say “stop” or tap the orb to cut it off. With background tasks on, building apps, writing documents and deep research run in parallel workers so you can keep talking and Jarvis reports back when they're ready. Response timing shows how long transcription, the model and the voice took.")
            }

            Section {
                Picker("Whisper model", selection: $speech.selectedVariant) {
                    ForEach(WhisperModelOption.all) { option in
                        Text("\(option.title) · \(option.approxSizeMB) MB").tag(option.id)
                    }
                }
                whisperStatus
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Reverb TTS") {
                        Text(app.voices.isReverbActive ? "Installed" : "Not installed")
                            .foregroundStyle(app.voices.isReverbActive ? .green : .secondary)
                    }
                    ReverbModelControls()
                }
                if app.voices.isReverbActive {
                    Button("Delete Reverb Models", systemImage: "trash", role: .destructive) { confirmDeleteReverb = true }
                }
            } header: {
                Text("On-device models")
            } footer: {
                Text("Speech recognition (Whisper) and speech generation (Reverb) run entirely on this device. Models download from Hugging Face once.")
            }
            .confirmationDialog("Delete Reverb models?", isPresented: $confirmDeleteReverb) {
                Button("Delete", role: .destructive) {
                    app.activeConversation?.stopEverything()
                    Task { await app.voices.deleteModels() }
                }
            }

            Section("Extensions") {
                NavigationLink {
                    SchedulesView()
                } label: {
                    Label("Scheduled Tasks", systemImage: "calendar.badge.clock")
                }
                NavigationLink {
                    MCPServersView()
                } label: {
                    Label("MCP Servers", systemImage: "puzzlepiece.extension")
                }
                NavigationLink {
                    SkillsLibraryView()
                } label: {
                    Label("Skills", systemImage: "wand.and.stars")
                }
            }

            Section("About") {
                NavigationLink {
                    AboutView()
                } label: {
                    Label("About & Licenses", systemImage: "info.circle")
                }
            }
        }
        .navigationTitle("Settings")
    }

    @ViewBuilder
    private var whisperStatus: some View {
        switch app.speech.modelState {
        case .notInstalled:
            Button("Download", systemImage: "arrow.down.circle.fill") { Task { await app.speech.prepare() } }
        case .downloading(let fraction):
            DownloadProgressView(title: "Downloading Whisper…", fraction: fraction)
        case .loading:
            DownloadProgressView(title: "Loading Whisper…", fraction: nil)
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message):
            VStack(alignment: .leading) {
                Text(message).font(.footnote).foregroundStyle(.orange)
                Button("Retry", systemImage: "arrow.clockwise") { Task { await app.speech.prepare() } }
            }
        }
    }
}

struct AboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles").font(.system(size: 40)).foregroundStyle(.tint)
                    Text("Jarvis").font(.title.bold())
                    Text("A private, voice-first assistant. Speech in and out never leaves your device.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical)
            }
            Section("Built with") {
                credit("Pi agent harness", "earendil-works/pi · pi-ai, pi-agent-core, pi-mcp", "MIT")
                credit("WhisperKit", "argmaxinc/argmax-oss-swift — on-device speech recognition", "MIT")
                credit("OpenAI Whisper", "Speech recognition models", "MIT")
                credit("Reverb-TTS", "software-mansion/Reverb-TTS — code Apache 2.0", "Weights CC BY-NC 4.0")
                credit("Higgs Audio v2 tokenizer", "Audio codec used by Reverb (boson-ai)", "Boson Higgs Audio v2 license")
                credit("ExecuTorch", "pytorch/executorch on-device runtime", "BSD")
            }
            Section {
                Text("Reverb-TTS model weights are licensed CC BY-NC 4.0 (non-commercial use with attribution). The Higgs Audio v2 codec has its own license. ChatGPT access uses your personal subscription; use it in line with OpenAI's terms.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("About")
    }

    private func credit(_ name: String, _ detail: String, _ license: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.body.weight(.medium))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            Text(license).font(.caption2).foregroundStyle(.tertiary)
        }
    }
}
