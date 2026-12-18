import Foundation

public struct LiveUsage: Sendable, Equatable, Codable {
    public var gauges: [UsageGauge] = []
    public var fetchedAt: Date?
    /// Why there are no gauges, in words the card can show verbatim.
    public var note: String?
    /// Accounts whose meters were kept from an earlier refresh because the latest
    /// got nothing for them, by account id.
    public var stale: [String: StaleAccount]?

    public init(gauges: [UsageGauge] = [], fetchedAt: Date? = nil, note: String? = nil, stale: [String: StaleAccount]? = nil) {
        self.gauges = gauges
        self.fetchedAt = fetchedAt
        self.note = note
        self.stale = stale
    }

    public var isEmpty: Bool { gauges.isEmpty }
}

public struct StaleAccount: Sendable, Equatable, Codable {
    /// Why the refresh got nothing, such as an expired token.
    public let reason: String
    /// When the meters shown were read.
    public let since: Date

    public init(reason: String, since: Date) {
        self.reason = reason
        self.since = since
    }
}

public struct ProviderUsage: Sendable, Hashable {
    public let gauges: [UsageGauge]
    public let lastActive: Date
}

public struct DashboardSnapshot: Sendable {
    public let sessions: [AgentSession]
    /// Meters are deliberately separate from `sessions`: usage can still be useful when
    /// no open window has been matched to a session.
    public let usage: [String: ProviderUsage]
    public let scannedAt: Date
    /// When each provider's local usage cache was last written, whether or not it was
    /// fresh enough to use. Lets the card explain a missing quota instead of showing none.
    public let cachedQuotaFetchedAt: [String: Date]
    /// Account quota read from each vendor's usage endpoint. Preferred over anything
    /// local, because only the vendor knows the real subscription window.
    public let live: [String: LiveUsage]
    /// Accounts found on this machine, in display order.
    public let accounts: [ProviderAccount]
    /// How long an idle session stays on the card after its last record.
    public let openSessionHorizon: TimeInterval
    /// Editor processes due to be ended. Empty unless that is turned on.
    public let lingering: [LingeringProcess]
    /// Every session with a live process of its own, on the card or not.
    public let running: [RunningSession]
    /// Sessions the scan found linked to more than one live process, as when a
    /// conversation is resumed while an earlier process for it still runs. Taken
    /// before `running` leaves any of them out, so the approval gate can tell that
    /// which process asked is not known, whatever `running` lists.
    public let sharedSessions: Set<String>

    public init(
        sessions: [AgentSession],
        usageSource: [AgentSession]? = nil,
        scannedAt: Date,
        cachedQuotaFetchedAt: [String: Date] = [:],
        live: [String: LiveUsage] = [:],
        accounts: [ProviderAccount] = [],
        openSessionHorizon: TimeInterval = StateThresholds().openSessionHorizon,
        lingering: [LingeringProcess] = [],
        running: [RunningSession] = [],
        sharedSessions: Set<String> = []
    ) {
        self.sessions = sessions
        self.scannedAt = scannedAt
        self.openSessionHorizon = openSessionHorizon
        self.lingering = lingering
        self.running = running
        self.sharedSessions = sharedSessions
        self.cachedQuotaFetchedAt = cachedQuotaFetchedAt
        self.live = live
        self.accounts = accounts
        let source = usageSource ?? sessions
        var computed: [String: ProviderUsage] = [:]
        for providerID in Set(source.map(\.providerID)) {
            let providerSessions = source.filter { $0.providerID == providerID }.sorted { $0.lastActive > $1.lastActive }
            guard let mostRecent = providerSessions.first else { continue }
            var includedIDs = Set<String>()
            let gauges = providerSessions.flatMap(\.gauges).filter { includedIDs.insert($0.id).inserted }
            computed[providerID] = ProviderUsage(gauges: gauges, lastActive: mostRecent.lastActive)
        }
        usage = computed
    }

    public static let empty = DashboardSnapshot(sessions: [], scannedAt: .now)

    /// Everything the views draw, compared without `scannedAt`, so an unchanged
    /// scan can skip publishing and the hidden panels stay quiet. Its month counts:
    /// a spend cap read last month shows as reset in this one.
    public func isEquivalent(to other: DashboardSnapshot) -> Bool {
        Spend.month(of: scannedAt) == Spend.month(of: other.scannedAt)
            && sessions == other.sessions
            && usage == other.usage
            && cachedQuotaFetchedAt == other.cachedQuotaFetchedAt
            && live == other.live
            && accounts == other.accounts
            && openSessionHorizon == other.openSessionHorizon
            && running == other.running
            && sharedSessions == other.sharedSessions
    }

    public func sessions(for providerID: String) -> [AgentSession] {
        sessions.filter { $0.providerID == providerID }
    }

    /// A session that needs the user outranks one that is merely busy.
    public func activeSession(for providerID: String) -> AgentSession? {
        let providerSessions = sessions(for: providerID)
        return providerSessions.first(where: { $0.state == .waiting })
            ?? providerSessions.first(where: { $0.state == .working })
            ?? providerSessions.first
    }

