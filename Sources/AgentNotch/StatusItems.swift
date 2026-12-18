import AgentNotchCore
import AppKit
import SwiftUI

/// One menu bar item per enabled provider, for the menu bar placement. Each item
/// hosts the same ring the notch draws, at menu bar size, with the session-window
/// percentage beside it. A left click opens the provider's card below the item; a
/// right click opens the controls menu.
@MainActor
final class StatusItemController {
    private var items: [String: NSStatusItem] = [:]
    private weak var model: OverlayController?

    func sync(providers: [any ProviderPlugin], model: OverlayController, showPercentage: Bool) {
        self.model = model
        let wanted = providers.map(\.id)
        for id in items.keys where !wanted.contains(id) {
            if let item = items.removeValue(forKey: id) { NSStatusBar.system.removeStatusItem(item) }
        }
        // The status bar places a new item left of the existing ones, so creating in
        // reverse keeps the first provider leftmost. That only holds when all are
        // created together; a provider enabled later is rebuilt with the others.
        if !items.isEmpty, providers.contains(where: { items[$0.id] == nil }) { removeAll() }
        for plugin in providers.reversed() where items[plugin.id] == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            guard let button = item.button else {
                NSStatusBar.system.removeStatusItem(item)
                continue
            }
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "\(plugin.displayName) usage"
            let host = PassthroughHostingView(rootView: MenuBarItemView(plugin: plugin, model: model))
            host.autoresizingMask = [.width, .height]
            button.addSubview(host)
            items[plugin.id] = item
        }
        for (id, item) in items {
            let width = MenuBarItemView.width(label: showPercentage ? MenuBarItemView.label(for: id, in: model.snapshot) : nil)
            item.length = width
            item.button?.subviews.first?.frame = NSRect(x: 0, y: 0, width: width, height: item.button?.bounds.height ?? 22)
        }
    }

    func removeAll() {
        for item in items.values { NSStatusBar.system.removeStatusItem(item) }
        items.removeAll()
    }

    /// The item's button in screen coordinates, for anchoring a card or notice.
    func buttonFrame(for providerID: String) -> NSRect? {
        guard let button = items[providerID]?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    var firstButtonFrame: NSRect? {
        items.values.compactMap { item -> NSRect? in
            guard let button = item.button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }.min { $0.minX < $1.minX }
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        guard let providerID = items.first(where: { $0.value.button === sender })?.key, let model else { return }
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            model.presentControls(for: event, in: sender)
            return
        }
        model.toggleMenuBarPopout(for: providerID)
    }
}

/// Lets the status bar button underneath receive every click and the highlight.
private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct MenuBarItemView: View {
    let plugin: any ProviderPlugin
    @ObservedObject var model: OverlayController

    static let ringSize: CGFloat = 16
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    /// The status bar already leaves a gap between items, so the item adds almost none.
    private static let spacing: CGFloat = 2
    private static let sidePadding: CGFloat = 1

    /// The text beside the ring: one percentage, or one number per login when there
    /// are two, in the same order as the ring's halves.
    static func label(for providerID: String, in snapshot: DashboardSnapshot) -> String {
        let segments = snapshot.headlineSegments(for: providerID)
        if segments.count == 2 { return "\(Int(segments[0].percentage))/\(Int(segments[1].percentage))" }
        return snapshot.headlineGauge(for: providerID).map { "\(Int($0.percentage))%" } ?? "—"
    }

    /// Sized to the text it shows, so a two-digit reading is not padded out for a
    /// three-digit one that may never come.
    static func width(label: String?) -> CGFloat {
        let text = label.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + spacing } ?? 0
        return ringSize + text + sidePadding * 2
    }

    private var label: Color { Color(nsColor: .labelColor) }

    var body: some View {
        let session = model.snapshot.activeSession(for: plugin.id)
        let gauge = model.snapshot.headlineGauge(for: plugin.id)
        let segments = model.snapshot.headlineSegments(for: plugin.id)
        let selected = model.selectedProviderID == plugin.id && model.placement == .menuBar
        HStack(spacing: Self.spacing) {
            MenuBarRing(
                glyph: plugin.glyphPathData,
                name: plugin.displayName,
                segments: segments,
                percentage: gauge?.percentage,
                pressure: gauge?.pressure(at: .now),
                isWorking: session?.state == .working,
                isWaiting: session?.state == .waiting,
                size: Self.ringSize,
                label: label
            )
            if model.settings.notch.menuBarPercentage {
                text(segments: segments, gauge: gauge)
                    .font(Font(Self.font))
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, Self.sidePadding)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(label.opacity(selected ? 0.14 : 0)).padding(.horizontal, -3).padding(.vertical, 3))
        .accessibilityLabel("\(plugin.displayName) usage")
    }

    /// Two logins read as two coloured numbers, like the notch; one login as its percentage.
    private func text(segments: [UsageGauge], gauge: UsageGauge?) -> Text {
        if segments.count == 2 {
            let a = segments[0], b = segments[1]
            return Text("\(Int(a.percentage))").foregroundStyle(Palette.meter(a.pressure(at: .now)))
                + Text("/").foregroundStyle(label.opacity(0.45))
                + Text("\(Int(b.percentage))").foregroundStyle(Palette.meter(b.pressure(at: .now)))
        }
        return Text(gauge.map { "\(Int($0.percentage))%" } ?? "—").foregroundStyle(label)
    }
}

