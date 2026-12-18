import Foundation

extension Date {
    /// Shared formatters. Allocating one per record cost about 104µs per stamp;
    /// both classes are documented thread-safe, so they are built once.
    private nonisolated(unsafe) static let isoWithFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let isoPlain = ISO8601DateFormatter()
    private static let microFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZZZZZ"
        return formatter
    }()

    /// Seconds since 1970 beyond which a stamp is junk, not a date (about year 5000).
    /// Out-of-range and non-finite stamps used to reach `Int(...)` in the formatters
    /// below, which traps.
    private static let plausibleSeconds: Double = 100_000_000_000

    public static func parseAgentTimestamp(_ value: Any?) -> Date? {
        if let number = value as? Double { return plausible(number > 10_000_000_000 ? number / 1000 : number) }
        if let number = value as? Int { return plausible(Double(number > 10_000_000_000 ? number / 1000 : number)) }
        guard let string = value as? String else { return nil }
        // Agent stamps carry fractional seconds, so that form is tried first.
        return isoWithFraction.date(from: string)
            ?? isoPlain.date(from: string)
            ?? microFormatter.date(from: string)
    }

    private static func plausible(_ seconds: Double) -> Date? {
        seconds.isFinite && abs(seconds) < plausibleSeconds ? Date(timeIntervalSince1970: seconds) : nil
    }

    /// Whole seconds between two dates, clamped so the conversion to Int cannot
    /// trap on a date built from a junk number elsewhere.
    private static func wholeSeconds(_ interval: TimeInterval) -> Int {
        guard interval.isFinite else { return 0 }
        return Int(min(max(interval, -plausibleSeconds), plausibleSeconds))
    }

    public var relativeAgentDescription: String {
        let seconds = max(0, Date.wholeSeconds(Date.now.timeIntervalSince(self)))
        switch seconds {
        case 0..<60: return "just now"
        case 60..<3_600: return "\(seconds / 60)m ago"
        case 3_600..<86_400: return "\(seconds / 3_600)h ago"
        default: return "\(seconds / 86_400)d ago"
        }
    }

    /// Compact countdown in the two most significant units: "4d 2h", "3h 12m", "9m",
    /// or "reset" once the time has passed. A passed reset used to read "1m" for as
    /// long as no new numbers came, which looked like a reset about to happen.
    public var resetCountdown: String {
        guard timeIntervalSinceNow > 0 else { return "reset" }
        // Round the minutes up: 8 minutes 30 seconds out reads 9m, not 8m.
        let totalMinutes = Date.wholeSeconds((timeIntervalSinceNow / 60).rounded(.up))
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(minutes)m"
    }

    /// The meter's reset line: "resets in 3h 12m", or what to expect once it passed.
    public var resetDescription: String {
        timeIntervalSinceNow > 0 ? "resets in \(resetCountdown)" : "reset, waiting for new numbers"
    }

    public var relativeAgentFutureDescription: String {
        let seconds = Date.wholeSeconds(timeIntervalSinceNow)
        if seconds <= 0 { return relativeAgentDescription }
        switch seconds {
        case 0..<60: return "in <1m"
        case 60..<3_600: return "in \(seconds / 60)m"
        case 3_600..<86_400: return "in \(seconds / 3_600)h"
        default: return "in \(seconds / 86_400)d"
        }
    }
}