    /// One row per open session: those working or waiting first, alphabetical by
    /// folder so a row stays where it is while every update lands, then idle ones,
    /// newest first. A session with a known process is its own row, so two agents in
    /// one folder are two rows. A session with no process is one row per workspace
    /// and source: a workspace usually has many transcripts (resumed sessions,
    /// separate runs), only the most recent represents it, and none of them is listed
    /// beside a live process in the same folder, which is the newer evidence of what
    /// is open there. An editor session and a terminal session in the same folder are
    /// two rows.
    /// An idle session drops off once it has been silent for `openSessionHorizon`;
    /// one that is working, or waiting for the user, is listed however old it is. A
    /// session the process table calls closed drops off at once.
    public func openSessions(for providerID: String, now: Date = .now) -> [AgentSession] {
        let open = sessions(for: providerID)
            .filter { !$0.isClosed }
            .filter { $0.state != .idle || now.timeIntervalSince($0.lastActive) < openSessionHorizon }
            .sorted { $0.lastActive > $1.lastActive }
        let claimed = Set(open.filter { $0.processIdentifier != nil && !$0.isBackground }.map(Self.workspaceKey))
        var seen = Set<String>()
        return open
            .filter { session in
                // A background session is its own row: several can share a folder, and
                // one that has finished has no process to tell it apart by.
                if session.isBackground { return seen.insert("background:\(session.id)").inserted }
                if let pid = session.processIdentifier { return seen.insert("pid:\(pid)").inserted }
                let key = Self.workspaceKey(session)
                return !claimed.contains(key) && seen.insert(key).inserted
            }
            .sorted { lhs, rhs in
                let lhsBusy = lhs.state != .idle
                let rhsBusy = rhs.state != .idle
                guard lhsBusy == rhsBusy else { return lhsBusy }
                return lhsBusy ? Self.alphabetical(lhs, rhs) : lhs.lastActive > rhs.lastActive
            }
    }

    /// By folder name, then path and account, then session id, so two sessions in one
    /// folder also keep their order.
    private static func alphabetical(_ lhs: AgentSession, _ rhs: AgentSession) -> Bool {
        let keys = [
            (lhs.workspaceName, rhs.workspaceName),
            (lhs.standardizedCWD, rhs.standardizedCWD),
            (lhs.account ?? "", rhs.account ?? ""),
            (lhs.id, rhs.id)
        ]
        for (left, right) in keys {
            let order = left.localizedStandardCompare(right)
            if order != .orderedSame { return order == .orderedAscending }
        }
        return false
    }

    public func running(for providerID: String) -> [RunningSession] {
        running.filter { $0.session.providerID == providerID }
    }

    /// Running sessions that are not a row on the card: conversations an editor
    /// switched away from, and sessions idle past `openSessionHorizon`.
    public func background(for providerID: String, now: Date = .now) -> [RunningSession] {
        let rows = openSessions(for: providerID, now: now)
        let rowPIDs = Set(rows.compactMap(\.processIdentifier))
        // A folded-away session can still be its folder's idle row, without its pid.
        let pidlessRows = Set(rows.filter { $0.processIdentifier == nil }.map(\.id))
        return running(for: providerID).filter { !rowPIDs.contains($0.process.pid) && !pidlessRows.contains($0.session.id) }
    }

    /// The same, for every provider.
    public func background(now: Date = .now) -> [RunningSession] {
        Set(running.map(\.session.providerID)).flatMap { background(for: $0, now: now) }
    }

    private static func workspaceKey(_ session: AgentSession) -> String {
        "\(session.source.rawValue):\(session.standardizedCWD)"
    }

    public func gauges(for providerID: String) -> [UsageGauge] {
        usage[providerID]?.gauges ?? []
    }

    /// Account-wide meters only. Context belongs to a single session, so it is shown
    /// per workspace rather than merged into one misleading top-level number.
    /// Live vendor data wins; the local transcript/cache values are the fallback.
    public func quotaGauges(for providerID: String) -> [UsageGauge] {
        let liveGauges = live[providerID]?.gauges ?? []
        let source = liveGauges.isEmpty ? gauges(for: providerID).filter { $0.id.hasPrefix("quota") } : liveGauges
        return Self.byAccount(currentlyNamed(source, providerID: providerID)).map { $0.rolledOver(at: scannedAt) }
    }

