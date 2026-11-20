import Foundation

/// Mulberry32, the PRNG the React Native pipeline seeds per chunk.
struct Mulberry32: Sendable {
    private var state: UInt32

    init(seed: UInt32) { state = seed }

    mutating func next() -> Double {
        state &+= 0x6D2B_79F5
        var t = state
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }
}

/// The host side of Reverb's masked-diffusion sampler (main passes over codebooks 0-1).
/// Polish (codebooks 2-7) runs inside the program.
enum ReverbSampler {
    static let tShift = 0.1             // few commits early, most in the last passes
    static let codebookPenalty = 5.0    // per codebook index: codebook 0 commits before 1
    static let positionTemperature = 5.0

    /// Cumulative share of slots committed after each main pass, 0 … 1.
    static func commitSchedule(steps: Int) -> [Double] {
        (0...steps).map { i in
            let t = Double(i) / Double(steps)
            return (tShift * t) / (1 - (1 - tShift) * t)
        }
    }

    /// One main pass over codebooks 0-1 of `tokens` (in place): commit this pass's share of the
    /// masked slots by Gumbel-perturbed confidence; except on the last pass, re-mask the least
    /// likely codes that were held before it.
    static func samplePass(
        tokens: inout [Int64],
        frames: Int,
        confidence: [Float],
        prediction: [Int64],
        held heldLogProb: [Float],
        step: Int,
        schedule: [Double],
        remaskRatio: Double,
        random: inout Mulberry32
    ) {
        let slots = 2 * frames
        let last = step == schedule.count - 2
        var score = [Double](repeating: 0, count: slots)
        var masked: [Int] = []
        var held: [Int] = []
        masked.reserveCapacity(slots)
        for i in 0..<slots {
            let gumbel = -log(-log(random.next() + 1e-10) + 1e-10)
            if tokens[i] != Reverb.maskCode {
                held.append(i)
                continue
            }
            let penalty = codebookPenalty * Double(i / frames)
            score[i] = (Double(confidence[i]) - penalty) / positionTemperature + gumbel
            masked.append(i)
        }

        let share = Int((Double(slots) * (schedule[step + 1] - schedule[step])).rounded(.up))
        let count = last ? masked.count : min(masked.count, share)
        // Stable descending sort, like JS Array.prototype.sort.
        let ranked = masked.enumerated().sorted { a, b in
            score[a.element] != score[b.element] ? score[a.element] > score[b.element] : a.offset < b.offset
        }
        for (_, i) in ranked.prefix(count) { tokens[i] = prediction[i] }

        guard !last, remaskRatio > 0 else { return }
        let doubted = held.enumerated().sorted { a, b in
            heldLogProb[a.element] != heldLogProb[b.element] ? heldLogProb[a.element] < heldLogProb[b.element] : a.offset < b.offset
        }
        let remask = ReverbText.roundHalfEven(remaskRatio * Double(count))
        for (_, i) in doubted.prefix(remask) { tokens[i] = Reverb.maskCode }
    }
}
