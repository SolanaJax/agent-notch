import Foundation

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
    private static let deniedBackoff: TimeInterval = 6 * 3_600
    private static let missingBackoff: TimeInterval = 1_800
    /// Stored meters older than the refresh window still beat an empty card; the
    /// card shows their age while the first fetch replaces them.
    private static let restoreWindow: TimeInterval = 3_600
    private let session: URLSession
    private let plugins: [any ProviderPlugin]
    private let storeURL: URL?

    public init(plugins: [any ProviderPlugin] = ProviderRegistry.builtIn, storeDirectory: URL? = SettingsStore.defaultDirectory) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpAdditionalHeaders = [:]
        session = URLSession(configuration: configuration)
        self.plugins = plugins
        storeURL = storeDirectory?.appending(path: "live-usage.json")
    }

    public func current() -> [String: LiveUsage] { cache }

    /// Reads back the last numbers this app fetched. Nothing secret is stored, only
    /// the meters themselves. Numbers up to an hour old are shown, with their age,
    /// while the first fetch replaces them, so a restart never touches the keychain.
    public func restore(now: Date = .now) {
        guard cache.isEmpty, let storeURL,
              let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode([String: LiveUsage].self, from: data) else { return }
        for (providerID, value) in stored {
            guard plugins.contains(where: { $0.id == providerID }), let fetchedAt = value.fetchedAt else { continue }
            let age = now.timeIntervalSince(fetchedAt)
            guard age >= 0, age < Self.restoreWindow else { continue }
            cache[providerID] = value
            // Treat the stored fetch as this run's attempt, so the loop waits out the
            // remainder of the window instead of going straight to the keychain.
            lastAttempt[providerID] = fetchedAt
        }
    }

    private func persist() {
        guard let storeURL else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    /// "Refresh usage now" is the user asking on purpose, so it clears every backoff
    /// and lets the app read the keychain again straight away.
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
        let results = await withTaskGroup(of: (String, LiveUsage).self, returning: [(String, LiveUsage)].self) { group in
            for (plugin, providerAccounts) in due {
                group.addTask { (plugin.id, await self.fetch(plugin, accounts: providerAccounts, now: now)) }
            }
            var collected: [(String, LiveUsage)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (providerID, result) in results {
            if !result.isEmpty || cache[providerID]?.isEmpty != false {
                cache[providerID] = result
            } else {
                // Keep the last good numbers, but carry the new explanation.
                cache[providerID]?.note = result.note
            }
        }
        persist()
        return cache
    }

    /// Every account is asked separately and its meters keep that account's name.
    private func fetch(_ plugin: any ProviderPlugin, accounts: [ProviderAccount], now: Date) async -> LiveUsage {
        var notes: [String] = []
        // Keychain reads stay serial: two overlapping reads can put two permission
        // dialogs on screen at once. Only the network requests run together.
        var resolved: [(account: ProviderAccount, token: CredentialToken)] = []
        for account in accounts {
            switch token(for: account, plugin: plugin, now: now) {
            case .failure(.notSignedIn): notes.append("\(account.name): not signed in")
            case .failure(.expired): notes.append("\(account.name): token expired; use the CLI once to refresh it")
            case .failure(.denied): notes.append("\(account.name): keychain access refused")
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
            gauges += outcome.gauges.map { $0.grouped(as: entry.account.name) }
        }
        return LiveUsage(
            gauges: gauges,
            fetchedAt: gauges.isEmpty ? nil : now,
            note: gauges.isEmpty ? (notes.first ?? "\(plugin.displayName) reported no quota windows.") : nil
        )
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
        case .failure:
            credentialRetry[account.id] = now.addingTimeInterval(Self.missingBackoff)
        }
        return result
    }
}
