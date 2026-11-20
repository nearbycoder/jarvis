import SwiftData
import SwiftUI

struct VoiceLibraryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Query(sort: \VoiceProfile.createdAt) private var voices: [VoiceProfile]
    @Query private var assistants: [Assistant]
    @State private var cloneSource: VoiceCloneView.Source?
    @State private var previewing: UUID?

    static func sampleText(for language: String, name: String?) -> String {
        let n = name ?? "your assistant"
        switch language {
        case "de": return "Hallo! So klinge ich. Ich bin \(n) und helfe dir gern weiter."
        case "es": return "¡Hola! Así es como sueno. Soy \(n) y estoy aquí para ayudarte."
        case "fr": return "Bonjour ! Voici ma voix. Je suis \(n), et je suis là pour vous aider."
        case "it": return "Ciao! Questa è la mia voce. Sono \(n) e sono qui per aiutarti."
        case "pl": return "Cześć! Tak brzmi mój głos. Jestem \(n) i chętnie ci pomogę."
        case "pt": return "Olá! Esta é a minha voz. Eu sou \(n) e estou aqui para ajudar."
        default: return "Hi there! This is how I sound. I'm \(n), and I'm ready when you are."
        }
    }

    var body: some View {
        List {
            Section { engineCard.listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }

            let custom = voices.filter { !$0.isPreset }
            Section {
                if custom.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Clone any voice from 3–15 seconds of clean speech. Cloning and speech generation run entirely on this device.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        HStack {
                            Button("Record", systemImage: "mic.fill") { cloneSource = .record }
                            Button("Import Audio", systemImage: "square.and.arrow.down") { cloneSource = .file }
                        }
                        .buttonStyle(.glass)
                    }
                    .padding(.vertical, 4)
                }
                ForEach(custom) { voice in row(voice) }
                    .onDelete { offsets in delete(offsets.map { custom[$0] }) }
            } header: {
                Text("My Voices")
            }

            ForEach(VoiceLanguage.allCases) { language in
                let presets = voices.filter { $0.isPreset && $0.language == language.rawValue }
                if !presets.isEmpty {
                    Section("\(language.flag) \(language.name)") {
                        ForEach(presets) { row($0) }
                    }
                }
            }
        }
        .navigationTitle("Voices")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Record a Voice", systemImage: "mic.fill") { cloneSource = .record }
                    Button("Import Audio File", systemImage: "square.and.arrow.down") { cloneSource = .file }
                } label: {
                    Label("New Voice", systemImage: "plus")
                }
            }
        }
        .sheet(item: $cloneSource) { source in
            NavigationStack { VoiceCloneView(source: source) }
        }
    }

    @ViewBuilder
    private var engineCard: some View {
        GlassCard(tint: app.voices.isReverbActive ? .green : .accentColor) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: app.voices.isReverbActive ? "checkmark.seal.fill" : "waveform.circle")
                        .font(.title2)
                        .foregroundStyle(app.voices.isReverbActive ? .green : .accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.voices.isReverbActive ? "Reverb TTS is running on device" : "Using the system voice")
                            .font(.headline)
                        Text(app.voices.isReverbActive
                             ? "Voices below are generated locally with Reverb."
                             : "Download Reverb to hear these voices and clone your own.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                ReverbModelControls()
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ voice: VoiceProfile) -> some View {
        HStack(spacing: 12) {
            Text(voice.flag).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(voice.name).font(.body.weight(.medium))
                let users = assistants.filter { $0.voiceID == voice.id }.map(\.name)
                Text(users.isEmpty ? voice.transcript : "Used by " + users.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                previewing = voice.id
                Task {
                    // Instant: decode the voice's own reference clip; otherwise speak a sample line.
                    let played: Bool
                    if let reverb = voice.reverbVoice { played = await app.voices.playReference(reverb) } else { played = false }
                    if !played {
                        await app.voices.preview(Self.sampleText(for: voice.language, name: nil),
                                                 voice: voice.reverbVoice, language: voice.language)
                    }
                    previewing = nil
                }
            } label: {
                Image(systemName: previewing == voice.id ? "speaker.wave.2.fill" : "play.fill")
                    .symbolEffect(.variableColor.iterative, isActive: previewing == voice.id)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Preview \(voice.name)")
        }
        .contextMenu {
            if !voice.isPreset {
                Button("Delete", systemImage: "trash", role: .destructive) { delete([voice]) }
            }
        }
    }

    private func delete(_ list: [VoiceProfile]) {
        for voice in list {
            if let file = voice.referenceAudioFile {
                try? FileManager.default.removeItem(at: VoiceService.customVoicesDirectory.appending(path: file))
            }
            for assistant in assistants where assistant.voiceID == voice.id { assistant.voiceID = nil }
            context.delete(voice)
        }
        try? context.save()
    }
}

/// Download / status controls for the Reverb models (shared with Settings).
struct ReverbModelControls: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        switch app.voices.modelState {
        case .notInstalled:
            Button("Download Reverb Voices · \(app.voices.speechDownloadMB) MB", systemImage: "arrow.down.circle.fill") { app.voices.download() }
                .buttonStyle(.glassProminent)
        case .downloading(let fraction):
            HStack {
                DownloadProgressView(title: "Downloading Reverb…", fraction: fraction)
                Button("Cancel", systemImage: "xmark.circle.fill") { app.voices.cancelDownload() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        case .loading:
            DownloadProgressView(title: "Loading voice model…", fraction: nil)
        case .ready:
            EmptyView()
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message).font(.footnote).foregroundStyle(.orange)
                Button("Retry", systemImage: "arrow.clockwise") {
                    Task { await app.voices.refreshState(); if app.voices.modelState != .ready { app.voices.download() } }
                }
                .buttonStyle(.glass)
            }
        }
    }
}
