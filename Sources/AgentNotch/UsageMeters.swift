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

struct SplitRing: View {
    let segments: [UsageGauge?]
    let layout: RingLayout
    let trackColor: Color
    let lineWidth: CGFloat

    static func number(_ reading: UsageGauge?, unavailable: Color) -> Text {
        guard let reading else { return Text("—").foregroundStyle(unavailable) }
        return Text(String(Int(reading.percentage))).foregroundStyle(Palette.meter(reading.percentage))
    }

    var body: some View {
        let stroke = StrokeStyle(lineWidth: lineWidth, lineCap: .round)
        ZStack {
            ForEach(segments.indices, id: \.self) { index in
                let gauge = segments[index]
                let arc = layout.arc(index: index, count: segments.count, percentage: gauge?.percentage ?? 0)
                Circle()
                    .trim(from: arc.track.lowerBound, to: arc.track.upperBound)
                    .stroke(trackColor, style: stroke)
                if let gauge {
                    let tint = Palette.meter(gauge.percentage)
                    Circle()
                        .trim(from: arc.fill.lowerBound, to: arc.fill.upperBound)
                        .stroke(tint, style: stroke)
                        .shadow(color: layout == .notch ? tint.opacity(0.7) : .clear, radius: 4)
                        .animation(.spring(response: 0.6, dampingFraction: 0.85), value: gauge.percentage)
                }
            }
        }
        .rotationEffect(.degrees(-90))
    }
}

/// The inner ring spins only while the agent is working, leaving the outer
/// ring's colour free to show quota pressure.
struct RingGauge: View {
    let glyph: String
    let name: String
    var segments: [UsageGauge?] = []
    let percentage: Double?
    /// What the single ring's colour follows; its percentage when nil.
    var pressure: Double?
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

    private var value: Double { percentage ?? 0 }

    private var color: Color { percentage == nil ? Color.white.opacity(0.3) : Palette.meter(pressure ?? value) }
    private var outerWidth: CGFloat { size * 0.085 }
    private var innerWidth: CGFloat { size * 0.055 }
    private var innerInset: CGFloat { outerWidth + size * 0.10 }

    var body: some View {
        ZStack {
            if showsBackdrop { Circle().fill(.black.opacity(0.28)) }

            if !segments.isEmpty {
                SplitRing(segments: segments, layout: .notch, trackColor: trackColor, lineWidth: outerWidth)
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
                Spinning {
                    Circle()
                        .trim(from: 0, to: 0.22)
                        .stroke(
                            LinearGradient(colors: [glyphColor.opacity(0.15), glyphColor], startPoint: .leading, endPoint: .trailing),
                            style: StrokeStyle(lineWidth: innerWidth, lineCap: .round)
                        )
                        .padding(innerInset)
                }
            }

            AgentBrandMark(glyph: glyph, name: name, size: size * 0.36, color: glyphColor)
        }
        .frame(width: size, height: size)
    }
}
