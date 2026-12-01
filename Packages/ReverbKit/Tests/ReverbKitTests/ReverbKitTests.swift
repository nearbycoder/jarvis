import Foundation
import Testing
@testable import ReverbKit

@Suite struct TokenizerTests {
    let tokenizer = try! ReverbTokenizer(url: ReverbResources.tokenizerURL!)

    @Test func promptMatchesHuggingFaceTokenizers() {
        // Reference ids from HF `tokenizers` for the same tokenizer.json.
        let prompt = ReverbText.prompt(
            language: "en",
            transcript: "Long before the first cities rose, people gathered around fires and told each other stories about the stars.",
            text: "Hello! This is my cloned voice.")
        #expect(tokenizer.encode(prompt) == [62028, 62029, 264, 62030, 62031, 3423, 62032, 62033, 5407, 1338, 274, 993, 7793,
                                             12264, 11, 1072, 15140, 1846, 18979, 307, 2737, 1547, 873, 5993, 790, 274, 7822,
                                             13, 16267, 0, 947, 349, 739, 36071, 6288, 13, 62034])
    }

    @Test func specialTokensAreAtomic() {
        #expect(tokenizer.encode("<|denoise|><|text_end|>") == [62028, 62034])
    }
}

@Suite struct SamplerTests {
    @Test func commitScheduleIsShiftedAndMonotonic() {
        let s = ReverbSampler.commitSchedule(steps: 6)
        #expect(s.count == 7)
        #expect(s.first == 0)
        #expect(abs(s.last! - 1) < 1e-12)
        #expect(zip(s, s.dropFirst()).allSatisfy { $0 < $1 })
        // t = 0.5: 0.1·0.5 / (1 − 0.9·0.5)
        #expect(abs(ReverbSampler.commitSchedule(steps: 2)[1] - 0.05 / 0.55) < 1e-12)
    }

    @Test func mulberry32MatchesJavaScript() {
        var r = Mulberry32(seed: 42)
        #expect(abs(r.next() - 0.6011037519201636) < 1e-15)
        #expect(abs(r.next() - 0.44829055899754167) < 1e-15)
        #expect(abs(r.next() - 0.8524657934904099) < 1e-15)
    }

    @Test func passesFillEverySlotByTheLastStep() {
        let frames = 20, steps = 4
        var tokens = [Int64](repeating: Reverb.maskCode, count: 8 * frames)
        var random = Mulberry32(seed: 1)
        let schedule = ReverbSampler.commitSchedule(steps: steps)
        for step in 0..<steps {
            let confidence = (0..<(2 * frames)).map { Float(-Double($0 % 7)) }
            let prediction = (0..<(2 * frames)).map { Int64($0 % 1024) }
            let held = [Float](repeating: -1, count: 2 * frames)
            ReverbSampler.samplePass(tokens: &tokens, frames: frames, confidence: confidence, prediction: prediction, held: held,
                                     step: step, schedule: schedule, remaskRatio: 0.25, random: &random)
        }
        #expect(tokens.prefix(2 * frames).allSatisfy { $0 != Reverb.maskCode })
        #expect(tokens.dropFirst(2 * frames).allSatisfy { $0 == Reverb.maskCode })  // polish fills 2-7
    }
}

@Suite struct VoiceTests {
    @Test func presetVoicesDecodeAndValidate() throws {
        let voices = try ReverbResources.presetVoices()
        #expect(voices.count == 16)
        for voice in voices { try voice.validate() }
        let narrator = try #require(voices.first { $0.name == "en_male_narrator_1" })
        #expect(narrator.frames == 192)
        #expect(narrator.codes.count == 8 * 192)
        #expect(narrator.speechFrames == 192)
        let names = try ReverbResources.presetVoiceNames()
        #expect(names == voices.map(\.name))
    }

    @Test func jsonRoundTripKeepsSnakeCaseKeys() throws {
        let voice = ReverbVoice(name: "x", language: "en", transcript: "Hi.", frames: 2, duration: 0.08, speechFrames: 2,
                                codes: Array(repeating: 5, count: 16))
        let data = try voice.jsonData()
        #expect(String(decoding: data, as: UTF8.self).contains("\"speech_frames\":2"))
        #expect(try ReverbVoice.decode(from: data) == voice)
    }
}

