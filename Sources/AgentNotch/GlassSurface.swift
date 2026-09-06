import AgentNotchCore
import AppKit
import SwiftUI

/// Shared visual language for the overlay: palette, edge-aware shapes, and the
/// Liquid Glass surface. Real `glassEffect` is used on macOS 26; earlier systems
/// fall back to a tuned material so the same layout ships everywhere.
enum Palette {
    static let good = Color(red: 0.188, green: 0.820, blue: 0.345)
    static let warn = Color(red: 1.000, green: 0.839, blue: 0.039)
    static let high = Color(red: 1.000, green: 0.624, blue: 0.039)
    static let critical = Color(red: 1.000, green: 0.271, blue: 0.227)

    /// The user's macOS accent colour, which is what the system tints its own glass
    /// with. Unset ("multicolour") resolves to the stock blue.
    @MainActor static var accent: Color { Color(nsColor: .controlAccentColor) }

    /// Very slightly cool. Sampled from a screenshot with the notch and the Dock over
    /// the same black backdrop: the Dock rendered 17,17,18, a blue-red difference of
    /// +1, and the old scrim rendered the notch 31,36,47, a difference of +16. That
    /// cast was the mismatch. This sits at about +5: a hint of blue, not a wash.
    static let scrim = Color(red: 0.055, green: 0.058, blue: 0.075)

    static let primaryText = Color.white.opacity(0.96)
    static let secondaryText = Color.white.opacity(0.60)
    static let tertiaryText = Color.white.opacity(0.40)
    static let hairline = Color.white.opacity(0.10)
    static let meterTrack = Color.white.opacity(0.13)

    /// Meters are coloured by pressure, not by provider: the brand mark inside the
    /// ring identifies the provider, so the colour is free to carry severity.
    static func meter(_ percentage: Double) -> Color {
        switch percentage {
        case ..<50: return good
        case ..<75: return warn
        case ..<90: return high
        default: return critical
        }
    }

    static func color(_ rgba: RGBA) -> Color {
        Color(red: rgba.red, green: rgba.green, blue: rgba.blue)
    }
}

/// Shared motion. One spring in, one quick ease out, so every surface enters and
/// leaves the same way. The scale anchors at the screen edge each surface is
/// attached to.
enum Motion {
    static let appear: Animation = .spring(response: 0.3, dampingFraction: 0.74)
    static let dismiss: Animation = .easeOut(duration: 0.16)

    static func pop(tail: TailSide, from scale: CGFloat = 0.9) -> AnyTransition {
        let anchor: UnitPoint = tail == .leading ? .leading : tail == .trailing ? .trailing : .top
        return .asymmetric(
            insertion: .scale(scale: scale, anchor: anchor).combined(with: .opacity),
            removal: .scale(scale: 0.97, anchor: anchor).combined(with: .opacity)
        )
    }
}

/// Which system glass a surface uses.
///
/// The notch sits opposite the Dock, which lets far more of the desktop through than
/// `regular` does. Measured over a grey backdrop, the Dock passes about 58% of what
/// is behind it; the notch on `regular` glass passed about 10%.
enum GlassWeight {
    case regular
    case clear
}

/// Which side of a card its tail is on: the screen edge the notch sits on, or the
/// top when the card hangs from a menu bar item or from the top-edge bar.
enum TailSide {
    case leading
    case trailing
    case top

    init(_ placement: NotchPlacement) {
        switch placement {
        case .left: self = .leading
        case .right: self = .trailing
        case .top, .menuBar: self = .top
        }
    }
}

/// Mirrors a path drawn for the left edge so it fits the right edge.
private func mirrored(_ path: Path, in rect: CGRect) -> Path {
    path.applying(CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1))
}

