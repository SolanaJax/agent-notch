import Foundation

/// Parses the local Claude CLI utilization cache in `.claude.json`. It keeps only
/// aggregate percentages and reset timestamps; account identity and billing fields
/// are discarded.
public enum ClaudeQuotaCache {
    public struct Result: Sendable {
        public let gauges: [UsageGauge]
        public let validUntil: Date?
        /// When the CLI last wrote the cache, kept even when the cache is too old to
        /// use, so the UI can say why no quota is shown instead of showing nothing.
        public var fetchedAt: Date?
    }

    public static func gauges(from data: Data, now: Date = .now) -> [UsageGauge] {
        result(from: data, now: now).gauges
    }

    public static func result(from data: Data, now: Date = .now, maximumAge: TimeInterval = 3_600) -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = root["cachedUsageUtilization"] as? [String: Any],
              let fetchedAt = JSON.number(cache["fetchedAtMs"]) else {
            return Result(gauges: [], validUntil: nil, fetchedAt: nil)
        }
        let writtenAt = Date(timeIntervalSince1970: fetchedAt / 1_000)
        guard fetchedAt <= now.timeIntervalSince1970 * 1_000,
              now.timeIntervalSince1970 * 1_000 - fetchedAt <= maximumAge * 1_000,
              let utilization = cache["utilization"] as? [String: Any] else {
            return Result(gauges: [], validUntil: nil, fetchedAt: writtenAt)
        }

        let cachedAccount = JSON.string(cache["accountUuid"])
        let rootAccount = JSON.string((root["oauthAccount"] as? [String: Any])?["accountUuid"])
        if let cachedAccount, let rootAccount, cachedAccount != rootAccount { return Result(gauges: [], validUntil: nil, fetchedAt: writtenAt) }

