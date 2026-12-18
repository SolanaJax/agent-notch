import Foundation

/// Small readers over `JSONSerialization` output. Transcripts are loosely typed and
/// change between releases, so every field is read as optional.
public enum JSON {
    public static func object(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              let object = value as? [String: Any] else { return nil }
        return object
    }

    public static func dictionary(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
    public static func string(_ value: Any?) -> String? { value as? String }

    /// Finite numbers only: a vendor string such as "nan" or "inf" parses as a
    /// Double, and the formatters that turn numbers into Int trap on it.
    public static func number(_ value: Any?) -> Double? {
        let number: Double? = if let value = value as? Double { value }
            else if let value = value as? Int { Double(value) }
            else if let value = value as? NSNumber { value.doubleValue }
            else if let value = value as? String { Double(value) }
            else { nil }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    public static func bool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String { return value == "true" || value == "1" }
        return false
    }

    public static func formatTokens(_ value: Double) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.0fk", value / 1_000) }
        guard value.isFinite else { return "?" }
        // Negative only from a malformed record; shown as 0 rather than trapping.
        return String(Int(max(value, 0)))
    }
}
