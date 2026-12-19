import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which sizes the notch panel.
///
/// Everything derives from `width`, which is the Dock's own thickness unless the
/// settings fix it. Changing the Dock size in System Settings rescales the notch to
/// match, rather than leaving the rings floating in a slab of the wrong size. On a
/// side edge `width` is the slab's thickness; on the top edge it only sizes the
/// rings, and the bar's own depth follows from them.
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

    // MARK: Top edge

    /// How far the bar hangs below the display's notch, or below the menu bar:
    /// padding, a ring with its label, padding.
    static var depth: CGFloat { topPadding * 2 + metric.height }

    /// The bar's length for `count` rings, and never less than `minimum`: on a
    /// display with a notch the bar has to be wider than the notch, or the hardware
    /// would stick out either side of the thing that is supposed to be it.
    static func length(count: Int, minimum: CGFloat) -> CGFloat {
        max(topPadding * 2 + contentLength(count: count), minimum)
    }

    private static func contentLength(count: Int) -> CGFloat {
        let rings = CGFloat(max(count, 1))
        return metric.width * rings + gap * (rings - 1)
    }

    /// Distance from the start of a bar of `length` to the centre of the ring at
    /// `index`. The rings sit centred in the bar, so a bar widened to clear the
    /// hardware keeps them in its middle.
    static func gaugeCenterX(index: Int, count: Int, length: CGFloat) -> CGFloat {
        (length - contentLength(count: count)) / 2 + CGFloat(index) * (metric.width + gap) + metric.width / 2
    }
}

struct NotchView: View {
    @ObservedObject var model: OverlayController

    private var alignment: Alignment {
        switch model.placement {
        case .left: return .leading
        case .right: return .trailing
        case .top, .menuBar: return .top
        }
    }

    var body: some View {
        let edge = model.placement
        ZStack(alignment: alignment) {
            if model.notchVisible {
                if edge.isHorizontal { bar(edge) } else { slab(edge) }
            } else {
                Color.clear.contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .contentShape(Rectangle())
        .animation(model.notchVisible ? Motion.appear : Motion.dismiss, value: model.notchVisible)
        .onHover(perform: model.setNotchHover)
        .accessibilityLabel("Agent Notch edge hotspot")
    }

    /// A ring per provider, with fixed spacing rather than Spacers, read from
    /// NotchMetrics so the panel's anchors stay exact at every Dock size.
    private var metrics: some View {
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

    private func slab(_ edge: NotchPlacement) -> some View {
        VStack(spacing: NotchMetrics.gap) { metrics }
            .padding(.vertical, NotchMetrics.topPadding)
            .frame(width: NotchMetrics.width, height: NotchMetrics.height(count: model.providers.count))
            // Clear glass and a light neutral scrim, to sit at the same weight as the
            // Dock on the opposite edge rather than as a heavier, bluer slab.
            .liquidGlass(NotchShape(cornerRadius: NotchMetrics.cornerRadius, edge: edge), tint: Palette.accent, scrim: 0.24, weight: .clear, interactive: true)
            .transition(Motion.pop(tail: TailSide(edge), from: 0.82))
    }

    /// The top edge. The band the display's own notch occupies is a hole in the
    /// screen, not a surface, so the rings start below it; the glass still spans it
    /// so the bar and the hardware read as one shape. The bar is drawn at the same
    /// weight as the side slab, with the notch's own black behind its top band.
    private func bar(_ edge: NotchPlacement) -> some View {
        let inset = model.hardwareNotch?.height ?? 0
        return HStack(spacing: NotchMetrics.gap) { metrics }
            .frame(width: model.topLength, height: NotchMetrics.depth)
            .padding(.top, inset)
            .frame(width: model.topLength, height: model.topDepth, alignment: .bottom)
            .liquidGlass(NotchShape(cornerRadius: NotchMetrics.cornerRadius, edge: edge), tint: Palette.accent, scrim: model.hardwareNotch == nil ? 0.24 : 0.6, weight: .clear, interactive: true)
            .transition(Motion.pop(tail: .top, from: 0.82))
    }
}

private struct NotchMetric: View {
    let plugin: any ProviderPlugin
    let session: AgentSession?
    let gauge: UsageGauge?
    var segments: [UsageGauge?] = []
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
                pressure: gauge?.pressure(at: .now),
                isWorking: session?.state == .working,
                isWaiting: session?.state == .waiting,
                size: NotchMetrics.ring
            )
            if segments.count == 2 {
                // One text, coloured per half, so "100/100" scales down as a unit
                // instead of truncating one side at a narrow Dock width.
                (SplitRing.number(segments[0], unavailable: Palette.tertiaryText)
                    + Text("/").foregroundStyle(Palette.tertiaryText)
                    + SplitRing.number(segments[1], unavailable: Palette.tertiaryText))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 2)
                    .contentTransition(.numericText())
            } else {
                // Even at 60% scale, 100/100/100 needs more than the narrowest notch.
                let busiest = segments.isEmpty ? gauge : segments.compactMap { $0 }.max { $0.percentage < $1.percentage }
                Text(busiest.map { "\(Int($0.percentage))%" } ?? "—")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(busiest.map { Palette.meter(segments.isEmpty ? $0.pressure(at: .now) : $0.percentage) } ?? Palette.tertiaryText)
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