/// The notch ring redrawn for 16 points in the menu bar. No glow, no backdrop, no
/// inner ring: at this size those read as smudges. Quota is a thin arc on the ring,
/// split into two halves when there are two logins, working is a short bright arc
/// travelling around the same ring, and waiting is a small amber dot at the top
/// right with the glyph turned amber.
private struct MenuBarRing: View {
    let glyph: String
    let name: String
    var segments: [UsageGauge] = []
    let percentage: Double?
    var pressure: Double?
    let isWorking: Bool
    let isWaiting: Bool
    let size: CGFloat
    let label: Color

    private var lineWidth: CGFloat { max(size * 0.11, 1.8) }
    private var value: Double { percentage ?? 0 }
    private var tint: Color { percentage == nil ? label.opacity(0.35) : Palette.meter(pressure ?? value) }
    private var track: Color { label.opacity(0.18) }

    /// One half of a split ring. Both halves fill downward from twelve o'clock, the
    /// leading one anticlockwise, so they mirror around the divide.
    @ViewBuilder
    private func half(_ gauge: UsageGauge, leading: Bool) -> some View {
        let gap = 0.045
        let percent = gauge.percentage
        let fraction = max(0, min(percent, 100)) / 100 * (0.5 - gap * 2)
        ZStack {
            Circle()
                .trim(from: leading ? 0.5 + gap : gap, to: leading ? 1 - gap : 0.5 - gap)
                .stroke(track, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Circle()
                .trim(from: leading ? 1 - gap - fraction : gap, to: leading ? 1 - gap : gap + fraction)
                .stroke(Palette.meter(gauge.pressure(at: .now)), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .animation(.spring(response: 0.6, dampingFraction: 0.85), value: percent)
        }
        .rotationEffect(.degrees(-90))
    }

    var body: some View {
        ZStack {
            if segments.count == 2 {
                half(segments[0], leading: true)
                half(segments[1], leading: false)
            } else {
                Circle()
                    .stroke(track, lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: value / 100)
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.spring(response: 0.6, dampingFraction: 0.85), value: value)
            }
            if isWorking {
                // The stroke sits half outside the ring's frame, and the picture that
                // is turned shows nothing past its own edge, so it is taken a line
                // width larger all round.
                Spinning {
                    Circle()
                        .trim(from: 0, to: 0.18)
                        .stroke(
                            AngularGradient(colors: [label.opacity(0), label], center: .center, startAngle: .degrees(0), endAngle: .degrees(65)),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .padding(lineWidth)
                }
                .padding(-lineWidth)
            }
            AgentBrandMark(glyph: glyph, name: name, size: size * 0.5, color: isWaiting ? Palette.warn : label)
            if isWaiting {
                Circle()
                    .fill(Palette.warn)
                    .frame(width: size * 0.3, height: size * 0.3)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor).opacity(0.9), lineWidth: 1))
                    .offset(x: size * 0.36, y: -size * 0.36)
            }
        }
        .frame(width: size, height: size)
    }
}
