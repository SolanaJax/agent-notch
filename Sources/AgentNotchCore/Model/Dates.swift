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

    public static func parseAgentTimestamp(_ value: Any?) -> Date? {
        if let number = value as? Double { return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1000 : number) }
        if let number = value as? Int { return Date(timeIntervalSince1970: Double(number > 10_000_000_000 ? number / 1000 : number)) }
        guard let string = value as? String else { return nil }
        // Agent stamps carry fractional seconds, so that form is tried first.
        return isoWithFraction.date(from: string)
            ?? isoPlain.date(from: string)
            ?? microFormatter.date(from: string)
    }

    public var relativeAgentDescription: String {
        let seconds = max(0, Int(Date.now.timeIntervalSince(self)))
        switch seconds {
        case 0..<60: return "just now"
        case 60..<3_600: return "\(seconds / 60)m ago"
        case 3_600..<86_400: return "\(seconds / 3_600)h ago"
        default: return "\(seconds / 86_400)d ago"
        }
    }

    /// Compact countdown in the two most significant units: "4d 2h", "3h 12m", "9m".
    public var resetCountdown: String {
        // Round up: a window nine minutes out should read 9m, not 8m.
        let seconds = max(0, Int(timeIntervalSinceNow.rounded(.up)))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        return "\(max(minutes, 1))m"
    }

    public var relativeAgentFutureDescription: String {
        let seconds = Int(timeIntervalSinceNow)
        if seconds <= 0 { return relativeAgentDescription }
        switch seconds {
        case 0..<60: return "in <1m"
        case 60..<3_600: return "in \(seconds / 60)m"
        case 3_600..<86_400: return "in \(seconds / 3_600)h"
        default: return "in \(seconds / 86_400)d"
        }
    }
}
