import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which must size the panel before
/// SwiftUI lays the card out.
enum PopoutMetrics {
    static let width: CGFloat = 396
    /// Extra width the tail occupies; reclaimed when the card is detached.
    static let tailAllowance: CGFloat = 14
    static let maximumMeters = 6
    static let maximumSessions = 5

    private static let base: CGFloat = 133
    private static let meterRow: CGFloat = 51
    private static let meterGap: CGFloat = 14
    private static let sessionRow: CGFloat = 41
    private static let sessionGap: CGFloat = 2
    private static let overflowRow: CGFloat = 18
    private static let groupHeaderHeight: CGFloat = 17
    /// Two accounts mean twice the meters, so grouped cards use a one-line meter.
    private static let compactMeterRow: CGFloat = 22
    private static let compactMeterGap: CGFloat = 9

    static func height(meters: Int, sessions: Int, overflow: Bool, groups: Int = 0) -> CGFloat {
        let meterCount = CGFloat(min(max(meters, 1), maximumMeters))
        let sessionCount = CGFloat(min(max(sessions, 1), maximumSessions))
        let sessionBlock = sessionCount * sessionRow + (sessionCount - 1) * sessionGap + (overflow ? overflowRow : 0)
        guard groups > 1 else {
            return base + meterCount * meterRow + (meterCount - 1) * meterGap + sessionBlock
        }
        // Grouped cards are one flat VStack of headers and compact rows, so every
        // child shares the same gap; counting them separately over-allocated.
        let children = CGFloat(groups) + meterCount
        return base + CGFloat(groups) * groupHeaderHeight + meterCount * compactMeterRow + (children - 1) * compactMeterGap + sessionBlock
    }

    static let maximumHeight = height(meters: maximumMeters, sessions: maximumSessions, overflow: true, groups: 2) + tailAllowance

    /// The card body without any tail.
    static func size(for providerID: String, in snapshot: DashboardSnapshot) -> CGSize {
        let quotas = Array(snapshot.quotaGauges(for: providerID).prefix(maximumMeters))
        let groups = Set(quotas.compactMap(\.group)).count
        let open = snapshot.openSessions(for: providerID).count
        return CGSize(
            width: width - tailAllowance,
            height: height(meters: quotas.count, sessions: min(open, maximumSessions), overflow: open > maximumSessions, groups: groups > 1 ? groups : 0)
        )
    }

    /// Single source of truth for the card's frame, tail included. The view and
    /// `OverlayController` must agree exactly, or part of the card falls outside the
    /// panel's clip, where it renders but cannot be clicked. Nil tail: detached.
    static func frame(for providerID: String, in snapshot: DashboardSnapshot, tail: TailSide?) -> CGSize {
        var size = size(for: providerID, in: snapshot)
        switch tail {
        case .leading, .trailing: size.width += tailAllowance
        case .top: size.height += tailAllowance
        case nil: break
        }
        return size
    }
}

struct AgentPopoverView: View {
    @ObservedObject var model: OverlayController

    var body: some View {
        Group {
            if let providerID = model.selectedProviderID, let plugin = model.plugin(providerID) {
                ProviderPopout(plugin: plugin, tailRatio: model.popoutTailRatio, tail: model.tail, model: model)
                    .id(providerID)
                    .transition(model.popoutIsSwitching ? .opacity : Motion.pop(tail: model.tail, from: 0.92))
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.tail == .leading ? .leading : model.tail == .trailing ? .trailing : .top)
        .contentShape(Rectangle())
        .animation(
            model.selectedProviderID == nil ? Motion.dismiss
                : model.popoutIsSwitching ? .easeInOut(duration: 0.2)
                : Motion.appear,
            value: model.selectedProviderID
        )
        .onHover(perform: model.setPopoutHover)
    }
}

/// A provider card. `tailRatio` is nil when the card has been detached into its own
/// floating window, where there is no gauge to point at.
struct ProviderPopout: View {
    let plugin: any ProviderPlugin
    var tailRatio: CGFloat?
    var tail: TailSide = .leading
    @ObservedObject var model: OverlayController
    var detached = false

    private var tint: Color { Palette.color(plugin.accent) }

    /// Only account-wide meters belong here. Context is per session and is shown on
    /// each workspace row instead.
    private var quotas: [UsageGauge] {
        Array(model.snapshot.quotaGauges(for: plugin.id).prefix(PopoutMetrics.maximumMeters))
    }

    /// Meters grouped by account, in the order the accounts were discovered.
    private func meterGroups(for quotas: [UsageGauge]) -> [(name: String?, gauges: [UsageGauge])] {
        let names = quotas.compactMap(\.group)
        guard Set(names).count > 1 else { return [(nil, quotas)] }
        var order: [String] = []
        for name in names where !order.contains(name) { order.append(name) }
        return order.map { name in (name, quotas.filter { $0.group == name }) }
    }

