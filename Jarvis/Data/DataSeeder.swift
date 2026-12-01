import Foundation
import ReverbKit
import SwiftData

@MainActor
enum DataSeeder {
    static func seedIfNeeded(context: ModelContext, voices: VoiceService) async {
        // Preset voices (re-synced every launch so new presets appear after updates).
        // Check names first so normal launches don't decode all 16 JSON payloads.
        let existing = (try? context.fetch(FetchDescriptor<VoiceProfile>(predicate: #Predicate { $0.isPreset }))) ?? []
        let existingKeys = Set(existing.compactMap(\.presetKey))
        let missingNames = voices.presetVoiceNames().filter { !existingKeys.contains($0) }
        if !missingNames.isEmpty {
            for name in missingNames {
                guard let preset = voices.presetVoice(named: name),
                      let data = try? preset.jsonData() else { continue }
                context.insert(VoiceProfile(name: displayName(forPreset: preset.name), language: preset.language,
                                            transcript: preset.transcript, voiceData: data, isPreset: true,
                                            presetKey: preset.name, durationSeconds: preset.duration))
            }
            try? context.save()
        }

        let assistantCount = (try? context.fetchCount(FetchDescriptor<Assistant>())) ?? 0
        guard assistantCount == 0 else { return }
        let allVoices = (try? context.fetch(FetchDescriptor<VoiceProfile>())) ?? []
        func voice(_ key: String) -> UUID? {
            allVoices.first { $0.presetKey == key }?.id ?? allVoices.first { $0.language == "en" }?.id
        }

        context.insert(Assistant(
            name: "Jarvis",
            systemPrompt: """
            You are Jarvis, a warm, quick-witted personal assistant. You help with questions, planning, \
            research and everyday tasks. Use your tools to look things up when the answer depends on \
            current information, and say briefly what you found.
            """,
            greeting: "Hi, I'm Jarvis. Tap the orb and ask me anything.",
            voiceID: voice("en_male_narrator_1"), symbol: "sparkles", tint: .blue, sortOrder: 0))
        context.insert(Assistant(
            name: "Researcher",
            systemPrompt: """
            You are a meticulous research assistant. Search the web for every factual question, compare \
            multiple sources, and report what you found with the source names. Be precise about dates and numbers.
            """,
            greeting: "What should I dig into?",
            voiceID: voice("en_female_narrator"), reasoningEffort: "medium",
            symbol: "magnifyingglass", tint: .teal, sortOrder: 1))
        context.insert(Assistant(
            name: "Coach",
            systemPrompt: """
            You are an upbeat fitness and habits coach. Keep replies short and motivating, ask one \
            follow-up question at a time, and tailor advice to what the user tells you.
            """,
            greeting: "Ready when you are. What are we working on today?",
            voiceID: voice("en_male_narrator_2"), symbol: "figure.run", tint: .orange, sortOrder: 2))
        try? context.save()
    }

    /// "en_female_narrator" -> "Narrator (Female)"; "en_male_narrator_2" -> "Narrator 2 (Male)".
    static func displayName(forPreset key: String) -> String {
        var parts = key.split(separator: "_").map(String.init)
        guard parts.count >= 3 else { return key }
        parts.removeFirst() // language
        let gender = parts.removeFirst().capitalized
        var number = ""
        if let last = parts.last, Int(last) != nil { number = " " + parts.removeLast() }
        let style = parts.map { $0.capitalized }.joined(separator: " ")
        return "\(style)\(number) (\(gender))"
    }
}
