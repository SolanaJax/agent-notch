import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which must size the panel before
/// SwiftUI lays the card out.
enum PopoutMetrics {
    static let width: CGFloat = 396
    /// Extra width the tail occupies; reclaimed when the card is detached.
    static let tailAllowance: CGFloat = 14
    /// Four logins of three meters each: past their height the meters scroll.
    static let maximumMeters = 12
    static let maximumSessions = 10

    private static let base: CGFloat = 133
    private static let meterRow: CGFloat = 51
    private static let meterGap: CGFloat = 14
    private static let sessionRow: CGFloat = 41
    private static let sessionGap: CGFloat = 2
    private static let overflowRow: CGFloat = 18
    private static let runningRow: CGFloat = 30
    private static let groupHeaderHeight: CGFloat = 17
    /// Two accounts mean twice the meters, so grouped cards use a one-line meter.
    private static let compactMeterRow: CGFloat = 22
    private static let compactMeterGap: CGFloat = 9
    /// A compact meter's forecast line, with the gap above it.
    private static let forecastLine: CGFloat = 13
    private static let forecastGap: CGFloat = 2

    /// The meters' part of the card. `meters` counts rows, so in a grouped card a
    /// spend meter's pace row is one more; `forecasts` counts compact meters with a
    /// forecast line under them.
    static func meterBlock(meters: Int, groups: Int, forecasts: Int = 0) -> CGFloat {
        let meterCount = CGFloat(max(meters, 1))
        guard groups > 1 else { return meterCount * meterRow + (meterCount - 1) * meterGap }
        // Grouped cards are one flat VStack of headers and compact rows, so every
        // child shares the same gap; counting them separately over-allocated.
        let children = CGFloat(groups) + meterCount
        return CGFloat(groups) * groupHeaderHeight + meterCount * compactMeterRow + (children - 1) * compactMeterGap + CGFloat(forecasts) * (forecastLine + forecastGap)
    }

    /// The tallest the meters' part gets. Past it the meters scroll inside it rather
    /// than the card growing or a meter being dropped. It is the height of the
    /// largest card before forecasts, four logins of three meters, which the old
    /// cut at twelve meters held every card to.
    static let maximumMeterBlock = meterBlock(meters: maximumMeters, groups: 4)

    static func height(meters: Int, sessions: Int, overflow: Bool, running: Bool = false, groups: Int = 0, forecasts: Int = 0) -> CGFloat {
        let sessionCount = CGFloat(min(max(sessions, 1), maximumSessions))
        let sessionBlock = sessionCount * sessionRow + (sessionCount - 1) * sessionGap + (overflow ? overflowRow : 0) + (running ? runningRow : 0)
        let meters = min(meterBlock(meters: meters, groups: groups, forecasts: forecasts), maximumMeterBlock)
        return base + meters + sessionBlock
    }

    static let maximumHeight = height(meters: maximumMeters, sessions: maximumSessions, overflow: true, running: true, groups: 4) + tailAllowance

    /// A compact meter gets a forecast line when, as of the snapshot, there is
    /// something to forecast. Judged at the snapshot's time, not the clock's, so the
    /// card and its panel, sized at different moments, always agree on its height.
    static func showsForecastLine(_ gauge: UsageGauge, in snapshot: DashboardSnapshot) -> Bool {
        gauge.forecast(at: snapshot.scannedAt) != nil
    }

    /// What the meters' part is made of: rows, logins, and forecast lines.
    private static func meterLayout(for providerID: String, in snapshot: DashboardSnapshot) -> (rows: Int, groups: Int, forecasts: Int) {
        let quotas = snapshot.quotaGauges(for: providerID)
        let groups = Set(quotas.compactMap(\.groupKey)).count
        guard groups > 1 else { return (quotas.count, 0, 0) }
        let paceRows = quotas.filter { $0.spend != nil }.count
        let forecasts = quotas.filter { showsForecastLine($0, in: snapshot) }.count
        return (quotas.count + paceRows, groups, forecasts)
    }

    /// True when the meters are taller than `maximumMeterBlock` and scroll.
    static func metersScroll(for providerID: String, in snapshot: DashboardSnapshot) -> Bool {
        let layout = meterLayout(for: providerID, in: snapshot)
        return meterBlock(meters: layout.rows, groups: layout.groups, forecasts: layout.forecasts) > maximumMeterBlock
    }

