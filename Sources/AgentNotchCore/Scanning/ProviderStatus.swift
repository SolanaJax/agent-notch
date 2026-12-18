import Foundation

/// A part of a provider's service that its public status page says is not working
/// normally.
public struct ProviderOutage: Sendable, Equatable {
    public enum Level: Int, Sendable, Comparable {
        case maintenance = 1
        case degraded
        case partial
        case major

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }

        /// The status page's own word, or nil for working normally and for any word
        /// this build does not know, which is never taken for an outage.
        init?(status: String) {
            switch status {
            case "under_maintenance": self = .maintenance
            case "degraded_performance": self = .degraded
            case "partial_outage": self = .partial
            case "major_outage", "full_outage": self = .major
            default: return nil
            }
        }

        public var words: String {
            switch self {
            case .maintenance: "maintenance"
            case .degraded: "running slow"
            case .partial: "partly down"
            case .major: "down"
            }
        }
    }

    public let component: String
    public let level: Level

    public var text: String { "\(component) \(level.words)" }
}

/// The opt-in outage marks: one anonymous request per tracked provider to its public
/// status page, every ten minutes while the setting is on. Only components a person
/// using that provider's coding agent would feel are watched. A provider with no
/// machine-readable page, such as Cursor today, is left out rather than guessed at.
public enum ProviderStatus {
    public struct Feed: Sendable {
        public let providerID: String
        public let url: URL
        /// The page's component name, and the name the card uses for it.
        public let components: [(feed: String, shown: String)]
    }

    public static let feeds: [Feed] = [
        Feed(providerID: "claude", url: URL(string: "https://status.claude.com/api/v2/summary.json")!, components: [
            ("Claude Code", "Claude Code"),
            ("Claude API (api.anthropic.com)", "Claude API")
        ]),
        // The summary leaves out the Codex components; the full list has them.
        Feed(providerID: "codex", url: URL(string: "https://status.openai.com/api/v2/components.json")!, components: [
            ("Codex API", "Codex API"),
            ("CLI", "Codex CLI"),
            ("VS Code extension", "Codex in VS Code")
        ])
    ]

    public static let interval: TimeInterval = 10 * 60
    /// After a failed request the last answer is dropped once it is this old, so a
    /// page that cannot be reached shows nothing rather than an old outage.
    public static let staleAfter: TimeInterval = 30 * 60

    /// The worst watched component that is not working normally. `.some(nil)` when
    /// every watched component is fine; nil when the page could not be read.
    public static func parse(_ data: Data, feed: Feed) -> ProviderOutage?? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let components = root["components"] as? [[String: Any]] else { return nil }
        var worst: ProviderOutage?
        for (name, shown) in feed.components {
            guard let status = components.first(where: { $0["name"] as? String == name })?["status"] as? String,
                  let level = ProviderOutage.Level(status: status) else { continue }
            if worst.map({ level > $0.level }) ?? true { worst = ProviderOutage(component: shown, level: level) }
        }
        return .some(worst)
    }
}

/// Asks the status pages, off the main thread, with no cookies, no cache and no
/// credentials: the request says nothing about who is asking.
public actor ProviderStatusService {
    private var known: [String: (outage: ProviderOutage?, at: Date)] = [:]
    private var lastAsked: [String: Date] = [:]
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
    }

    /// The current outage per provider, asking each page at most once per interval.
    public func outages(for providerIDs: Set<String>, now: Date = .now) async -> [String: ProviderOutage] {
        for feed in ProviderStatus.feeds where providerIDs.contains(feed.providerID) {
            guard now.timeIntervalSince(lastAsked[feed.providerID] ?? .distantPast) >= ProviderStatus.interval else { continue }
            lastAsked[feed.providerID] = now
            var request = URLRequest(url: feed.url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let (data, response) = try? await session.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let parsed = ProviderStatus.parse(data, feed: feed) {
                known[feed.providerID] = (parsed, now)
            }
        }
        var result: [String: ProviderOutage] = [:]
        for (id, entry) in known where providerIDs.contains(id) && now.timeIntervalSince(entry.at) < ProviderStatus.staleAfter {
            if let outage = entry.outage { result[id] = outage }
        }
        return result
    }

    /// Forgets everything, as when the setting is turned off.
    public func reset() {
        known = [:]
        lastAsked = [:]
    }
}
