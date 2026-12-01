@preconcurrency import AVFoundation
import ReverbKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct VoiceCloneView: View {
    enum Source: String, Identifiable { case record, file; var id: String { rawValue } }

    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let source: Source

    @State private var recorder = VoiceRecorder()
    @State private var showImporter = false
    @State private var samples: [Float] = []
    @State private var sampleRate: Double = 24_000
    @State private var envelope: [Float] = []
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double = 10
    @State private var transcript = ""
    @State private var isTranscribing = false
    @State private var language: VoiceLanguage = .en
    @State private var name = ""
    @State private var isCloning = false
    @State private var error: String?
    @State private var recordingRequest: Task<Void, Never>?
    @State private var player: AVAudioPlayer?

    private var duration: Double { Double(samples.count) / sampleRate }
    private var clipLength: Double { trimEnd - trimStart }
    private var hasAudio: Bool { !samples.isEmpty }

    var body: some View {
        Form {
            if !hasAudio {
                captureSection
            } else {
                trimSection
                Section {
                    ZStack(alignment: .topTrailing) {
                        TextField("What is said in the clip", text: $transcript, axis: .vertical)
                            .lineLimit(2...6)
                        if isTranscribing { ProgressView().controlSize(.small) }
                    }
                    Button("Transcribe Again", systemImage: "waveform.badge.magnifyingglass") { transcribe() }
                        .disabled(isTranscribing)
                } header: {
                    Text("Transcript")
                } footer: {
                    Text("Transcribed on device with Whisper. It must match the audio exactly — fix any mistakes.")
                }
                Section("Details") {
                    TextField("Voice name", text: $name)
                    Picker("Language", selection: $language) {
                        ForEach(VoiceLanguage.allCases) { Text("\($0.flag) \($0.name)").tag($0) }
                    }
                }
                Section {
                    Button {
                        clone()
                    } label: {
                        HStack {
                            Spacer()
                            if isCloning { ProgressView().padding(.trailing, 6) }
                            Text(cloneButtonTitle).bold().monospacedDigit()
                            Spacer()
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canClone)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } footer: {
                    if !app.voices.isReverbActive {
                        Text("Reverb models are needed to clone voices. Download them from the Voices screen or Settings.")
                    } else if app.voices.encoderState != .ready {
                        Text("The first clone downloads the voice encoder (~\(app.voices.encoderDownloadMB) MB). Everything runs on this device.")
                    }
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("New Voice")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", systemImage: "xmark") { recorder.cancel(); dismiss() }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.audio, .wav, .mp3, .mpeg4Audio, .aiff]) { result in
            switch result {
            case .success(let url): load(url: url, securityScoped: true)
            case .failure(let err): error = err.localizedDescription
            }
        }
        .onAppear {
            if source == .file { showImporter = true }
        }
        .onDisappear {
            recordingRequest?.cancel()
            player?.stop()
            recorder.cancel()
        }
    }

    // MARK: Capture

    private var captureSection: some View {
        Section {
            VStack(spacing: 18) {
                if recorder.isRecording {
                    Text(Duration.seconds(recorder.elapsed), format: .time(pattern: .minuteSecond))
                        .font(.system(.largeTitle, design: .rounded).monospacedDigit())
                    LevelBars(level: recorder.level, tint: .red)
                    Text(recorder.elapsed < 3 ? "Keep talking…" : "Great — stop any time (10 s is ideal)")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "person.wave.2.fill").font(.system(size: 44)).foregroundStyle(.tint)
                    Text("Read a few natural sentences in a quiet room. 5–10 seconds of clear speech gives the best clone.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                HStack(spacing: 12) {
                    Button {
                        if recorder.isRecording {
                            if let url = recorder.stop() { load(url: url, securityScoped: false) }
                        } else {
                            recordingRequest?.cancel()
                            recordingRequest = Task {
                                guard await ConversationController.requestMicrophone() else {
                                    error = SpeechError.microphoneDenied.localizedDescription
                                    return
                                }
                                guard !Task.isCancelled else { return }
                                app.activeConversation?.stopEverything()
                                app.audio.stopPlayback()
                                do { try recorder.start() } catch { self.error = error.localizedDescription }
                            }
                        }
                    } label: {
                        Label(recorder.isRecording ? "Stop" : "Record", systemImage: recorder.isRecording ? "stop.fill" : "record.circle")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.red)
                    if !recorder.isRecording {
                        Button("Import File", systemImage: "square.and.arrow.down") { showImporter = true }
                            .buttonStyle(.glass)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }

    private var trimSection: some View {
        Section {
            WaveformView(envelope: envelope, selection: (trimStart / max(duration, 0.01))...(trimEnd / max(duration, 0.01)))
                .frame(height: 70)
            VStack(alignment: .leading) {
                LabeledContent("Start", value: trimStart, format: .number.precision(.fractionLength(1)))
                Slider(value: $trimStart, in: 0...max(0, duration - 3), step: 0.1)
                    .onChange(of: trimStart) { _, v in
                        if trimEnd - v > 20 { trimEnd = v + 20 }
                        if trimEnd - v < 3 { trimEnd = min(duration, v + 3) }
                    }
                LabeledContent("End", value: trimEnd, format: .number.precision(.fractionLength(1)))
                Slider(value: $trimEnd, in: min(3, duration)...max(min(3, duration), duration), step: 0.1)
                    .onChange(of: trimEnd) { _, v in
                        if v - trimStart > 20 { trimStart = v - 20 }
                        if v - trimStart < 3 { trimStart = max(0, v - 3) }
                    }
            }
            HStack {
                Button("Play Clip", systemImage: "play.fill") { playClip() }
                    .buttonStyle(.glass)
                Spacer()
                Text("\(clipLength, format: .number.precision(.fractionLength(1))) s selected")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(clipLength >= 3 && clipLength <= 20 ? Color.secondary : Color.orange)
            }
            Button("Use Different Audio", systemImage: "arrow.uturn.backward") {
                samples = []; transcript = ""; envelope = []
            }
        } header: {
            Text("Reference clip")
        } footer: {
            Text("Pick 3–20 seconds of one person speaking, without music or echo. Background noise is cloned too.")
        }
    }

    private var cloneButtonTitle: String {
        guard isCloning else { return "Create Voice" }
        if case .downloading(let fraction) = app.voices.encoderState {
            return "Downloading voice encoder… \(Int(fraction * 100))%"
        }
        return "Cloning on device…"
    }

    private var canClone: Bool {
        hasAudio && clipLength >= 3 && clipLength <= 20.05 && !transcript.trimmingCharacters(in: .whitespaces).isEmpty
            && !name.trimmingCharacters(in: .whitespaces).isEmpty && !isCloning && !isTranscribing
    }

    // MARK: Actions

    private func load(url: URL, securityScoped: Bool) {
        error = nil
        let access = securityScoped && url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let (s, rate) = try ReverbAudio.loadMono(url: url)
            guard Double(s.count) / rate >= 3 else {
                error = "That clip is shorter than 3 seconds."
                return
            }
            samples = s
            sampleRate = rate
            envelope = AudioUtils.envelope(s, buckets: 120)
            trimStart = 0
            trimEnd = min(duration, 10)
            if name.isEmpty {
                name = securityScoped ? url.deletingPathExtension().lastPathComponent : "My Voice"
            }
            transcribe()
        } catch {
            self.error = "Couldn't read that audio file: \(error.localizedDescription)"
        }
    }

    private var clip: [Float] {
        let start = Int(trimStart * sampleRate)
        let end = min(samples.count, Int(trimEnd * sampleRate))
        guard start < end else { return [] }
        return Array(samples[start..<end])
    }

    private func transcribe() {
        let clip = clip
        let rate = sampleRate
        isTranscribing = true
        Task {
            defer { isTranscribing = false }
            do {
                let audio16k = AudioUtils.resample(clip, from: rate, to: 16_000)
                let text = try await app.speech.transcribe(audio16k)
                if !text.isEmpty { transcript = text }
            } catch {
                self.error = "Transcription failed: \(error.localizedDescription). You can type the transcript."
            }
        }
    }

    private func playClip() {
        let url = FileManager.default.temporaryDirectory.appending(path: "clip-preview.wav")
        do {
            try AudioUtils.writeWAV(clip, sampleRate: sampleRate, to: url)
            player = try AVAudioPlayer(contentsOf: url)
            app.activeConversation?.stopEverything()
            app.audio.stopPlayback()
            player?.play()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func clone() {
        isCloning = true
        error = nil
        let clip = clip
        let rate = sampleRate
        let name = name.trimmingCharacters(in: .whitespaces)
        let transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = language.rawValue
        Task {
            defer { isCloning = false }
            do {
                let voice = try await app.voices.cloneVoice(name: name, samples: clip, sampleRate: rate,
                                                            transcript: transcript, language: language)
                let profile = VoiceProfile(name: name, language: language, transcript: transcript,
                                           voiceData: try voice.jsonData(), isPreset: false,
                                           durationSeconds: Double(clip.count) / rate)
                let file = "\(profile.id.uuidString).wav"
                try? AudioUtils.writeWAV(clip, sampleRate: rate, to: VoiceService.customVoicesDirectory.appending(path: file))
                profile.referenceAudioFile = file
                context.insert(profile)
                try context.save()
                dismiss()
                await app.previewVoice(VoiceLibraryView.sampleText(for: language, name: nil), voice: voice, language: language)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Peak waveform with a highlighted selection.
struct WaveformView: View {
    var envelope: [Float]
    var selection: ClosedRange<Double>

    var body: some View {
        Canvas { ctx, size in
            guard !envelope.isEmpty else { return }
            let barWidth = size.width / CGFloat(envelope.count)
            for (i, value) in envelope.enumerated() {
                let x = CGFloat(i) * barWidth
                let position = Double(i) / Double(envelope.count)
                let h = max(2, CGFloat(value) * size.height)
                let rect = CGRect(x: x + barWidth * 0.15, y: (size.height - h) / 2, width: barWidth * 0.7, height: h)
                ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth * 0.35),
                         with: .color(selection.contains(position) ? .accentColor : .secondary.opacity(0.35)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Simple file recorder for capturing a reference clip at full quality.
@MainActor
@Observable
final class VoiceRecorder {
    private(set) var isRecording = false
    private(set) var elapsed: Double = 0
    private(set) var level: Float = 0
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private let url = FileManager.default.temporaryDirectory.appending(path: "voice-reference.wav")

    func start() throws {
        try AudioEngineHub.shared.configureSession()
        AudioEngineHub.shared.stopPlayback()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 20) else { throw SpeechError.microphoneDenied }
        self.recorder = recorder
        isRecording = true
        elapsed = 0
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, let recorder = self.recorder else { return }
                recorder.updateMeters()
                self.elapsed = recorder.currentTime
                self.level = max(0, min(1, (recorder.averagePower(forChannel: 0) + 50) / 45))
                if !recorder.isRecording { self.isRecording = false; return }
            }
        }
    }

    func stop() -> URL? {
        timer?.cancel()
        recorder?.stop()
        recorder = nil
        isRecording = false
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func cancel() {
        timer?.cancel()
        recorder?.stop()
        recorder = nil
        isRecording = false
    }
}
