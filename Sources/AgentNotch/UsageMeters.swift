import AgentNotchCore
import SwiftUI

/// Horizontal capsule meter used inside the popout card.
struct MeterBar: View {
    let percentage: Double
    var height: CGFloat = 6

    private var color: Color { Palette.meter(percentage) }

    var body: some View {
        GeometryReader { geometry in
            let full = geometry.size.width
            // A non-zero reading always keeps at least a round cap visible, so a
            // 1% meter still reads as "started" rather than "empty".
            let filled = percentage <= 0 ? 0 : max(full * percentage / 100, height)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous).fill(Palette.meterTrack)
                Capsule(style: .continuous)
                    .fill(LinearGradient(colors: [color.opacity(0.78), color], startPoint: .leading, endPoint: .trailing))
                    .frame(width: filled)
                    .shadow(color: color.opacity(0.55), radius: 4)
                    .overlay(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(.white.opacity(0.22))
                            .frame(width: filled, height: height * 0.42)
                            .offset(y: -height * 0.22)
                            .blendMode(.plusLighter)
                    }
            }
        }
        .frame(height: height)
        .animation(.spring(response: 0.55, dampingFraction: 0.88), value: percentage)
    }
}

/// Circular gauge used on the notch and in the menu bar: an outer ring for quota pressure and an inner
/// ring that spins only while the agent is working, so activity reads at a glance
/// without stealing the colour channel the usage ring needs.
struct RingGauge: View {
    let glyph: String
    let name: String
    /// One entry per account. Two accounts are drawn as two half rings, left and
    /// right, because their subscriptions differ and an averaged ring hides that.
    var segments: [Double?] = []
    let percentage: Double?
    let isWorking: Bool
    /// Blocked on the user. Drawn as the same inner arc, amber and still: the
    /// colour says "you", the stillness says "not working".
    var isWaiting = false
    var size: CGFloat = 42
    /// The menu bar has no dark scrim, so the glyph, the track and the backdrop
    /// take the label colour there instead of white.
    var glyphColor: Color = .white.opacity(0.95)
    var trackColor: Color = Palette.meterTrack
    var showsBackdrop = true

    @State private var spin = false

    private var splitValues: [Double] { segments.count == 2 ? segments.map { $0 ?? 0 } : [] }
    private var value: Double { percentage ?? 0 }

    /// One half of a split ring. Both halves fill downward from twelve o'clock, the
    /// leading one anticlockwise, so they mirror around the divide.
    @ViewBuilder
    private func half(_ percent: Double, leading: Bool) -> some View {
        let gap = 0.03
        let fraction = max(0, min(percent, 100)) / 100 * (0.5 - gap * 2)
        let tint = Palette.meter(percent)
        ZStack {
            Circle()
                .trim(from: leading ? 0.5 + gap : gap, to: leading ? 1 - gap : 0.5 - gap)
                .stroke(trackColor, style: StrokeStyle(lineWidth: outerWidth, lineCap: .round))
            Circle()
                .trim(from: leading ? 1 - gap - fraction : gap, to: leading ? 1 - gap : gap + fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: outerWidth, lineCap: .round))
                .shadow(color: tint.opacity(0.7), radius: 4)
                .animation(.spring(response: 0.6, dampingFraction: 0.85), value: percent)
        }
        .rotationEffect(.degrees(-90))
    }

    private var color: Color { percentage == nil ? Color.white.opacity(0.3) : Palette.meter(value) }
    private var outerWidth: CGFloat { size * 0.085 }
    private var innerWidth: CGFloat { size * 0.055 }
    private var innerInset: CGFloat { outerWidth + size * 0.10 }

    var body: some View {
        ZStack {
            if showsBackdrop { Circle().fill(.black.opacity(0.28)) }

            if splitValues.count == 2 {
                half(splitValues[0], leading: true)
                half(splitValues[1], leading: false)
            } else {
                Circle().stroke(trackColor, lineWidth: outerWidth)
                Circle()
                    .trim(from: 0, to: value / 100)
                    .stroke(
                        AngularGradient(gradient: Gradient(colors: [color.opacity(0.62), color, color.opacity(0.92)]), center: .center, angle: .degrees(-90)),
                        style: StrokeStyle(lineWidth: outerWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .shadow(color: color.opacity(0.7), radius: 5)
                    .animation(.spring(response: 0.6, dampingFraction: 0.85), value: value)
            }

            if isWaiting {
                Circle()
                    .trim(from: 0, to: 0.22)
                    .stroke(
                        LinearGradient(colors: [Palette.warn.opacity(0.35), Palette.warn], startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: innerWidth, lineCap: .round)
                    )
                    .padding(innerInset)
                    .rotationEffect(.degrees(200))
                    .shadow(color: Palette.warn.opacity(0.6), radius: 4)
            } else if isWorking {
                Circle()
                    .trim(from: 0, to: 0.22)
                    .stroke(
                        LinearGradient(colors: [glyphColor.opacity(0.15), glyphColor], startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: innerWidth, lineCap: .round)
                    )
                    .padding(innerInset)
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(.linear(duration: 1.1).repeatForever(autoreverses: false), value: spin)
            }

            AgentBrandMark(glyph: glyph, name: name, size: size * 0.36, color: glyphColor)
        }
        .frame(width: size, height: size)
        .onAppear { spin = isWorking }
        .onChange(of: isWorking) { _, active in
            // Restart from zero so the arc never jumps mid-sweep.
            spin = false
            if active { DispatchQueue.main.async { spin = true } }
        }
    }
}