        let validUntil = Date(timeIntervalSince1970: fetchedAt / 1_000 + maximumAge)
        return Result(gauges: gauges(fromUtilization: utilization, asOf: writtenAt), validUntil: validUntil, fetchedAt: writtenAt)
    }

    /// Builds meters from Anthropic's utilization object. The `/api/oauth/usage`
    /// response body and the CLI cache's `utilization` field are the same shape, so
    /// the live and cached paths share this exactly.
    public static func gauges(fromUtilization utilization: [String: Any], asOf: Date = .now) -> [UsageGauge] {
        var gauges: [UsageGauge] = []
        if let fiveHour = utilization["five_hour"] as? [String: Any], let gauge = makeGauge(fiveHour, id: "quota", defaultLabel: "Current session", length: fiveHours, asOf: asOf) { gauges.append(gauge) }
        if let sevenDay = utilization["seven_day"] as? [String: Any], let gauge = makeGauge(sevenDay, id: "quota-seven-day", defaultLabel: "All models", length: week, asOf: asOf) { gauges.append(gauge) }
        // `limits` repeats the same two windows under different names: `session`
        // mirrors `five_hour` and `weekly_all` mirrors `seven_day`. A mirror is
        // skipped only when its own window was already read; a response with only
        // `limits` used to keep the first window and drop the weekly one.
        let mirrored: [String: (id: String, label: String)] = [
            "session": ("quota", "Current session"), "five_hour": ("quota", "Current session"),
            "weekly_all": ("quota-seven-day", "All models"), "seven_day": ("quota-seven-day", "All models")
        ]
        // Element by element, so one malformed entry does not lose the others.
        let limits = (utilization["limits"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        for (index, limit) in limits.enumerated() {
            let kind = JSON.string(limit["kind"]) ?? ""
            if let window = mirrored[kind] {
                guard !gauges.contains(where: { $0.id == window.id }),
                      let gauge = makeGauge(limit, id: window.id, label: window.label, length: windowLength(kind: kind), asOf: asOf) else { continue }
                gauges.append(gauge)
                continue
            }
            guard let gauge = makeGauge(limit, id: limitID(limit, index: index, taken: gauges), length: windowLength(kind: kind), asOf: asOf) else { continue }
            // An untouched model-scoped limit says nothing until that model is used,
            // as with Codex; it returns with the first use.
            if limit["scope"] is [String: Any], gauge.percentage == 0 { continue }
            // Fold away a true repeat only. A model-scoped meter is its own window even
            // when its number currently matches the all-models one: they diverge the
            // moment that model is used. Two meters with different labels are never
            // the same window, so the label must match to count as a repeat.
            let isDuplicate = gauges.contains { $0.label == gauge.label && $0.percentage == gauge.percentage && $0.detail == gauge.detail }
            if !isDuplicate { gauges.append(gauge) }
        }
        // An Enterprise seat reports no session or weekly window at all; its one limit
        // is the month's spend. On other plans spend only covers use past the plan's
        // own windows, which are the meters that matter there.
        if gauges.isEmpty, let spend = spendGauge(utilization["extra_usage"], asOf: asOf) { gauges.append(spend) }
        return gauges
    }

    /// `extra_usage` counts in minor units, `decimal_places` of them per unit. It is
    /// the signed-in member's own spend, not the organization's.
    private static func spendGauge(_ value: Any?, asOf: Date) -> UsageGauge? {
        guard let usage = value as? [String: Any], JSON.bool(usage["is_enabled"]),
              let used = JSON.number(usage["used_credits"]),
              let limit = JSON.number(usage["monthly_limit"]), limit > 0 else { return nil }
        let scale = pow(10, JSON.number(usage["decimal_places"]) ?? 2)
        let spend = Spend(used: used / scale, limit: limit / scale, currency: JSON.string(usage["currency"]) ?? "USD", asOf: asOf)
        return UsageGauge(
            id: "quota-spend",
            label: "Monthly spend",
            percentage: JSON.number(usage["utilization"]) ?? used / limit * 100,
            detail: spend.amounts,
            spend: spend
        )
    }

    /// A scoped limit's id comes from what it is about, not its place in the list,
    /// so a meter keeps its id when the list comes back in another order.
    private static func limitID(_ limit: [String: Any], index: Int, taken: [UsageGauge]) -> String {
        let name = scopedModel(limit) ?? JSON.string(limit["kind"])
        guard let name, !name.isEmpty else { return "quota-limit-\(index)" }
        let id = "quota-limit-" + name.lowercased().replacingOccurrences(of: " ", with: "-")
        return taken.contains { $0.id == id } ? "quota-limit-\(index)" : id
    }

    private static func scopedModel(_ limit: [String: Any]) -> String? {
        ((limit["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
    }

    private static let fiveHours: TimeInterval = 5 * 3_600
    private static let week: TimeInterval = 7 * 86_400

    /// A window's length as the vendor's own name for it gives it (`five_hour`,
    /// `seven_day`, `weekly_*`); no other length is read from the response. A kind
    /// not named for its length gets none, and so no forecast.
    static func windowLength(kind: String) -> TimeInterval? {
        if ["session", "five_hour"].contains(kind) { return fiveHours }
        if kind.hasPrefix("weekly") || kind.hasPrefix("seven_day") { return week }
        return nil
    }

    private static func makeGauge(_ limit: [String: Any], id: String = "quota", defaultLabel: String = "Claude quota", label: String? = nil, length: TimeInterval?, asOf: Date) -> UsageGauge? {
        guard let percentage = JSON.number(limit["percent"] ?? limit["utilization"]) else { return nil }
        let kind = label ?? scopedModel(limit) ?? JSON.string(limit["kind"]) ?? defaultLabel
        let reset = Date.parseAgentTimestamp(limit["resets_at"])
        let activity = JSON.bool(limit["is_active"]) ? "active · " : ""
        let detail = activity + (reset.map { "resets \($0.relativeAgentFutureDescription)" } ?? "local CLI cache")
        return UsageGauge(
            id: id,
            label: kind.replacingOccurrences(of: "_", with: " ").capitalized,
            percentage: percentage,
            detail: detail,
            resetsAt: reset,
            windowLength: length,
            readAt: asOf
        )
    }
}
