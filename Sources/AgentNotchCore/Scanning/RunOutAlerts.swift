import Foundation

/// A quota window heading to run out before it resets.
public struct RunOutAlert: Identifiable, Sendable, Hashable {
    public let providerID: String
    /// The login's name, for drawing.
    public let account: String
    /// The meter's own label, such as "Current Session".
    public let label: String
    public let runsOutAt: Date
    public let resetsAt: Date
    /// Which window of which login this is about.
    public let id: String
}

/// Raises a window's run-out notice at most once. A window that has had its notice
/// stays quiet until it resets, and that is kept across a relaunch, so the notice
/// cannot nag. Readings keep arriving while a window runs hot, and a forecast that
/// moves between "runs out" and "lasts" with each one must not raise it again.
public struct RunOutTracker: Codable, Sendable, Equatable {
    /// When each window that has had its notice resets, by provider, login and window.
    private var quietUntil: [String: Date] = [:]

    /// Added to a window's reset before it may notify again. Some reset times are
    /// worked out from "resets in N seconds" and move by a second or two between
    /// readings; a new window's first tenth forecasts nothing anyway, so the margin
    /// costs no notice.
    static let resetMargin: TimeInterval = 300

    public init() {}

    /// Folds in one provider's meters. Returns the windows newly heading to run out.
    public mutating func ingest(_ gauges: [UsageGauge], providerID: String, now: Date) -> [RunOutAlert] {
        quietUntil = quietUntil.filter { $0.value > now }
        var raised: [RunOutAlert] = []
        for gauge in gauges {
            guard case .runsOut(let at)? = gauge.forecast(at: now), let resetsAt = gauge.resetsAt, let login = gauge.groupKey else { continue }
            let key = "\(providerID):\(login):\(gauge.baseID)"
            guard quietUntil[key] == nil else { continue }
            quietUntil[key] = resetsAt.addingTimeInterval(Self.resetMargin)
            raised.append(RunOutAlert(providerID: providerID, account: gauge.group ?? login, label: gauge.label, runsOutAt: at, resetsAt: resetsAt, id: key))
        }
        return raised
    }
}
