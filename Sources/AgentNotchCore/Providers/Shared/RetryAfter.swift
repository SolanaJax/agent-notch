import Foundation

/// The pause an endpoint asks for on a 429, from its `Retry-After` header, which
/// is either a number of seconds or an HTTP date.
public enum RetryAfter {
    public static func seconds(from response: HTTPURLResponse, now: Date = .now) -> TimeInterval? {
        response.value(forHTTPHeaderField: "Retry-After").flatMap { seconds(fromHeader: $0, now: now) }
    }

    public static func seconds(fromHeader header: String, now: Date = .now) -> TimeInterval? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(trimmed) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: trimmed) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }
}