/// Screen-edge slab. Built from a continuous rounded rectangle pushed past the
/// screen edge, so the visible corners are true squircles and the docked side
/// stays flush with the display. On the top edge the same construction gives a
/// straight-sided bar with two rounded bottom corners, which is the shape of the
/// display's own notch, so the two meet as one object.
struct NotchShape: InsettableShape {
    var cornerRadius: CGFloat = 28
    var edge: NotchPlacement = .left
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: inset, dy: inset)
        let extended: CGRect
        switch edge {
        case .top, .menuBar:
            extended = CGRect(x: bounds.minX, y: bounds.minY - cornerRadius * 2, width: bounds.width, height: bounds.height + cornerRadius * 2)
        case .left, .right:
            extended = CGRect(x: bounds.minX - cornerRadius * 2, y: bounds.minY, width: bounds.width + cornerRadius * 2, height: bounds.height)
        }
        let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: extended)
        return edge == .right ? mirrored(path, in: rect) : path
    }

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// Callout card with a tail. The tail rides `tailRatio` along its side so it keeps
/// pointing at its anchor even when the card is clamped to the screen.
struct PointerCardShape: InsettableShape {
    var cornerRadius: CGFloat = 26
    /// How far the tail protrudes.
    var tailWidth: CGFloat = 14
    /// How wide the tail's base is.
    var tailHeight: CGFloat = 30
    var tailRatio: CGFloat = 0.5
    var tail: TailSide = .leading
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        switch tail {
        case .leading: return sidePath(in: rect)
        case .trailing: return mirrored(sidePath(in: rect), in: rect)
        case .top: return topPath(in: rect)
        }
    }

    private func sidePath(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: inset, dy: inset)
        let leading = bounds.minX + tailWidth
        let radius = min(cornerRadius, min(bounds.width - tailWidth, bounds.height) / 2)
        let half = tailHeight / 2
        let tipY = min(max(bounds.minY + bounds.height * tailRatio, bounds.minY + radius + half), bounds.maxY - radius - half)

        var path = Path()
        path.move(to: CGPoint(x: leading + radius, y: bounds.minY))
        path.addArc(tangent1End: CGPoint(x: bounds.maxX, y: bounds.minY), tangent2End: CGPoint(x: bounds.maxX, y: bounds.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: bounds.maxX, y: bounds.maxY), tangent2End: CGPoint(x: bounds.minX, y: bounds.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: leading, y: bounds.maxY), tangent2End: CGPoint(x: leading, y: bounds.minY), radius: radius)
        path.addLine(to: CGPoint(x: leading, y: tipY + half))
        path.addQuadCurve(to: CGPoint(x: bounds.minX + 1.5, y: tipY + 2.5), control: CGPoint(x: leading - 4, y: tipY + half - 4))
        path.addQuadCurve(to: CGPoint(x: bounds.minX + 1.5, y: tipY - 2.5), control: CGPoint(x: bounds.minX - 0.5, y: tipY))
        path.addQuadCurve(to: CGPoint(x: leading, y: tipY - half), control: CGPoint(x: leading - 4, y: tipY - half + 4))
        path.addLine(to: CGPoint(x: leading, y: bounds.minY + radius))
        path.addArc(tangent1End: CGPoint(x: leading, y: bounds.minY), tangent2End: CGPoint(x: bounds.maxX, y: bounds.minY), radius: radius)
        path.closeSubpath()
        return path
    }

    /// The same card hanging from the menu bar: the tail points up.
    private func topPath(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: inset, dy: inset)
        let top = bounds.minY + tailWidth
        let radius = min(cornerRadius, min(bounds.width, bounds.height - tailWidth) / 2)
        let half = tailHeight / 2
        let tipX = min(max(bounds.minX + bounds.width * tailRatio, bounds.minX + radius + half), bounds.maxX - radius - half)

        var path = Path()
        path.move(to: CGPoint(x: bounds.minX + radius, y: top))
        path.addLine(to: CGPoint(x: tipX - half, y: top))
        path.addQuadCurve(to: CGPoint(x: tipX - 2.5, y: bounds.minY + 1.5), control: CGPoint(x: tipX - half + 4, y: top - 4))
        path.addQuadCurve(to: CGPoint(x: tipX + 2.5, y: bounds.minY + 1.5), control: CGPoint(x: tipX, y: bounds.minY - 0.5))
        path.addQuadCurve(to: CGPoint(x: tipX + half, y: top), control: CGPoint(x: tipX + half - 4, y: top - 4))
        path.addLine(to: CGPoint(x: bounds.maxX - radius, y: top))
        path.addArc(tangent1End: CGPoint(x: bounds.maxX, y: top), tangent2End: CGPoint(x: bounds.maxX, y: bounds.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: bounds.maxX, y: bounds.maxY), tangent2End: CGPoint(x: bounds.minX, y: bounds.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: bounds.minX, y: bounds.maxY), tangent2End: CGPoint(x: bounds.minX, y: top), radius: radius)
        path.addArc(tangent1End: CGPoint(x: bounds.minX, y: top), tangent2End: CGPoint(x: bounds.maxX, y: top), radius: radius)
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// Reports its own frame, in window coordinates, as the region that drags the window.
///
/// The drag itself is handled by the hosting view, not here. An `NSViewRepresentable`
/// was laid out with no width, so the panel did not hit-test that strip at all and
/// clicks fell straight through to the window behind. A plain SwiftUI view is sized
/// by the layout system like anything else, and a nearly-transparent fill keeps it
/// hit-testable so the mouse-down reaches the panel in the first place.
struct WindowDragArea: View {
    let report: (CGRect) -> Void

