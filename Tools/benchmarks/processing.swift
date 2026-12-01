import CryptoKit
import Foundation

@MainActor func measureSpeechAndDocuments() throws {
    // Hash full outputs outside the timed loops so baseline comparison covers every byte.
    func record(_ data: Data) {
        outputs.append(Data(SHA256.hash(data: data)).base64EncodedString())
    }

    let paragraph = "At noon, walk by the river. Then, if the weather holds, take the long path home!"
    let passage = Array(repeating: paragraph, count: 20).joined(separator: " ")
    let speechExamples = [
        "", "One word", "A\u{301}.\u{301} Next?\u{20DD} yes.",
        "„Hallo!“ Ecco…» Vai;)]} ok", "一句。 第二句！ गया। 끝", passage,
        Array(repeating: "word", count: 2_000).joined(separator: " "),
    ]
    // The engine also imposes a prompt-token limit through the fits callback.
    for text in speechExamples {
        for limit in [1, 10, 40] {
            let chunks = ReverbText.partition(text, maxDuration: Double(limit),
                duration: { Double($0.split(separator: " ").count) }, fits: { $0.utf8.count < 150 })
            precondition(chunks.joined(separator: " ") == text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
            record(try JSONEncoder().encode(chunks))
        }
    }
    measure("Partition 40 sentences for speech", iterations: 12) { _ in
        ReverbText.partition(passage, maxDuration: 80, duration: { Double($0.utf8.count) }).count
    }

    let samples = (0..<240_000).map { Float(sin(Double($0) * 0.04)) * 1.12 }
    for signal: [Float] in [[], [-2, -1, -0.5, -0.0, 0, 0.5, 1, 2], samples] {
        let wav = ReverbAudio.wavData(signal)
        precondition(wav.count == 44 + signal.count * 2)
        record(wav)
    }
    measure("Encode 10 seconds of 24 kHz PCM to WAV", iterations: 8) { _ in
        ReverbAudio.wavData(samples).count
    }

    let viewport = #"<meta name="viewport" content="width=device-width, initial-scale=1">"#
    let large = "<html><head></head><body>" + String(repeating: "<p>Row of content for the report.</p>\n", count: 12_000) + "</body></html>"
    let documents = ["", " <p>hello</p> ", " <head>" + viewport + "</head>", "<html>",
                     "<HtMl lang=en><HEAD a=b><title>☀</title></HEAD></HtMl>",
                     "<html><title\u{301}>x</title>", "<html><body>charset\u{301}</body></html>",
                     "<html><head>" + viewport + "<title>Hi</title><meta charset=utf-8></head></html>", large]
    for html in documents {
        for title in ["A & <B", #"custom name="viewport""#] {
            record(Data(GeneratedFiles.normalizedHTML(html, title: title).utf8))
        }
    }
    measure("Prepare a 445 KiB generated HTML report", iterations: 3) { _ in
        GeneratedFiles.normalizedHTML(large, title: "Report").utf8.count
    }
}
