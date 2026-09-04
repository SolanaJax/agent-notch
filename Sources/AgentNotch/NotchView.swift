import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which sizes the notch panel.
///
/// Used for the left and right placements. Everything derives from `width`, which
/// is the Dock's own thickness unless the settings fix it. Changing the Dock size in System Settings rescales the notch to
/// match, rather than leaving the rings floating in a slab of the wrong size.
@MainActor
enum NotchMetrics {
    static var width: CGFloat = DockGeometry.fallbackThickness
    static let hiddenWidth: CGFloat = 10

    /// The ring is the notch's icon, so it takes the same inset the Dock gives its own.
    static var ring: CGFloat { max(width - 14, 20) }
    static var metric: CGSize { CGSize(width: max(width - 8, 22), height: ring + 20) }
    /// Proportional, so a small Dock does not get an over-rounded neighbour.
    static var cornerRadius: CGFloat { width * 0.35 }

    static let topPadding: CGFloat = 14
    static let gap: CGFloat = 16

    static func height(count: Int) -> CGFloat {
        let rings = CGFloat(max(count, 1))
        return topPadding * 2 + metric.height * rings + gap * (rings - 1)
    }

    /// Distance from the top of the notch down to the centre of the ring at `index`.
    /// The notch lays out with fixed spacing so these stay exact and the popout tail
    /// lands on its gauge.
    static func gaugeCenterY(index: Int) -> CGFloat {
        topPadding + CGFloat(index) * (metric.height + gap) + ring / 2
    }
}

struct NotchView: View {
    @ObservedObject var model: OverlayController

    var body: some View {
        let edge = model.placement
        ZStack(alignment: edge == .right ? .trailing : .leading) {
            if model.notchVisible {
                // Fixed spacing, not Spacers, and read from NotchMetrics so
                // `gaugeCenterY` stays exact at every Dock size.
                VStack(spacing: NotchMetrics.gap) {
                    ForEach(Array(model.providers.enumerated()), id: \.element.id) { _, plugin in
                        NotchMetric(
                            plugin: plugin,
                            session: model.snapshot.activeSession(for: plugin.id),
                            gauge: model.snapshot.headlineGauge(for: plugin.id),
                            segments: model.snapshot.headlineSegments(for: plugin.id),
                            isSelected: model.selectedProviderID == plugin.id,
                            onSelect: { model.showPopout(for: plugin.id) }
                        )
                    }
                }
                .padding(.vertical, NotchMetrics.topPadding)
                .frame(width: NotchMetrics.width, height: NotchMetrics.height(count: model.providers.count))
                // Clear glass and a light neutral scrim, to sit at the same weight as the
                // Dock on the opposite edge rather than as a heavier, bluer slab.
                .liquidGlass(NotchShape(cornerRadius: NotchMetrics.cornerRadius, edge: edge), tint: Palette.accent, scrim: 0.24, weight: .clear, interactive: true)
                .transition(Motion.pop(tail: TailSide(edge), from: 0.82))
            } else {
                Color.clear.contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .right ? .trailing : .leading)
        .contentShape(Rectangle())
        .animation(model.notchVisible ? Motion.appear : Motion.dismiss, value: model.notchVisible)
        .onHover(perform: model.setNotchHover)
        .accessibilityLabel("Agent Notch edge hotspot")
    }
}

private struct NotchMetric: View {
    let plugin: any ProviderPlugin
    let session: AgentSession?
    let gauge: UsageGauge?
    var segments: [Double?] = []
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var hovering = false

    private var isActive: Bool { hovering || isSelected }

    var body: some View {
        VStack(spacing: 4) {
            RingGauge(
                glyph: plugin.glyphPathData,
                name: plugin.displayName,
                segments: segments,
                percentage: gauge?.percentage,
                isWorking: session?.state == .working,
                isWaiting: session?.state == .waiting,
                size: NotchMetrics.ring
            )
            if segments.count == 2 {
                // One text, coloured per half, so "100/100" scales down as a unit
                // instead of truncating one side at a narrow Dock width.
                (Text("\(Int(segments[0] ?? 0))").foregroundStyle(Palette.meter(segments[0] ?? 0))
                    + Text("/").foregroundStyle(Palette.tertiaryText)
                    + Text("\(Int(segments[1] ?? 0))").foregroundStyle(Palette.meter(segments[1] ?? 0)))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 2)
                    .contentTransition(.numericText())
            } else {
                Text(gauge.map { "\(Int($0.percentage))%" } ?? "—")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(gauge.map { Palette.meter($0.percentage) } ?? Palette.tertiaryText)
                    .contentTransition(.numericText())
            }
        }
        .frame(width: NotchMetrics.metric.width, height: NotchMetrics.metric.height, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.white.opacity(isActive ? 0.10 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(isActive ? 0.16 : 0), lineWidth: 0.8))
        .scaleEffect(isActive ? 1.04 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        // Cards open on hover. Moving between gauges swaps the card, and leaving
        // the notch dismisses it through the usual exit delay.
        .onHover { isHovering in
            hovering = isHovering
            if isHovering { onSelect() }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isActive)
        .accessibilityLabel("Show \(plugin.displayName) usage")
    }
}
