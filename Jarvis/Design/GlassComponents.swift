import SwiftUI

/// Rounded glass card used for grouped content.
struct GlassCard<Content: View>: View {
    var tint: Color? = nil
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(tint.map { .regular.tint($0.opacity(0.18)) } ?? .regular,
                         in: .rect(cornerRadius: 24, style: .continuous))
    }
}

/// Small capsule with an icon, used for tool activity and status.
struct GlassChip: View {
    var symbol: String
    var title: String
    var tint: Color = .accentColor
    var isActive = false
    var isError = false

    var body: some View {
        HStack(spacing: 6) {
            if isActive {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : symbol)
                    .foregroundStyle(isError ? .orange : tint)
            }
            Text(title).lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }
}

/// Circular avatar for an assistant.
struct AssistantAvatar: View {
    var symbol: String
    var tint: Color
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                Circle().fill(LinearGradient(colors: [tint, tint.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
            )
            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
    }
}

/// Inline progress row for model downloads.
struct DownloadProgressView: View {
    var title: String
    var fraction: Double?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                if let fraction { Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary) }
            }
            if let fraction { ProgressView(value: fraction) } else { ProgressView().frame(maxWidth: .infinity, alignment: .leading) }
        }
    }
}

/// Error banner with dismiss.
struct ErrorBanner: View {
    var message: String
    var dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange)
            Text(message).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .glassEffect(.regular.tint(.orange.opacity(0.12)), in: .rect(cornerRadius: 20, style: .continuous))
    }
}

/// Animated bars for audio level.
struct LevelBars: View {
    var level: Float
    var tint: Color
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                let weight: Float = [0.5, 0.8, 1, 0.8, 0.5][i]
                Capsule()
                    .fill(tint)
                    .frame(width: 3, height: 6 + CGFloat(level * weight) * 18)
            }
        }
        .frame(height: 24)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}
