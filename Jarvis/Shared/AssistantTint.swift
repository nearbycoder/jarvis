import SwiftUI

/// Assistant accent colors (shared with the share extension).
enum AssistantTint: String, CaseIterable, Codable, Identifiable {
    case blue, indigo, purple, pink, red, orange, yellow, green, mint, teal, cyan, graphite
    var id: String { rawValue }
    /// Refined, slightly desaturated accents (used sparingly: avatar, orb glow, user bubbles).
    var color: Color {
        switch self {
        case .blue: Color(red: 0.24, green: 0.39, blue: 0.87)
        case .indigo: Color(red: 0.36, green: 0.36, blue: 0.84)
        case .purple: Color(red: 0.53, green: 0.33, blue: 0.75)
        case .pink: Color(red: 0.78, green: 0.29, blue: 0.55)
        case .red: Color(red: 0.84, green: 0.30, blue: 0.31)
        case .orange: Color(red: 0.88, green: 0.46, blue: 0.20)
        case .yellow: Color(red: 0.80, green: 0.62, blue: 0.18)
        case .green: Color(red: 0.22, green: 0.58, blue: 0.40)
        case .mint: Color(red: 0.16, green: 0.60, blue: 0.55)
        case .teal: Color(red: 0.12, green: 0.53, blue: 0.60)
        case .cyan: Color(red: 0.14, green: 0.56, blue: 0.72)
        case .graphite: Color(red: 0.45, green: 0.47, blue: 0.52)
        }
    }
    /// Kept for call-site compatibility; the background now uses a single hue.
    var palette: [Color] { [color] }
}