    /// Meters under each login's name as it is now: the name is only for drawing,
    /// and a meter read before a rename keeps its login.
    private func currentlyNamed(_ gauges: [UsageGauge], providerID: String) -> [UsageGauge] {
        let tracked = accounts.filter { $0.providerID == providerID }
        guard !tracked.isEmpty else { return gauges }
        let names = Dictionary(tracked.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return gauges.map { gauge in
            guard let account = gauge.account, let name = names[account], name != gauge.group else { return gauge }
            return gauge.named(name)
        }
    }

    /// Accounts whose meters are old because their refresh keeps failing, by
    /// account id, the `groupKey` of their meters.
    public func staleAccounts(for providerID: String) -> [String: StaleAccount] {
        live[providerID]?.stale ?? [:]
    }

    /// Alphabetical by account name, each account's meters in their own order. The
    /// order they arrive in is not stable: an account that kept its last numbers
    /// through a failed refresh is appended after the ones that answered. Two
    /// logins with one name stay apart, ordered by their ids.
    static func byAccount(_ gauges: [UsageGauge]) -> [UsageGauge] {
        gauges.enumerated().sorted { lhs, rhs in
            let left = lhs.element, right = rhs.element
            let byName = (left.group ?? "").localizedStandardCompare(right.group ?? "")
            if byName != .orderedSame { return byName == .orderedAscending }
            let byKey = (left.groupKey ?? "").compare(right.groupKey ?? "")
            return byKey == .orderedSame ? lhs.offset < rhs.offset : byKey == .orderedAscending
        }.map(\.element)
    }

    /// The live meters of the logins that are tracked and not hidden, and nothing
    /// else. Meters are stored per provider, restored at launch and kept through
    /// failed rounds, so without this a login hidden or a provider turned off after
    /// they were read went on showing. A meter stored before meters carried their
    /// login's id is matched by name, with its old mark, which that build kept by
    /// name too.
    public static func visible(_ live: [String: LiveUsage], accounts: [ProviderAccount], providersWithHidden: Set<String> = []) -> [String: LiveUsage] {
        var shown: [String: LiveUsage] = [:]
        for (providerID, usage) in live {
            let tracked = accounts.filter { $0.providerID == providerID }
            guard !tracked.isEmpty else { continue }
            let ids = Set(tracked.map(\.id))
            // A meter stored before meters carried their login is shown only for a
            // name one login alone has: shared, it could be either login's. A hidden
            // login, whose name is not known here, could share any name.
            let names = providersWithHidden.contains(providerID)
                ? [:]
                : Dictionary(tracked.map { ($0.name, 1) }, uniquingKeysWith: +).filter { $0.value == 1 }
            var kept = usage
            kept.gauges = usage.gauges.filter { gauge in
                if let account = gauge.account { return ids.contains(account) }
                return gauge.group.map { names[$0] != nil } ?? false
            }
            let legacyShown = Set(kept.gauges.filter { $0.account == nil }.compactMap(\.group))
            kept.stale = usage.stale?.filter { ids.contains($0.key) || legacyShown.contains($0.key) }
            if kept.stale?.isEmpty == true { kept.stale = nil }
            shown[providerID] = kept
        }
        return shown
    }

    /// Why a provider has no quota meters, phrased for display.
    public func quotaNote(for providerID: String, unavailableText: String) -> String? {
        guard quotaGauges(for: providerID).isEmpty else { return nil }
        if let note = live[providerID]?.note { return note }
        if let written = cachedQuotaFetchedAt[providerID] {
            return "The local usage cache was last written \(written.relativeAgentDescription)."
        }
        return unavailableText
    }

    /// When the shown quota was measured, for the card's header.
    public func quotaFetchedAt(for providerID: String) -> Date? {
        live[providerID]?.fetchedAt ?? cachedQuotaFetchedAt[providerID]
    }

    /// Each account's reading for the ring, alphabetical like the card: its session
    /// window, or for an account metered by spend instead, such as an Enterprise
    /// seat, its monthly spend. Exactly two accounts drive the split ring; one, or
    /// three and more, fall back to a single ring of the busiest, because quarter
    /// arcs cannot be labelled at these sizes.
    public func headlineSegments(for providerID: String) -> [UsageGauge] {
        let quotas = quotaGauges(for: providerID)
        var logins: [String] = []
        for key in quotas.compactMap(\.groupKey) where !logins.contains(key) { logins.append(key) }
        let readings = logins.compactMap { key in
            quotas.first { $0.groupKey == key && $0.isSessionWindow } ?? quotas.first { $0.groupKey == key && $0.spend != nil }
        }
        return readings.count == 2 ? readings : []
    }

    /// What the notch ring shows: the rolling session window, which is the number
    /// that decides whether you can keep working right now. A model-scoped weekly
    /// cap can sit at 100% while the session window is empty, so a worst-of-all
    /// reading was alarming without being actionable. Across accounts the busiest
    /// session window wins. With no quota at all, the newest session's own context.
    public func headlineGauge(for providerID: String) -> UsageGauge? {
        let quotas = quotaGauges(for: providerID)
        let windows = quotas.filter(\.isSessionWindow)
        if let busiest = windows.max(by: { $0.percentage < $1.percentage }) { return busiest }
        if let fallback = quotas.max(by: { $0.percentage < $1.percentage }) { return fallback }
        return gauges(for: providerID).first { $0.id == "context" }
    }
}