    private var openSessions: [AgentSession] { model.snapshot.openSessions(for: plugin.id) }

    var body: some View {
        // Relative labels ("3m ago", reset countdowns) tick on this schedule. Data
        // changes publish through the snapshot, so nothing else needs a clock.
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            card
        }
    }

    private var card: some View {
        let quotas = self.quotas
        let groups = meterGroups(for: quotas)
        let isGrouped = groups.count > 1
        let open = openSessions
        let tailSide: TailSide? = tailRatio == nil ? nil : tail
        let size = PopoutMetrics.frame(for: plugin.id, in: model.snapshot, tail: tailSide)
        return VStack(alignment: .leading, spacing: 0) {
            header
            VStack(alignment: .leading, spacing: isGrouped ? 9 : 14) {
                if quotas.isEmpty {
                    noQuota
                } else {
                    ForEach(groups, id: \.name) { group in
                        if let name = group.name {
                            HStack(spacing: 8) {
                                Text(name.capitalized)
                                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(Palette.primaryText)
                                Spacer(minLength: 6)
                            }
                            .frame(height: 17)
                        }
                        ForEach(group.gauges) { gauge in
                            MeterRow(gauge: gauge, compact: isGrouped)
                        }
                    }
                }
            }
            .padding(.top, 18)
            Spacer(minLength: 0)
            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 1)
                .padding(.vertical, 17)
            workspaces(open: open)
        }
        .padding(.leading, tailSide == .leading ? 20 + PopoutMetrics.tailAllowance : 20)
        .padding(.trailing, tailSide == .trailing ? 20 + PopoutMetrics.tailAllowance : 20)
        .padding(.top, tailSide == .top ? 18 + PopoutMetrics.tailAllowance : 18)
        .padding(.bottom, 18)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .liquidGlass(CardShape(tailRatio: tailRatio, tail: tail), tint: tint, scrim: 0.46)
    }

    private var header: some View {
        HStack(spacing: 10) {
            AgentBrandMark(glyph: plugin.glyphPathData, name: plugin.displayName, size: 19, color: Palette.primaryText)
            Text("\(plugin.displayName) Usage")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(Palette.primaryText)
            Spacer(minLength: 8)
            CardControl(symbol: "gearshape", help: "Settings", action: model.showSettings)
            if !detached {
                CardControl(symbol: "macwindow.on.rectangle", help: "Open in a floating window") {
                    model.detach(plugin.id)
                }
                CardControl(
                    symbol: model.isPinned ? "pin.fill" : "pin",
                    help: model.isPinned ? "Unpin" : (model.placement == .menuBar ? "Keep this card open" : "Keep the notch open"),
                    active: model.isPinned,
                    action: model.togglePin
                )
            }
        }
        .frame(height: 22)
    }

    private var noQuota: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "clock.badge.questionmark")
                .font(.system(size: 14))
                .foregroundStyle(Palette.tertiaryText)
            VStack(alignment: .leading, spacing: 3) {
                Text("No subscription quota available")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                Text(model.snapshot.quotaNote(for: plugin.id, unavailableText: plugin.quotaUnavailableText) ?? plugin.quotaUnavailableText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 51, alignment: .leading)
    }

    @ViewBuilder
    private func workspaces(open: [AgentSession]) -> some View {
        let shown = Array(open.prefix(PopoutMetrics.maximumSessions))
        let overflow = max(open.count - PopoutMetrics.maximumSessions, 0)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("OPEN SESSIONS")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.7)
                    .foregroundStyle(Palette.tertiaryText)
                Spacer(minLength: 6)
                if !open.isEmpty {
                    Text("\(open.count)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(Palette.tertiaryText)
                }
            }
            .frame(height: 14)
            .padding(.bottom, 8)

            if shown.isEmpty {
                unmatched
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shown) { session in
                        SessionRow(session: session) { model.focus(session) }
                    }
                    if overflow > 0 {
                        Text("+\(overflow) more open")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Palette.tertiaryText)
                            .frame(height: 14)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var unmatched: some View {
        if model.accessibilityGranted {
            Text("No \(plugin.displayName) session is running.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.secondaryText)
                .frame(height: 41, alignment: .leading)
        } else {
            HoverRow(action: model.requestAccessibility) {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(tint)
                    Text("Enable window access")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Palette.primaryText)
                    Spacer(minLength: 6)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
            .frame(height: 41)
        }
    }
}

/// One open session: where it runs, its name, its own context pressure, the model
/// driving it, and when it last moved.
private struct SessionRow: View {
    let session: AgentSession
    let onSelect: () -> Void
    @State private var hovering = false

    private var isWorking: Bool { session.state == .working }
    private var isWaiting: Bool { session.state == .waiting }
    private var context: UsageGauge? { session.contextGauge }

