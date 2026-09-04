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
        return Result(gauges: gauges(fromUtilization: utilization), validUntil: validUntil, fetchedAt: writtenAt)
    }

    /// Builds meters from Anthropic's utilization object. The `/api/oauth/usage`
    /// response body and the CLI cache's `utilization` field are the same shape, so
    /// the live and cached paths share this exactly.
    public static func gauges(fromUtilization utilization: [String: Any]) -> [UsageGauge] {
        var gauges: [UsageGauge] = []
        if let fiveHour = utilization["five_hour"] as? [String: Any], let gauge = makeGauge(fiveHour, id: "quota", defaultLabel: "Current session") { gauges.append(gauge) }
        if let sevenDay = utilization["seven_day"] as? [String: Any], let gauge = makeGauge(sevenDay, id: "quota-seven-day", defaultLabel: "All models") { gauges.append(gauge) }
        // `limits` repeats the same two windows under different names: `session`
        // mirrors `five_hour` and `weekly_all` mirrors `seven_day`. Only the scoped
        // per-model entries add anything, so the mirrors are skipped rather than
        // shown twice under two labels.
        let mirrored: Set<String> = ["session", "weekly_all", "five_hour", "seven_day"]
        let limits = utilization["limits"] as? [[String: Any]] ?? []
        for (index, limit) in limits.enumerated() {
            let kind = JSON.string(limit["kind"]) ?? ""
            if mirrored.contains(kind), !gauges.isEmpty { continue }
            guard let gauge = makeGauge(limit, id: "quota-limit-\(index)") else { continue }
            // Fold away a true repeat only. A model-scoped meter is its own window even
            // when its number currently matches the all-models one: they diverge the
            // moment that model is used. Two meters with different labels are never
            // the same window, so the label must match to count as a repeat.
            let isDuplicate = gauges.contains { $0.label == gauge.label && $0.percentage == gauge.percentage && $0.detail == gauge.detail }
            if !isDuplicate { gauges.append(gauge) }
        }
        return gauges
    }

    private static func makeGauge(_ limit: [String: Any], id: String = "quota", defaultLabel: String = "Claude quota") -> UsageGauge? {
        guard let percentage = JSON.number(limit["percent"] ?? limit["utilization"]) else { return nil }
        let scopedModel = ((limit["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
        let kind = scopedModel ?? JSON.string(limit["kind"]) ?? defaultLabel
        let reset = Date.parseAgentTimestamp(limit["resets_at"])
        let activity = JSON.bool(limit["is_active"]) ? "active · " : ""
        let detail = activity + (reset.map { "resets \($0.relativeAgentFutureDescription)" } ?? "local CLI cache")
        return UsageGauge(
            id: id,
            label: kind.replacingOccurrences(of: "_", with: " ").capitalized,
            percentage: percentage,
            detail: detail,
            resetsAt: reset
        )
    }
}