    var body: some View {
        GeometryReader { geometry in
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .onAppear { report(geometry.frame(in: .global)) }
                .onChange(of: geometry.frame(in: .global)) { _, frame in report(frame) }
        }
    }
}

/// One card outline for both presentations: attached to the notch with a tail, or
/// detached into a floating window with none.
struct CardShape: InsettableShape {
    var tailRatio: CGFloat?
    var tail: TailSide = .leading
    var cornerRadius: CGFloat = 26
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        guard let tailRatio else {
            return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .path(in: rect.insetBy(dx: inset, dy: inset))
        }
        return PointerCardShape(cornerRadius: cornerRadius, tailRatio: tailRatio, tail: tail, inset: inset).path(in: rect)
    }

    func inset(by amount: CGFloat) -> Self {
        var copy = self
        copy.inset += amount
        return copy
    }
}

private struct LiquidGlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color
    let scrim: Double
    let weight: GlassWeight
    let interactive: Bool

    func body(content: Content) -> some View {
        content
            .background { surface }
            // The glass layer is a backdrop. It puts nothing hit-testable into the
            // window, so the window server treated every glass surface as a hole and
            // routed clicks straight through to the window behind: only drawn glyphs
            // were clickable. This fill follows the card outline, so it claims the
            // card and no more.
            .background { shape.fill(.white.opacity(0.001)) }
            .compositingGroup()
            .clipShape(shape)
        // No drop shadow. Every panel is sized exactly to its card, so a shadow had
        // nowhere to fall off: it painted the corner regions outside the rounded
        // outline and was then cut square at the panel edge.
    }

    private var surface: some View {
        ZStack {
            glass
            // The scrim guarantees text contrast over bright wallpapers; the
            // sheen and rim are added back on top so the glass keeps its depth.
            shape.fill(
                LinearGradient(
                    colors: [
                        Palette.scrim.opacity(scrim * 0.80),
                        Palette.scrim.opacity(scrim),
                        Palette.scrim.opacity(min(scrim * 1.12, 1))
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            shape.fill(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.22), location: 0),
                        .init(color: .white.opacity(0.10), location: 0.24),
                        .init(color: .clear, location: 0.55),
                        .init(color: tint.opacity(0.10), location: 1)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .blendMode(.plusLighter)
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.50), .white.opacity(0.30), tint.opacity(0.26), .white.opacity(0.30)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
            .blendMode(.plusLighter)
        }
        .compositingGroup()
        .allowsHitTesting(false)
    }

    // The runtime check alone is not enough: `Glass` and `glassEffect` must exist in
    // the SDK the package is compiled against, and they first appear in the macOS 26
    // SDK, whose SwiftUI module is version 7. Older SDKs build the material fallback.
    #if canImport(SwiftUI, _version: 7.0)
    @ViewBuilder
    private var glass: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(glassStyle, in: shape)
        } else {
            shape.fill(.ultraThinMaterial)
        }
    }

    @available(macOS 26.0, *)
    private var glassStyle: Glass {
        // Untinted, because that is the recipe the system itself uses, the Dock
        // included. Tinting it with the accent pushed the notch off the system colour
        // and made it read as a different material to the Dock beside it.
        let base: Glass = weight == .clear ? .clear : .regular
        return interactive ? base.interactive() : base
    }
    #else
    private var glass: some View {
        shape.fill(.ultraThinMaterial)
    }
    #endif
}

extension View {
    func liquidGlass<S: InsettableShape>(
        _ shape: S,
        tint: Color,
        scrim: Double = 0.46,
        weight: GlassWeight = .regular,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassSurface(shape: shape, tint: tint, scrim: scrim, weight: weight, interactive: interactive))
    }
}
