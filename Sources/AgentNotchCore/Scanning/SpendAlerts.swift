import Foundation

/// A monthly spend cap worth a person's attention.
public struct SpendAlert: Identifiable, Sendable, Hashable, Codable {
    /// In rising order of severity.
    public enum Kind: Int, Sendable, Hashable, Codable, Comparable {
        /// The month is heading over the cap at its rate so far.
        case pace
        case spent75
        case spent90
        case capReached

        public static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let providerID: String
    /// The login's name, for drawing, kept current as readings arrive.
    public var account: String
    /// The login's own id, its home path. Nil on alerts stored before alerts
    /// carried it, which are shown only once `adoptLegacy` has tied them to a login.
    public let accountID: String?
    public let kind: Kind
    /// The amounts as last read, so a notice stays current while it is up.
    public var spend: Spend

    public init(providerID: String, account: String, accountID: String? = nil, kind: Kind, spend: Spend) {
        self.providerID = providerID
        self.account = account
        self.accountID = accountID
        self.kind = kind
        self.spend = spend
    }

    public var id: String { "\(providerID):\(login):\(spend.month):\(kind.rawValue)" }

    /// Which login the alert is about: its id where known, else its name.
    public var login: String { accountID ?? account }

    /// Whether the alert's login is one of `accounts`, the logins tracked and not
    /// hidden. An alert about a login hidden since it was raised is not shown, nor
    /// one with no login id: matched by name, a hidden login's alert showed against
    /// a visible login of the same name.
    public func isAbout(oneOf accounts: [ProviderAccount]) -> Bool {
        guard let accountID else { return false }
        return accounts.contains { $0.providerID == providerID && $0.id == accountID }
    }

    /// A pace alert stays up until clicked, so it can outlast its pace: true once a
    /// quieter stretch has brought the month back under the cap.
    public var recovered: Bool { kind == .pace && spend.pace?.capReachedAt == nil }

    /// The most severe alert the amounts call for. 75% and 90% are the points at
    /// which Anthropic alerts an organization's admins.
    public static func kind(for spend: Spend) -> Kind? {
        let share = spend.limit > 0 ? spend.used / spend.limit : 0
        if share >= 1 { return .capReached }
        if share >= 0.9 { return .spent90 }
        if share >= 0.75 { return .spent75 }
        return spend.pace.map { $0.percentage > 100 } == true ? .pace : nil
    }
}

/// Spend alerts raised and dismissed. A run left overnight can cross a threshold
/// unseen, so an alert stays until it is dismissed and is kept across a relaunch.
/// Each kind is raised once an account, month and cap, and dismissing one settles
/// every milder kind for that month and cap too.
public struct SpendAlertTracker: Codable, Sendable, Equatable {
    /// Raised and not yet dismissed, at most one per account, oldest first.
    public private(set) var pending: [SpendAlert] = []
    /// The most severe kind dismissed, by account, month and cap.
    private var dismissed: [String: SpendAlert.Kind] = [:]

    public init() {}

    private static func owner(_ providerID: String, _ account: String) -> String { "\(providerID):\(account):" }

    private static func settlement(_ owner: String, _ spend: Spend) -> String { "\(owner)\(spend.month):\(spend.limit)" }

    /// Folds in one provider's meters. True when `pending` changed.
    @discardableResult
    public mutating func ingest(_ gauges: [UsageGauge], providerID: String) -> Bool {
        let before = pending
        for gauge in gauges {
            guard let spend = gauge.spend, let account = gauge.groupKey else { continue }
            let owner = Self.owner(providerID, account)
            let current = Self.settlement(owner, spend)
            let name = gauge.group ?? account
            // An alert stored before alerts carried the login's id is this login's
            // only once `adoptLegacy` has said so: by name it could be a namesake's.
            let isThisLogin = { (alert: SpendAlert) in
                alert.providerID == providerID && alert.login == account
            }
            // The cap resets with the month, and an admin can raise it mid-month, so
            // what was raised or dismissed against another month or cap is about
            // nothing now.
            pending.removeAll { isThisLogin($0) && ($0.spend.month != spend.month || $0.spend.limit != spend.limit) }
            dismissed = dismissed.filter { !$0.key.hasPrefix(owner) || $0.key == current }
            let index = pending.firstIndex(where: isThisLogin)
            if let index {
                pending[index].spend = spend
                pending[index].account = name
            }
            guard let kind = SpendAlert.kind(for: spend) else { continue }
            let settledByName = dismissed[Self.settlement(Self.owner(providerID, name), spend)]
            if let settled = [dismissed[current], settledByName].compactMap({ $0 }).max(), kind <= settled { continue }
            let alert = SpendAlert(providerID: providerID, account: name, accountID: gauge.account, kind: kind, spend: spend)
            if let index {
                if kind > pending[index].kind { pending[index] = alert }
            } else {
                pending.append(alert)
            }
        }
        return pending != before
    }

    /// Ties each alert stored before alerts carried a login id to the one login of
    /// its provider with its name. `accounts` are the logins found; a provider with
    /// hidden logins is left out, since a hidden one could be the namesake. An alert
    /// that cannot be tied stays, never shown, until its month ends. True when
    /// `pending` changed.
    @discardableResult
    public mutating func adoptLegacy(accounts: [ProviderAccount], providersWithHidden: Set<String>) -> Bool {
        let before = pending
        pending = pending.map { alert in
            guard alert.accountID == nil, !providersWithHidden.contains(alert.providerID) else { return alert }
            let namesakes = accounts.filter { $0.providerID == alert.providerID && $0.name == alert.account }
            guard namesakes.count == 1 else { return alert }
            return SpendAlert(providerID: alert.providerID, account: alert.account, accountID: namesakes[0].id, kind: alert.kind, spend: alert.spend)
        }
        // Two stored alerts can now be one login's; the more severe stands.
        var seen: [String: Int] = [:]
        var merged: [SpendAlert] = []
        for alert in pending {
            let owner = "\(alert.providerID):\(alert.login)"
            if let index = seen[owner] {
                if alert.kind > merged[index].kind { merged[index] = alert }
            } else {
                seen[owner] = merged.count
                merged.append(alert)
            }
        }
        pending = merged
        return pending != before
    }

    public mutating func dismiss(_ id: String) {
        guard let alert = pending.first(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        let key = Self.settlement(Self.owner(alert.providerID, alert.login), alert.spend)
        dismissed[key] = max(dismissed[key] ?? alert.kind, alert.kind)
    }

    /// Drops alerts raised in a month that has ended. A login whose token expired
    /// sends no new reading, which would hold last month's alert up for weeks while
    /// its meter shows the cap reset. True when `pending` changed.
    @discardableResult
    public mutating func expire(at now: Date) -> Bool {
        let month = Spend.month(of: now)
        let before = pending
        pending.removeAll { $0.spend.month < month }
        return pending != before
    }
}
