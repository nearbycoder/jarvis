import SwiftUI

/// Calm backdrop: a neutral base with one soft glow in the assistant's accent that breathes
/// gently with the audio level. (The first palette color is used; extras are ignored.)
struct AmbientBackground: View {
    var palette: [Color] = []
    var level: Float = 0
    var active: Bool = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color { palette.first ?? .accentColor }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion || !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breathe = active ? 0.04 * sin(t * 1.2) : 0
            let strength = (scheme == .dark ? 0.22 : 0.12) + Double(level) * 0.18 + (active ? 0.05 : 0) + breathe
            ZStack {
                JarvisTheme.background(scheme)
                // Accent glow rising from behind the orb.
                RadialGradient(colors: [accent.opacity(strength), accent.opacity(0)],
                               center: UnitPoint(x: 0.5, y: 0.78), startRadius: 0, endRadius: 520)
                // Faint top sheen for depth.
                LinearGradient(colors: [Color.white.opacity(scheme == .dark ? 0.035 : 0.5), .clear],
                               startPoint: .top, endPoint: .center)
            }
            .ignoresSafeArea()
        }
        .animation(.easeInOut(duration: 0.6), value: accent)
        .animation(.easeOut(duration: 0.25), value: level)
    }
}

/// Plain background for settings-style screens (galleries, editors, account).
struct NeutralBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        JarvisTheme.background(scheme).ignoresSafeArea()
    }
}

enum JarvisTheme {
    /// Slightly cool off-white / near-black that lets Liquid Glass read clearly.
    static func background(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.055, green: 0.06, blue: 0.075) : Color(red: 0.955, green: 0.96, blue: 0.97)
    }
}
