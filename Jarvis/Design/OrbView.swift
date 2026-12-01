import SwiftUI

/// The assistant "orb": a Liquid Glass sphere whose interior reacts to the conversation phase.
struct OrbView: View {
    var phase: ConversationController.Phase
    var tint: Color
    var inputLevel: Float
    var outputLevel: Float
    var size: CGFloat = 220
    var action: () -> Void
    /// Hold-to-talk callbacks (optional).
    var onHoldStart: (() -> Void)? = nil
    var onHoldEnd: (() -> Void)? = nil
    /// How long a press must last to count as a hold (shorter in push-to-talk mode).
    var holdDelay: Double = 0.45
    /// Push to talk: the hint tells VoiceOver users how talking works.
    var pushToTalk = false
    /// Mic muted: the idle glyph shows a crossed-out mic.
    var muted = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var holding = false
    @State private var suppressTap = false

    private var level: CGFloat {
        switch phase {
        case .listening: CGFloat(inputLevel)
        case .speaking, .responding: CGFloat(outputLevel)
        default: 0
        }
    }

    var body: some View {
        orb
            .contentShape(Circle())
            .onTapGesture {
                if suppressTap { suppressTap = false; return }
                action()
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: holdDelay)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        if case .second(true, _) = value, !holding, let onHoldStart {
                            holding = true
                            onHoldStart()
                        }
                    }
                    .onEnded { _ in
                        if holding {
                            holding = false
                            suppressTap = true
                            onHoldEnd?()
                            Task { try? await Task.sleep(for: .milliseconds(300)); suppressTap = false }
                        }
                    }
            )
            .hoverEffect(.lift)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
            .accessibilityLabel(Text(phase.label))
            .accessibilityHint(Text(accessibilityHint))
            .sensoryFeedback(.impact(weight: .medium), trigger: phase)
    }

    private var orb: some View {
            TimelineView(.animation(minimumInterval: phase == .idle ? 1.0 / 20.0 : nil, paused: reduceMotion)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                ZStack {
                    // Interior energy
                    ForEach(0..<3, id: \.self) { i in
                        Circle()
                            .fill(RadialGradient(colors: [blobColor(i).opacity(0.9), blobColor(i).opacity(0)],
                                                 center: .center, startRadius: 0, endRadius: size * 0.42))
                            .frame(width: size * 0.78, height: size * 0.78)
                            .offset(x: cos(t * speed(i) + Double(i) * 2.1) * size * (0.08 + level * 0.1),
                                    y: sin(t * speed(i) * 1.3 + Double(i)) * size * (0.08 + level * 0.1))
                            .blendMode(.plusLighter)
                    }
                    if phase == .thinking || phase == .transcribing {
                        Circle()
                            .trim(from: 0, to: 0.28)
                            .stroke(AngularGradient(colors: [.white.opacity(0), .white], center: .center),
                                    style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .frame(width: size * 0.82, height: size * 0.82)
                            .rotationEffect(.radians(t * 3.2))
                    }
                    // Deep accent glyph with a soft light halo: readable on the bright core and the
                    // darker rim alike (a white glyph vanished into the glow).
                    Image(systemName: symbol)
                        .font(.system(size: max(16, size * 0.2), weight: .bold))
                        .foregroundStyle(tint.mix(with: .black, by: 0.55))
                        .shadow(color: .white.opacity(0.9), radius: size * 0.05)
                        .shadow(color: .white.opacity(0.5), radius: size * 0.1)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.variableColor.iterative, isActive: phase == .speaking || phase == .responding)
                }
                .frame(width: size, height: size)
                .scaleEffect(1 + level * 0.12 + (phase == .listening ? CGFloat(sin(t * 2.4)) * 0.015 : 0))
            }
            .clipShape(Circle())
            .glassEffect(.regular.tint(tint.opacity(0.6)).interactive(), in: .circle)
            .background {
                // Constant blur radius lets the GPU reuse the blur kernel while scaling/fading with audio level.
                Circle()
                    .fill(tint.opacity(0.28 + level * 0.22))
                    .blur(radius: min(44, size * 0.2))
                    .scaleEffect(1.05 + level * 0.35)
            }
            .scaleEffect(holding ? 1.06 : 1)
            .animation(.spring(duration: 0.3), value: holding)
    }

    private var accessibilityHint: String {
        if phase != .idle { return pushToTalk ? "Stops the reply. Touch and hold to talk over it." : "Stops or interrupts" }
        if pushToTalk { return "Push to talk: activate to start listening, activate again to send." }
        return muted ? "Unmutes and starts listening." : "Starts listening. Touch and hold to talk while holding."
    }

    private var symbol: String {
        switch phase {
        case .idle: muted ? "mic.slash.fill" : "mic.fill"
        case .listening: "waveform"
        case .transcribing: "text.bubble.fill"
        case .thinking: "sparkles"
        case .responding, .speaking: "speaker.wave.2.fill"
        }
    }

    /// Single-hue interior: the accent plus lighter/whiter companions of the same color.
    private func blobColor(_ i: Int) -> Color {
        switch i {
        case 0: tint
        case 1: tint.mix(with: .white, by: 0.18)
        default: tint.mix(with: .white, by: phase == .idle ? 0.22 : 0.38)
        }
    }

    private func speed(_ i: Int) -> Double {
        let base: Double = switch phase {
        case .idle: 0.5
        case .listening: 1.6
        case .thinking, .transcribing: 2.4
        case .responding, .speaking: 1.9
        }
        return base * (1 + Double(i) * 0.27)
    }
}
