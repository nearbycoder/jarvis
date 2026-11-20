import Foundation
import UIKit

/// Whisper checkpoints from `argmaxinc/whisperkit-coreml` offered in Settings.
struct WhisperModelOption: Identifiable, Hashable, Sendable {
    let id: String          // WhisperKit variant / folder name
    let title: String
    let detail: String
    let approxSizeMB: Int

    static let all: [WhisperModelOption] = [
        .init(id: "openai_whisper-tiny", title: "Tiny", detail: "Fastest, lowest accuracy", approxSizeMB: 75),
        .init(id: "openai_whisper-base", title: "Base", detail: "Fast and light — great on iPhone", approxSizeMB: 145),
        .init(id: "openai_whisper-small_216MB", title: "Small", detail: "Better accuracy, quantized", approxSizeMB: 216),
        .init(id: "openai_whisper-large-v3-v20240930_turbo_632MB", title: "Large v3 Turbo", detail: "Best accuracy, needs a recent device", approxSizeMB: 632),
    ]

    @MainActor
    static var deviceDefault: WhisperModelOption {
        UIDevice.current.userInterfaceIdiom == .pad ? all[2] : all[1]
    }

    static func option(for id: String) -> WhisperModelOption? { all.first { $0.id == id } }
}
