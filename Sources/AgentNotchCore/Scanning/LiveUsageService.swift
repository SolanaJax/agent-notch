import Foundation

/// How long an account is left alone after its usage endpoint answered 429.
///
/// The wait starts at a minute and doubles for each 429 in a row, so a limit that
/// is still in force is not hammered, and it is capped so the account always comes
/// back on its own. The endpoint's own `Retry-After` is honoured as a floor and, up
/// to an hour, as a ceiling of its own, never as the whole answer: `Retry-After: 0`
/// taken literally would be no pause at all. A judgement rather than a measurement:
/// a minute outlasts any burst of refreshes this app makes, and a quarter of an
/// hour is far shorter than the windows metered.
public struct RateLimitBackoff: Sendable, Codable, Equatable {
    public var attempts = 0
    public var retryAt: Date?

    public static let floor: TimeInterval = 60
    public static let ceiling: TimeInterval = 15 * 60
    /// The longest a server hint is followed.
    public static let hintCeiling: TimeInterval = 3_600

    public init(attempts: Int = 0, retryAt: Date? = nil) {
        self.attempts = attempts
        self.retryAt = retryAt
    }

    public static func delay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let doubled = floor * pow(2, Double(max(attempt - 1, 0)))
        let hint = min(max(retryAfter ?? 0, 0), hintCeiling)
        return min(max(doubled, hint), max(ceiling, hint))
    }

    public func isHolding(at now: Date) -> Bool {
        retryAt.map { $0 > now } ?? false
    }

    public mutating func noteRateLimited(retryAfter: TimeInterval?, now: Date) {
        attempts += 1
        retryAt = now.addingTimeInterval(Self.delay(attempt: attempts, retryAfter: retryAfter))
    }
}

