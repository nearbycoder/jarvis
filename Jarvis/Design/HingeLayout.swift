import SwiftUI

/// Posture of a foldable device (iPhone Duo) or `.flat` everywhere else.
enum DevicePosture: Equatable {
    case flat
    /// Partially open: content should be split at the hinge.
    case folded(angleDegrees: Double)
    /// Fully open: the large inner display, laid out like an iPad.
    case open

    var isSplit: Bool { if case .folded = self { true } else { false } }
}

private struct DevicePostureKey: EnvironmentKey {
    static let defaultValue: DevicePosture = .flat
}

extension EnvironmentValues {
    var devicePosture: DevicePosture {
        get { self[DevicePostureKey.self] }
        set { self[DevicePostureKey.self] = newValue }
    }
}

/// Tracks the hinge (iOS 27.1+, iPhone Duo) and publishes `devicePosture` to the environment.
struct HingeTracking: ViewModifier {
    @State private var posture: DevicePosture = .flat

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content
                .environment(\.devicePosture, posture)
                .onHingeChange { _, new in
                    withAnimation(.smooth) { posture = Self.posture(for: new) }
                }
        } else {
            content
        }
    }

    @available(iOS 27.1, *)
    static func posture(for context: DeviceHingeContext) -> DevicePosture {
        guard let hinge = context.hinge else { return .flat }
        switch hinge.status {
        case .partiallyOpen: return .folded(angleDegrees: hinge.angle.degrees)
        case .fullyOpen: return .open
        default: return .flat
        }
    }
}

extension View {
    func trackingHinge() -> some View { modifier(HingeTracking()) }
}

/// Lays out `primary` and `secondary` on either side of the device's division (hinge) region
/// when the device is partially folded; otherwise shows `regular`. Never places content in
/// the hinge itself.
struct HingeSplit<Primary: View, Secondary: View, Regular: View>: View {
    @ViewBuilder var primary: Primary
    @ViewBuilder var secondary: Secondary
    @ViewBuilder var regular: Regular
    @Environment(\.devicePosture) private var posture

    var body: some View {
        GeometryReader { proxy in
            if posture.isSplit, let hinge = Self.divisionFrame(in: proxy) {
                if hinge.width >= hinge.height {
                    // Horizontal hinge (tabletop): top half / bottom half.
                    VStack(spacing: 0) {
                        primary.frame(height: max(0, hinge.minY))
                        Color.clear.frame(height: hinge.height)
                        secondary.frame(height: max(0, proxy.size.height - hinge.maxY))
                    }
                } else {
                    // Vertical hinge (book): left / right.
                    HStack(spacing: 0) {
                        primary.frame(width: max(0, hinge.minX))
                        Color.clear.frame(width: hinge.width)
                        secondary.frame(width: max(0, proxy.size.width - hinge.maxX))
                    }
                }
            } else {
                regular
            }
        }
    }

    static func divisionFrame(in proxy: GeometryProxy) -> CGRect? {
        if #available(iOS 27.1, *) {
            return proxy.reservedRegions(kind: .division).first(where: \.isActive)?.frame
        }
        return nil
    }
}

/// Insets content away from any occluding reserved regions (camera housings, hinge) on iOS 27.1+.
struct AvoidOcclusion: ViewModifier {
    func body(content: Content) -> some View {
        GeometryReader { proxy in
            content.padding(Self.insets(proxy))
        }
    }

    static func insets(_ proxy: GeometryProxy) -> EdgeInsets {
        guard #available(iOS 27.1, *) else { return EdgeInsets() }
        var result = EdgeInsets()
        for region in proxy.reservedRegions(kind: .occlusion) where region.isActive {
            result.top = max(result.top, region.margins.top)
            result.bottom = max(result.bottom, region.margins.bottom)
            result.leading = max(result.leading, region.margins.leading)
            result.trailing = max(result.trailing, region.margins.trailing)
        }
        return result
    }
}
