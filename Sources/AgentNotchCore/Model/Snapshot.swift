import Foundation

public struct LiveUsage: Sendable, Equatable, Codable {
    public var gauges: [UsageGauge] = []
    public var fetchedAt: Date?
    /// Why there are no gauges, in words the card can show verbatim.
    public var note: String?

    public init(gauges: [UsageGauge] = [], fetchedAt: Date? = nil, note: String? = nil) {
        self.gauges = gauges
        self.fetchedAt = fetchedAt
        self.note = note
    }

    public var isEmpty: Bool { gauges.isEmpty }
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

    public init(
        sessions: [AgentSession],
        usageSource: [AgentSession]? = nil,
        scannedAt: Date,
        cachedQuotaFetchedAt: [String: Date] = [:],
        live: [String: LiveUsage] = [:],
        accounts: [ProviderAccount] = [],
        openSessionHorizon: TimeInterval = StateThresholds().openSessionHorizon
    ) {
        self.sessions = sessions
        self.scannedAt = scannedAt
        self.openSessionHorizon = openSessionHorizon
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
    /// scan can skip publishing and the hidden panels stay quiet.
    public func isEquivalent(to other: DashboardSnapshot) -> Bool {
        sessions == other.sessions
            && usage == other.usage
            && cachedQuotaFetchedAt == other.cachedQuotaFetchedAt
            && live == other.live
            && accounts == other.accounts
            && openSessionHorizon == other.openSessionHorizon
    }

    public func sessions(for providerID: String) -> [AgentSession] {
        sessions.filter { $0.providerID == providerID }
    }

    public func accounts(for providerID: String) -> [ProviderAccount] {
        accounts.filter { $0.providerID == providerID }
    }

    /// A session that needs the user outranks one that is merely busy.
    public func activeSession(for providerID: String) -> AgentSession? {
        let providerSessions = sessions(for: providerID)
        return providerSessions.first(where: { $0.state == .waiting })
            ?? providerSessions.first(where: { $0.state == .working })
            ?? providerSessions.first
    }

    /// One row per open session, working ones first, then newest. A session with a
    /// known process is its own row, so two agents in one folder are two rows. A
    /// session with no process is one row per workspace and source: a workspace
    /// usually has many transcripts (resumed sessions, separate runs), only the most
    /// recent represents it, and none of them is listed beside a live process in the
    /// same folder, which is the newer evidence of what is open there. An editor
    /// session and a terminal session in the same folder are two rows.
    /// An idle session drops off once it has been silent for `openSessionHorizon`;
    /// one that is working, or waiting for the user, is listed however old it is.
    public func openSessions(for providerID: String, now: Date = .now) -> [AgentSession] {
        let open = sessions(for: providerID)
            .filter { $0.state != .idle || now.timeIntervalSince($0.lastActive) < openSessionHorizon }
            .sorted { $0.lastActive > $1.lastActive }
        let claimed = Set(open.filter { $0.processIdentifier != nil }.map(Self.workspaceKey))
        var seen = Set<String>()
        return open
            .filter { session in
                if let pid = session.processIdentifier { return seen.insert("pid:\(pid)").inserted }
                let key = Self.workspaceKey(session)
                return !claimed.contains(key) && seen.insert(key).inserted
            }
            .sorted { lhs, rhs in
                let lhsBusy = lhs.state != .idle
                let rhsBusy = rhs.state != .idle
                return lhsBusy != rhsBusy ? lhsBusy : lhs.lastActive > rhs.lastActive
            }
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
        guard liveGauges.isEmpty else { return liveGauges }
        return gauges(for: providerID).filter { $0.id.hasPrefix("quota") }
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

    /// Session-window reading per account, in account order. Exactly two accounts
    /// drive the split ring; one, or three and more, fall back to a single ring of
    /// the busiest, because quarter arcs cannot be labelled at these sizes.
    public func headlineSegments(for providerID: String) -> [Double?] {
        let windows = quotaGauges(for: providerID).filter(\.isSessionWindow)
        let named = windows.compactMap { gauge -> (String, Double)? in
            gauge.group.map { ($0, gauge.percentage) }
        }
        guard named.count == 2 else { return [] }
        let order = accounts(for: providerID).map(\.name)
        let sorted = named.sorted { lhs, rhs in
            (order.firstIndex(of: lhs.0) ?? .max) < (order.firstIndex(of: rhs.0) ?? .max)
        }
        return sorted.prefix(2).map { Optional($0.1) }
    }

    /// Account names lined up with `headlineSegments`, for the labels under the ring.
    public func headlineSegmentNames(for providerID: String) -> [String] {
        let windows = quotaGauges(for: providerID).filter(\.isSessionWindow)
        let names = windows.compactMap(\.group)
        guard Set(names).count == 2 else { return [] }
        let order = accounts(for: providerID).map(\.name)
        return names
            .sorted { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) }
            .prefix(2)
            .map { $0 }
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