/// Live subscription quota, read from each vendor's own usage endpoint using the
/// token their CLI already stored.
///
/// A local transcript cannot report an account-wide quota, and local caches go
/// stale. The endpoints are the same ones the CLIs call, reached with the same
/// tokens, and nothing but the request itself leaves the machine.
public actor LiveUsageService {
    private var cache: [String: LiveUsage] = [:]
    private var lastAttempt: [String: Date] = [:]
    /// Tokens are held so a refresh does not re-read the keychain, which is what a
    /// user sees as a repeating access prompt.
    private var tokenCache: [String: CredentialToken] = [:]
    /// When each account's credential may be read again after a failure. A refused
    /// read is not retried on the ordinary clock: that turned one dismissed dialog
    /// into a dialog every five minutes for as long as the app stayed open.
    private var credentialRetry: [String: Date] = [:]
    /// Per account, because each account is its own request and its own limit.
    private var rateLimits: [String: RateLimitBackoff] = [:]
    private static let deniedBackoff: TimeInterval = 6 * 3_600
    private static let missingBackoff: TimeInterval = 1_800
    /// Stored meters older than the refresh window still beat an empty card; the
    /// card shows their age while the first fetch replaces them.
    private static let restoreWindow: TimeInterval = 3_600
    private let session: URLSession
    private let plugins: [any ProviderPlugin]
    private let storeURL: URL?

    /// What survives a relaunch: the last numbers, and any pause an endpoint asked
    /// for. Without the pause, every relaunch started clean and fired a request at
    /// once, so a development loop of rebuild-and-run walked back into the limit it
    /// was being held for and kept it alive.
    public struct Store: Codable, Sendable, Equatable {
        public var usage: [String: LiveUsage]
        public var rateLimits: [String: RateLimitBackoff]

        public init(usage: [String: LiveUsage], rateLimits: [String: RateLimitBackoff] = [:]) {
            self.usage = usage
            self.rateLimits = rateLimits
        }
    }

    private struct FetchResult {
        var usage: LiveUsage
        /// Accounts whose last numbers should stay on the card because this round
        /// produced none for them: a held, refused, expired or failed request is not
        /// evidence that the meters moved.
        var retained: Set<String>
    }

    public init(plugins: [any ProviderPlugin] = ProviderRegistry.builtIn, storeDirectory: URL? = SettingsStore.defaultDirectory) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpAdditionalHeaders = [:]
        session = URLSession(configuration: configuration)
        self.plugins = plugins
        storeURL = storeDirectory?.appending(path: "live-usage.json")
    }

    public func current() -> [String: LiveUsage] { cache }

    /// The pause in force for an account, if any.
    public func rateLimit(for accountID: String) -> RateLimitBackoff? { rateLimits[accountID] }

    /// The store as written by this build, or by the one before it, which kept the
    /// usage alone. A file in the old shape is not a reason to forget its numbers.
    public static func decodeStore(_ data: Data) -> Store? {
        if let store = try? JSONDecoder().decode(Store.self, from: data) { return store }
        guard let legacy = try? JSONDecoder().decode([String: LiveUsage].self, from: data) else { return nil }
        return Store(usage: legacy)
    }

    /// Reads back the last numbers this app fetched. Nothing secret is stored, only
    /// the meters themselves. Numbers up to an hour old are shown, with their age,
    /// while the first fetch replaces them, so a restart never touches the keychain.
    public func restore(now: Date = .now) {
        guard cache.isEmpty, let storeURL,
              let data = try? Data(contentsOf: storeURL),
              let stored = Self.decodeStore(data) else { return }
        for (providerID, value) in stored.usage {
            guard plugins.contains(where: { $0.id == providerID }), let fetchedAt = value.fetchedAt else { continue }
            let age = now.timeIntervalSince(fetchedAt)
            guard age >= 0, age < Self.restoreWindow else { continue }
            cache[providerID] = value
            // Treat the stored fetch as this run's attempt, so the loop waits out the
            // remainder of the window instead of going straight to the keychain.
            lastAttempt[providerID] = fetchedAt
        }
        // A pause that has already passed is over; the attempt count it carried is
        // kept, so a limit still in force doubles from where it left off.
        for (accountID, hold) in stored.rateLimits where hold.retryAt != nil {
            rateLimits[accountID] = hold
        }
    }

    private func persist() {
        guard let storeURL else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = Store(usage: cache, rateLimits: rateLimits.filter { $0.value.retryAt != nil })
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    /// "Refresh usage now" is the user asking on purpose, so it clears every credential
    /// backoff and lets the app read the keychain again straight away. A pause an
    /// endpoint asked for stays in force: asking again is how it gets longer, and the
    /// card says when the next try is.
    public func resetCredentialBackoff() {
        credentialRetry.removeAll()
        lastAttempt.removeAll()
    }

    /// Stale-while-revalidate: the cached value stays visible while a refresh runs,
    /// and a failure never blanks a good reading. `minimumInterval` lets a caller
    /// that just watched a run finish ask sooner than the ordinary interval.
    public func refreshIfNeeded(accounts: [ProviderAccount], interval: TimeInterval = 300, minimumInterval: TimeInterval? = nil, now: Date = .now) async -> [String: LiveUsage] {
        let wait = minimumInterval ?? interval
        var due: [(any ProviderPlugin, [ProviderAccount])] = []
        for plugin in plugins {
            let providerAccounts = accounts.filter { $0.providerID == plugin.id }
            // A fetch before the first scan has found any account is not an attempt,
            // it is a fetch with nothing to fetch. Recording it as one held the card
            // blank for the whole refresh window after every launch.
            guard !providerAccounts.isEmpty else { continue }
            let isDue = lastAttempt[plugin.id].map { now.timeIntervalSince($0) >= wait } ?? true
            guard isDue else { continue }
            lastAttempt[plugin.id] = now
            due.append((plugin, providerAccounts))
        }
        guard !due.isEmpty else { return cache }
        // Providers refresh together, so one slow endpoint does not delay another.
        let results = await withTaskGroup(of: (String, FetchResult).self, returning: [(String, FetchResult)].self) { group in
            for (plugin, providerAccounts) in due {
                group.addTask { (plugin.id, await self.fetch(plugin, accounts: providerAccounts, now: now)) }
            }
            var collected: [(String, FetchResult)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (providerID, result) in results {
            var merged = result.usage
            // An account this round said nothing new about keeps its last meters,
            // beside the accounts that did answer. Dropping them made one login's
            // expired token blank the other login's numbers as well.
            if !result.retained.isEmpty, let previous = cache[providerID] {
                let kept = previous.gauges.filter { gauge in gauge.group.map { result.retained.contains($0) } ?? false }
                merged.gauges += kept
                if merged.fetchedAt == nil, !kept.isEmpty { merged.fetchedAt = previous.fetchedAt }
            }
            if !merged.isEmpty || cache[providerID]?.isEmpty != false {
                cache[providerID] = merged
            } else {
                // Keep the last good numbers, but carry the new explanation.
                cache[providerID]?.note = merged.note
            }
        }
        persist()
        return cache
    }

    /// Every account is asked separately and its meters keep that account's name.
    private func fetch(_ plugin: any ProviderPlugin, accounts: [ProviderAccount], now: Date) async -> FetchResult {
        var notes: [String] = []
        var retained: Set<String> = []
        // Keychain reads stay serial: two overlapping reads can put two permission
        // dialogs on screen at once. Only the network requests run together.
        var resolved: [(account: ProviderAccount, token: CredentialToken)] = []
        for account in accounts {
            if let hold = rateLimits[account.id], hold.isHolding(at: now), let retryAt = hold.retryAt {
                notes.append("\(account.name): rate limited, next try \(retryAt.relativeAgentFutureDescription)")
                retained.insert(account.name)
                continue
            }
            switch token(for: account, plugin: plugin, now: now) {
            case .failure(.notSignedIn): notes.append("\(account.name): not signed in")
            case .failure(.expired):
                notes.append("\(account.name): token expired; use the CLI once to refresh it")
                retained.insert(account.name)
            case .failure(.denied):
                notes.append("\(account.name): keychain access refused")
                retained.insert(account.name)
            case .success(let value): resolved.append((account, value))
            }
        }
        var outcomes: [String: UsageOutcome] = [:]
        await withTaskGroup(of: (String, UsageOutcome).self) { group in
            for entry in resolved {
                group.addTask { (entry.account.id, await plugin.fetchUsage(token: entry.token, account: entry.account, session: self.session)) }
            }
            for await (id, outcome) in group { outcomes[id] = outcome }
        }
        var gauges: [UsageGauge] = []
        for entry in resolved {
            guard let outcome = outcomes[entry.account.id] else { continue }
            if let note = outcome.note {
                notes.append("\(entry.account.name): \(note)")
                // Only a rejected token is worth another keychain read. Clearing the
                // cache on any error at all meant a single unreachable request cost
                // the user a fresh access prompt five minutes later.
                if outcome.unauthorized {
                    tokenCache[entry.account.id] = nil
                    plugin.discardCachedCredential(for: entry.account)
                }
            }
            if outcome.rateLimited {
                rateLimits[entry.account.id, default: RateLimitBackoff()].noteRateLimited(retryAfter: outcome.retryAfter, now: now)
            } else if !outcome.gauges.isEmpty {
                rateLimits[entry.account.id] = nil
            }
            if outcome.gauges.isEmpty, !outcome.unauthorized { retained.insert(entry.account.name) }
            gauges += outcome.gauges.map { $0.grouped(as: entry.account.name) }
        }
        let usage = LiveUsage(
            gauges: gauges,
            fetchedAt: gauges.isEmpty ? nil : now,
            note: gauges.isEmpty ? (notes.first ?? "\(plugin.displayName) reported no quota windows.") : nil
        )
        return FetchResult(usage: usage, retained: retained)
    }

    private func token(for account: ProviderAccount, plugin: any ProviderPlugin, now: Date) -> Result<CredentialToken, CredentialFailure> {
        if let cached = tokenCache[account.id], !cached.isExpired { return .success(cached) }
        if let retryAt = credentialRetry[account.id], retryAt > now { return .failure(.denied) }
        let result = plugin.credential(for: account)
        switch result {
        case .success(let value):
            tokenCache[account.id] = value
            credentialRetry[account.id] = nil
        case .failure(.denied):
            credentialRetry[account.id] = now.addingTimeInterval(Self.deniedBackoff)
        case .failure(.expired):
            // No backoff: the provider checks whether the stored item has changed
            // before reading it again, and that check raises no dialog, so asking on
            // the ordinary clock costs nothing and picks the refreshed token up
            // within one refresh of the CLI writing it.
            credentialRetry[account.id] = nil
        case .failure(.notSignedIn):
            credentialRetry[account.id] = now.addingTimeInterval(Self.missingBackoff)
        }
        return result
    }
}