    /// The card body without any tail.
    static func size(for providerID: String, in snapshot: DashboardSnapshot) -> CGSize {
        let layout = meterLayout(for: providerID, in: snapshot)
        let open = snapshot.openSessions(for: providerID).count
        return CGSize(
            width: width - tailAllowance,
            height: height(meters: layout.rows, sessions: min(open, maximumSessions), overflow: open > maximumSessions, running: !snapshot.running(for: providerID).isEmpty, groups: layout.groups, forecasts: layout.forecasts)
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
    /// each workspace row instead. All of them: past `maximumMeterBlock` they scroll.
    private var quotas: [UsageGauge] {
        model.snapshot.quotaGauges(for: plugin.id)
    }

    /// Meters grouped by account, in the order they come, which is alphabetical.
    /// Grouped by the login's id, so two logins with one name are two groups.
    private func meterGroups(for quotas: [UsageGauge]) -> [(key: String?, name: String?, gauges: [UsageGauge])] {
        let keys = quotas.compactMap(\.groupKey)
        guard Set(keys).count > 1 else { return [(nil, nil, quotas)] }
        var order: [String] = []
        for key in keys where !order.contains(key) { order.append(key) }
        return order.map { key in
            let gauges = quotas.filter { $0.groupKey == key }
            return (key, gauges.first?.group ?? key, gauges)
        }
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
        let stale = model.snapshot.staleAccounts(for: plugin.id)
        let open = openSessions
        let tailSide: TailSide? = tailRatio == nil ? nil : tail
        let size = PopoutMetrics.frame(for: plugin.id, in: model.snapshot, tail: tailSide)
        return VStack(alignment: .leading, spacing: 0) {
            // One login has no group header, so its tag sits in the card's.
            header(stale: isGrouped ? nil : quotas.first?.groupKey.flatMap { stale[$0] })
            Group {
                if PopoutMetrics.metersScroll(for: plugin.id, in: model.snapshot) {
                    ScrollView(.vertical) {
                        meters(quotas: quotas, groups: groups, stale: stale)
                    }
                    .frame(height: PopoutMetrics.maximumMeterBlock)
                } else {
                    meters(quotas: quotas, groups: groups, stale: stale)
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

    private func meters(quotas: [UsageGauge], groups: [(key: String?, name: String?, gauges: [UsageGauge])], stale: [String: StaleAccount]) -> some View {
        let isGrouped = groups.count > 1
        return VStack(alignment: .leading, spacing: isGrouped ? 9 : 14) {
            if quotas.isEmpty {
                noQuota
            } else {
                ForEach(groups, id: \.key) { group in
                    // A login whose one meter has no reset, such as an Enterprise
                    // seat's monthly spend, names it in its header, which leaves the
                    // row room for the amounts.
                    let soleWindow = group.gauges.count == 1 && group.gauges[0].spend != nil ? group.gauges.first : nil
                    if let key = group.key, let name = group.name {
                        HStack(spacing: 8) {
                            Text(name.capitalized)
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                .foregroundStyle(Palette.primaryText)
                            staleTag(stale[key])
                            Spacer(minLength: 6)
                            if let soleWindow {
                                Text(soleWindow.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Palette.tertiaryText)
                            }
                        }
                        .frame(height: 17)
                    }
                    ForEach(group.gauges) { gauge in
                        MeterRow(
                            gauge: gauge,
                            compact: isGrouped,
                            amountsOnly: soleWindow != nil,
                            forecastLine: isGrouped && PopoutMetrics.showsForecastLine(gauge, in: model.snapshot)
                        )
                        if isGrouped, let spend = gauge.spend {
                            PaceRow(spend: spend)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Marks a login whose meters are old. A refresh can miss once, to a rate limit,
    /// without that being worth a mark; a quarter of an hour of misses is.
    @ViewBuilder
    private func staleTag(_ old: StaleAccount?) -> some View {
        if let old, Date.now.timeIntervalSince(old.since) > 15 * 60 {
            Text("updated \(old.since.relativeAgentDescription)")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.tertiaryText)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(.white.opacity(0.09), in: Capsule())
                .lineLimit(1)
                .fixedSize()
                .help("No new numbers since \(old.since.formatted(date: .abbreviated, time: .shortened)): \(old.reason).")
        }
    }

    private func header(stale: StaleAccount?) -> some View {
        HStack(spacing: 10) {
            AgentBrandMark(glyph: plugin.glyphPathData, name: plugin.displayName, size: 19, color: Palette.primaryText)
            Text("\(plugin.displayName) Usage")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(Palette.primaryText)
            staleTag(stale)
            extrasTag
            outageTag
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

    /// Marks a problem with the opt-in status line or events, such as the helper gone
    /// after the app moved. Pressing it opens Settings, where Repair is.
    @ViewBuilder
    private var extrasTag: some View {
        let problems = plugin.id == "claude" ? model.integrationProblems : []
        if !problems.isEmpty {
            Text("needs repair")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.warn)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(.white.opacity(0.09), in: Capsule())
                .lineLimit(1)
                .fixedSize()
                .help(problems.joined(separator: "\n"))
                .pressToActivate(model.showSettings)
        }
    }

    /// The provider's own status page says a part of the service is not working.
    /// Shown only while outage marks are on.
    @ViewBuilder
    private var outageTag: some View {
        if let outage = model.outages[plugin.id] {
            Text(verbatim: outage.text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(outage.level >= .partial ? Palette.critical : Palette.warn)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(.white.opacity(0.09), in: Capsule())
                .lineLimit(1)
                .fixedSize()
                .help("From \(plugin.displayName)'s public status page.")
        }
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
            runningSessions
        }
    }

    /// Opens the list of every running process, including the ones the card folded away.
    @ViewBuilder
    private var runningSessions: some View {
        let running = model.snapshot.running(for: plugin.id).count
        let background = model.snapshot.background(for: plugin.id).count
        if running > 0 {
            HoverRow(action: model.showRunningSessions) {
                HStack(spacing: 8) {
                    Image(systemName: "memorychip")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Palette.tertiaryText)
                    Text("Running sessions")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Palette.secondaryText)
                    Spacer(minLength: 6)
                    Text(background > 0 ? "\(background) in the background" : "\(running) running")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(background > 0 ? Palette.warn : Palette.tertiaryText)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.tertiaryText)
                }
                .frame(height: 16)
            }
            .help("See every running session and end the ones you no longer need")
            .padding(.top, 4)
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
        if session.isBackground { return "moon.stars" }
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
        [session.title, session.shortModelName, context.map { "\($0.detail) context" }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var body: some View {
        rowContent
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .pressToActivate(onSelect)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.14), value: hovering)
            .help(session.isBackground ? "\(session.workspaceName), running in the background" : "Focus \(session.workspaceName) in \(hostName)")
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
    /// The compact row shows the amounts in place of the name, which its group's header carries.
    var amountsOnly = false
    /// The compact row has a line under it for its forecast. Decided by the card,
    /// which sizes itself to match: `PopoutMetrics.showsForecastLine`.
    var forecastLine = false

    static let forecastExplanation = "Use so far in this window, kept up at the same rate until it resets. An estimate: it changes as the pace does."

    var body: some View {
        if compact { compactBody } else { fullBody }
    }

    /// One line: name, bar, percentage, and the forecast under it when it has one.
    /// Used when several accounts multiply the meters.
    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            compactLine
            if forecastLine {
                // Read at the clock's time; if the card was sized for a forecast that
                // has since gone quiet, the line stays, empty, until the next scan.
                let forecast = gauge.forecast(at: .now)
                Text(forecast?.text ?? "")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(forecast?.isShort == true ? Palette.critical : Palette.secondaryText)
                    .lineLimit(1)
                    .padding(.leading, 2)
                    .frame(height: 13)
                    .help(Self.forecastExplanation)
            }
        }
    }

    private var compactLine: some View {
        HStack(spacing: 10) {
            Text(amountsOnly ? gauge.detail : gauge.label)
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
                Text(gauge.resetsAt.map(\.resetDescription) ?? gauge.detail)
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
                if let spend = gauge.spend {
                    Spacer(minLength: 6)
                    Text(spend.paceText)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Palette.meter(gauge.pressure(at: .now)))
                        .lineLimit(1)
                        .help(PaceRow.explanation)
                } else if let forecast = gauge.forecast(at: .now) {
                    Spacer(minLength: 6)
                    Text(forecast.text)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Palette.meter(gauge.pressure(at: .now)))
                        .lineLimit(1)
                        .help(Self.forecastExplanation)
                }
            }
        }
        .animation(.spring(response: 0.55, dampingFraction: 0.88), value: gauge.percentage)
    }
}

/// Where a monthly spend cap is heading, under its meter and on the same scale, so
/// a month that will overrun the cap shows while little of it is spent.
private struct PaceRow: View {
    let spend: Spend

    static let explanation = "This month's spend so far, kept up at the same rate until the month ends. The cap resets at 00:00 UTC on the 1st."

    var body: some View {
        let pace = spend.pace
        HStack(spacing: 10) {
            Text(spend.paceText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(pace?.capReachedAt == nil ? Palette.secondaryText : Palette.critical)
                .lineLimit(1)
                .padding(.leading, 2)
            Spacer(minLength: 6)
            MeterBar(percentage: min(pace?.percentage ?? 0, 100), height: 5)
                .frame(width: 84)
            Text(pace.map { "\(Int($0.percentage))%" } ?? "—")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(pace.map { Palette.meter($0.percentage) } ?? Palette.tertiaryText)
                .contentTransition(.numericText())
                .frame(width: 42, alignment: .trailing)
        }
        .frame(height: 22)
        .help(Self.explanation)
    }
}

extension Forecast {
    /// Where the window is heading, as the card and the notice say it.
    var text: String {
        switch self {
        case .lastsUntilReset: return "Lasts until reset"
        case .limitReached: return "Limit reached"
        // The reading is still fresh, but the moment it pointed to has passed.
        case .runsOut(let at): return at.timeIntervalSinceNow > 0 ? "Runs out in \(at.resetCountdown)" : "About to run out"
        }
    }

    /// The limit is reached before the reset, or already has been.
    var isShort: Bool { self != .lastsUntilReset }
}

extension Spend {
    /// Where the month is heading, as the card says it.
    var paceText: String {
        guard let pace else { return "Too early to project" }
        guard let reached = pace.capReachedAt else { return "On track for \(formatted(pace.projected.rounded()))" }
        return reached <= asOf ? "Cap reached" : "Hits the cap \(reached.formatted(.dateTime.month(.abbreviated).day()))"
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