    private var statusColor: Color {
        isWaiting ? Palette.warn : isWorking ? Palette.good : Color.white.opacity(0.28)
    }

    private var sourceSymbol: String {
        switch session.source {
        case .editor: return "macwindow"
        case .terminal: return "terminal"
        case .unknown: return "questionmark.app"
        }
    }

    private var hostName: String {
        session.window?.applicationName ?? (session.source == .terminal ? "the terminal" : "the editor")
    }

    private var subtitle: String {
        [session.shortModelName, context.map { "\($0.detail) context" }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var body: some View {
        rowContent
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .pressToActivate(onSelect)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.14), value: hovering)
            .help("Focus \(session.workspaceName) in \(hostName)")
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 5, height: 5)
                Image(systemName: sourceSymbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Palette.tertiaryText)
                Text(session.workspaceName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let account = session.account {
                    Text(account)
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.3)
                        .foregroundStyle(Palette.tertiaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(.white.opacity(0.09), in: Capsule())
                        .fixedSize()
                }
                Spacer(minLength: 6)
                Text(isWaiting ? "needs you" : isWorking ? "working" : session.lastActive.relativeAgentDescription)
                    .font(.system(size: 11, weight: isWorking || isWaiting ? .bold : .medium))
                    .foregroundStyle(isWaiting ? Palette.warn : isWorking ? Palette.good : Palette.secondaryText)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text(subtitle.isEmpty ? "no usage reported" : subtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Palette.tertiaryText)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let context {
                    Text("\(Int(context.percentage))%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Palette.meter(context.percentage))
                        .contentTransition(.numericText())
                }
            }
            .padding(.leading, 13)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(hovering ? 0.10 : 0)))
        .padding(.horizontal, -9)
    }
}

/// Small square control in a card header.
struct CardControl: View {
    let symbol: String
    let help: String
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(active ? Palette.accent : .white.opacity(hovering ? 0.9 : 0.45))
            .frame(width: 22, height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(hovering || active ? 0.12 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onTapGesture(perform: action)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.14), value: hovering)
            .help(help)
    }
}

private struct MeterRow: View {
    let gauge: UsageGauge
    var compact = false

    var body: some View {
        if compact { compactBody } else { fullBody }
    }

    /// One line: name, bar, percentage. Used when several accounts multiply the meters.
    private var compactBody: some View {
        HStack(spacing: 10) {
            Text(gauge.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.secondaryText)
                .lineLimit(1)
                .padding(.leading, 2)
            Spacer(minLength: 6)
            if let reset = gauge.resetsAt {
                Text(reset.resetCountdown)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Palette.tertiaryText)
                    .lineLimit(1)
            }
            MeterBar(percentage: gauge.percentage, height: 5)
                .frame(width: 84)
            Text("\(Int(gauge.percentage))%")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(Palette.meter(gauge.percentage))
                .contentTransition(.numericText())
                .frame(width: 42, alignment: .trailing)
        }
        .frame(height: 22)
        .help(gauge.detail)
        .animation(.spring(response: 0.55, dampingFraction: 0.88), value: gauge.percentage)
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(gauge.label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(gauge.resetsAt.map { "resets in \($0.resetCountdown)" } ?? gauge.detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }
            MeterBar(percentage: gauge.percentage)
            HStack(spacing: 6) {
                Text("\(Int(gauge.percentage))% Used")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .contentTransition(.numericText())
                if gauge.isEstimated {
                    Text("estimate")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.tertiaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(.white.opacity(0.08), in: Capsule())
                }
            }
        }
        .animation(.spring(response: 0.55, dampingFraction: 0.88), value: gauge.percentage)
    }
}

/// Fires on mouse-down rather than on a completed click.
///
/// A `Button` needs the press and the release to land on the same live view. The
/// session you are currently working in rewrites its transcript every second or
/// two, which republishes the snapshot and rebuilds its row, often between the two
/// halves of a click, silently cancelling it.
struct PressToActivate: ViewModifier {
    let action: () -> Void
    @State private var lastFired = Date.distantPast

    func body(content: Content) -> some View {
        content.gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    // A press streams many changes, so it needs a guard to fire once.
                    // A timestamp rather than a latch: the busy row's gesture is torn
                    // down before `onEnded` arrives, and a latch then swallowed every
                    // later click on that one row.
                    guard Date.now.timeIntervalSince(lastFired) > 0.4 else { return }
                    lastFired = .now
                    action()
                }
                .onEnded { _ in lastFired = .distantPast }
        )
    }
}

extension View {
    func pressToActivate(_ action: @escaping () -> Void) -> some View {
        modifier(PressToActivate(action: action))
    }
}

/// Row that lifts on hover. A non-activating panel gets no system highlight, so
/// the affordance is drawn here.
struct HoverRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(hovering ? 0.10 : 0)))
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -9)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
    }
}