@Suite struct TextTests {
    @Test func estimateFollowsReferencePace() {
        // Same text as the reference → reference length; short texts get extra time.
        #expect(ReverbText.estimateTargetFrames(text: "hello world", referenceText: "hello world", referenceFrames: 100) == 100)
        #expect(ReverbText.estimateTargetFrames(text: "hi", referenceText: "hello world", referenceFrames: 100) > 18)
    }

    @Test func partitionKeepsTextAndRespectsLimit() {
        let text = "One two three. Four five six! Seven, eight nine; ten eleven twelve? Thirteen."
        let chunks = ReverbText.partition(text, maxDuration: 3, duration: { Double($0.split(separator: " ").count) })
        #expect(chunks.joined(separator: " ") == text)
        #expect(chunks.allSatisfy { $0.split(separator: " ").count <= 3 })
    }

    @Test func partitionRetainsQuotedAndMultilingualBoundaries() {
        let text = "One two!” Three four, five six. 七。 八 九"
        let chunks = ReverbText.partition(text, maxDuration: 3, duration: { Double($0.split(separator: " ").count) })
        #expect(chunks == ["One two!”", "Three four,", "five six. 七。", "八 九"])
    }

    @Test func pauses() {
        #expect(ReverbText.pauseAfter("Done.") == 0.375)
        #expect(ReverbText.pauseAfter("Really?\"") == 0.5)
        #expect(ReverbText.pauseAfter("Wait...") == 1.0)
        #expect(ReverbText.pauseAfter("and") == 0)
    }

    @Test func normalizerVerbalizes() {
        let n = ReverbTextNormalizer()
        #expect(n.normalize("It costs $12.50.", language: "en") == "It costs twelve dollars and fifty cents.")
        #expect(n.normalize("**Bold** at 3:30pm, 40% off", language: "en") == "Bold at three thirty p m, forty percent off")
        #expect(n.normalize("the 21st time in 1999", language: "en") == "the twenty-first time in nineteen ninety-nine")
        #expect(n.normalize("23 Grad", language: "de") == "dreiundzwanzig Grad")
        #expect(n.normalize("Hi 🙂", language: "en") == "Hi")
        #expect(n.normalize("Dr. Smith drove 100 km/h & 5kg.", language: "en") == "Doctor Smith drove one hundred kilometers per hour and five kilograms.")
        #expect(n.normalize("Visit https://example.com or a@b.com.", language: "en") == "Visit example dot com or a at b dot com.")
        #expect(n.normalize("Good morning. No numbers here.", language: "en") == "Good morning. No numbers here.")
    }

    @Test func prepareDropsBrackets() {
        #expect(ReverbText.prepare("a (b) [c]  d", language: "en", normalizer: ReverbTextNormalizer()) == "a b c d")
    }
}

@Suite struct AudioTests {
    @Test func wavEncodesClippedLittleEndianSamples() {
        let wav = ReverbAudio.wavData([-2, -0.5, 0, 0.5, 2])
        #expect(wav.count == 54)
        #expect(Array(wav[40..<44]) == [10, 0, 0, 0])
        #expect(Array(wav.dropFirst(44)) == [0x01, 0x80, 0x01, 0xc0, 0, 0, 0xff, 0x3f, 0xff, 0x7f])
        #expect(ReverbAudio.wavData([]).count == 44)
    }

    @Test func trimSilenceKeepsSpeechWithMargin() {
        let sr = Reverb.sampleRate
        var audio = [Float](repeating: 0, count: Int(sr))                  // 1 s silence
        audio += (0..<Int(sr)).map { Float(sin(Double($0) * 0.05) * 0.3) } // 1 s tone
        audio += [Float](repeating: 0, count: Int(sr))
        let trimmed = ReverbAudio.trimSilence(audio)
        #expect(abs(Double(trimmed.count) / sr - 1.2) < 0.02)
    }

    @Test func resampleChangesLength() throws {
        let x = [Float](repeating: 0.1, count: 22_050)
        let y = try ReverbAudio.resample(x, from: 22_050, to: 24_000)
        #expect(abs(y.count - 24_000) < 64)
    }
}
