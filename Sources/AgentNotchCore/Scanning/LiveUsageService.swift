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

/// The providers whose usage request is turned off, as Settings has it now.
///
/// Set where settings change and read by the usage service at the moment it would
/// read a credential, send a request or show an answer. Handed along with each call
/// instead, a round begun before a change acted on the old choice: it read the token
/// and sent the request after the owner had turned them off.
public final class UsageRequestsOff: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var providers: Set<String>
    private var counts: [String: Int] = [:]

    public init(_ providers: Set<String> = []) {
        self.providers = providers
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    public var current: Set<String> {
        get { locked { providers } }
        set { set(newValue) { _ in } }
    }

    /// Sets the choice and runs `cleanup` with the providers turned off by it, as
    /// one step: no copy of a credential can be made in between (`UsageRequestGate`),
    /// so what `cleanup` deletes stays deleted.
    public func set(_ off: Set<String>, cleanup: (Set<String>) -> Void) {
        locked {
            let turnedOff = off.subtracting(providers)
            for provider in turnedOff { counts[provider, default: 0] += 1 }
            providers = off
            cleanup(turnedOff)
        }
    }

    /// How many times each provider's request has been turned off. Counted here,
    /// where the choice is set, so an off and on that no round saw still counts.
    public var timesTurnedOff: [String: Int] {
        locked { counts }
    }

    /// The gate for work on a provider's usage request that starts now.
    public func gate(for provider: String) -> UsageRequestGate {
        locked { UsageRequestGate(provider: provider, off: self, count: providers.contains(provider) ? nil : counts[provider] ?? 0) }
    }

    /// What a round starts from, read as one step: which requests are off, how many
    /// times each has been turned off, and a gate for each of `providers`. Read one
    /// after the other, an off and on in between gave the round a fresh gate over
    /// what it still held from before the off.
    public func start(_ providers: [String]) -> (off: Set<String>, timesTurnedOff: [String: Int], gates: [String: UsageRequestGate]) {
        locked {
            let gates = Dictionary(providers.map { ($0, gate(for: $0)) }, uniquingKeysWith: { first, _ in first })
            return (self.providers, counts, gates)
        }
    }

    /// `count` is nil for a gate taken while the request was off, which stays shut.
    fileprivate func isWanted(_ provider: String, count: Int?) -> Bool {
        locked { !providers.contains(provider) && count != nil && (counts[provider] ?? 0) == count }
    }

    fileprivate func ifWanted(_ provider: String, count: Int?, _ body: () -> Void) {
        locked {
            guard isWanted(provider, count: count) else { return }
            body()
        }
    }
}

/// Whether a piece of work on a provider's usage request is still wanted: the request
/// was on when the work began, is on, and has not been turned off in between, even if
/// it is on again.
/// A round takes one when it starts and asks it before each credential read, before
/// each request goes out and when the answer is in. A keychain dialog can hold a read
/// for as long as it is open, and the owner may turn the request off, and on again,
/// in that time.
public struct UsageRequestGate: Sendable {
    fileprivate let provider: String
    fileprivate let off: UsageRequestsOff
    fileprivate let count: Int?

    /// A gate that is always open, for a read made outside the usage service.
    public static let open = UsageRequestsOff().gate(for: "")

    public var isWanted: Bool { off.isWanted(provider, count: count) }

    /// Runs `body` only while the work is still wanted, as one step with the check:
    /// the request cannot be turned off, and the copies deleted, in the middle. A
    /// credential copy is made in here.
    public func ifWanted(_ body: () -> Void) {
        off.ifWanted(provider, count: count, body)
    }
}

/// Live subscription quota, read from each vendor's own usage endpoint using the
/// token their CLI already stored.
///
/// A local transcript cannot report an account-wide quota, and local caches go
/// stale. The endpoints are the same ones the CLIs call, reached with the same
/// tokens, and nothing but the request itself leaves the machine.
///
/// A provider whose usage request is turned off (`UsageRequestsOff`) is left out of
/// all of it: no credential is read, no request goes out, the meters it had are
/// dropped, and every copy of a credential kept for it is deleted.
public actor LiveUsageService {
    private var cache: [String: LiveUsage] = [:]
    /// Every dictionary below is keyed by `ProviderAccount.key`, provider and home
    /// together: two providers can be given one home, and keyed by the home alone a
    /// token read for one was sent to the other's endpoint.
    ///
    /// When each login was last asked. Each login has its own clock: on one shared
    /// per provider, a login whose token was refused waited out every other login's
    /// round before it was asked again, close to six minutes.
    private var lastAttempt: [String: Date] = [:]
    /// Logins with a request out. A wake, a finished run and "Refresh usage now" can
    /// each ask while a round is running, and a login is never asked twice at once.
    private var inFlight: Set<String> = []
    /// When each login's meters were last read, for the "updated" tag.
    private var readAt: [String: Date] = [:]
    /// Tokens are held so a refresh does not re-read the keychain, which is what a
    /// user sees as a repeating access prompt. Each is held with the provider's
    /// revision of the stored credential, checked before every use.
    private var tokenCache: [String: HeldToken] = [:]
    /// When each account's credential may be read again after a failure, and what
    /// that failure was. A refused read is not retried on the ordinary clock: that
    /// turned one dismissed dialog into a dialog every five minutes for as long as
    /// the app stayed open.
    private var credentialRetry: [String: CredentialHold] = [:]
    /// Per account, because each account is its own request and its own limit.
    private var rateLimits: [String: RateLimitBackoff] = [:]
    /// Pauses stored by the build before this one, keyed by home alone, until the
    /// scan finds the one login with that home.
    private var legacyRateLimits: [String: RateLimitBackoff] = [:]
    /// Which providers' usage request is off, asked at each moment of use.
    private let requestsOff: UsageRequestsOff
    /// How many times each provider's request had been turned off when a round last
    /// looked. One turned off and on again between two rounds was never seen off, and
    /// what is held for it is dropped all the same.
    private var offsSeen: [String: Int] = [:]
    /// The providers that were off at the latest round, to tell one newly turned off
    /// or back on.
    private var off: Set<String> = []
    private static let deniedBackoff: TimeInterval = 6 * 3_600
    private static let missingBackoff: TimeInterval = 1_800
    /// Stored meters older than the refresh window still beat an empty card; the
    /// card shows their age while the first fetch replaces them.
    private static let restoreWindow: TimeInterval = 3_600
    private let session: URLSession
    private let plugins: [any ProviderPlugin]
    private let storeURL: URL?

    private struct HeldToken {
        let token: CredentialToken
        let revision: String?
    }

    private struct CredentialHold {
        let until: Date
        let failure: CredentialFailure
        /// The credential's revision when the read failed. A login that signs in
        /// again moves it, and is then read without waiting out the hold.
        let revision: String?
    }

    /// What survives a relaunch: the last numbers, and any pause an endpoint asked
    /// for. Without the pause, every relaunch started clean and fired a request at
    /// once, so a development loop of rebuild-and-run walked back into the limit it
    /// was being held for and kept it alive. Pauses are keyed by provider and home.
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
        /// produced none for them: a held, refused, expired, signed-out or failed
        /// request is not evidence that the meters moved. By account id.
        var retained: Set<String>
        /// Why each account got nothing this round, by account id.
        var reasons: [String: String]
    }

    public init(plugins: [any ProviderPlugin] = ProviderRegistry.builtIn, storeDirectory: URL? = SettingsStore.defaultDirectory, requestsOff: UsageRequestsOff = UsageRequestsOff()) {
        self.requestsOff = requestsOff
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpAdditionalHeaders = [:]
        session = URLSession(configuration: configuration)
        self.plugins = plugins
        storeURL = storeDirectory?.appending(path: "live-usage.json")
    }

    public func current() -> [String: LiveUsage] { cache }

    /// The pause in force for an account, if any.
    public func rateLimit(for account: ProviderAccount) -> RateLimitBackoff? { rateLimits[account.key] }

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
    /// Meters of a provider whose usage request is off are not read back.
    public func restore(now: Date = .now) {
        guard cache.isEmpty, let storeURL,
              let data = try? Data(contentsOf: storeURL),
              let stored = Self.decodeStore(data) else { return }
        let off = requestsOff.current
        for (providerID, value) in stored.usage where !off.contains(providerID) {
            guard plugins.contains(where: { $0.id == providerID }), let fetchedAt = value.fetchedAt else { continue }
            let age = now.timeIntervalSince(fetchedAt)
            guard age >= 0, age < Self.restoreWindow else { continue }
            // Meters stored before they carried their login's id are kept too. That
            // build marked a login's kept meters old by its name, with when they were
            // really read; such a meter keeps that time and its mark, so a reading
            // carried through failed refreshes never passes for new. Others take the
            // round's time. The card matches them by name until the scan has found
            // the logins, and the first refresh then ties them to the one login of
            // that name (`adoptLegacy`).
            var usage = value
            usage.gauges = value.gauges.map { gauge in
                guard gauge.account == nil else { return gauge }
                return gauge.read(at: gauge.group.flatMap { value.stale?[$0]?.since } ?? fetchedAt)
            }
            let ids = Set(usage.gauges.compactMap(\.account))
            let legacyNames = Set(usage.gauges.filter { $0.account == nil }.compactMap(\.group))
            usage.stale = value.stale?.filter { ids.contains($0.key) || legacyNames.contains($0.key) }
            if usage.stale?.isEmpty == true { usage.stale = nil }
            cache[providerID] = usage
            // Treat the stored fetch as this run's attempt, so the loop waits out the
            // remainder of the window instead of going straight to the keychain. Each
            // login's reading time is its own meters' time where they carry one.
            for id in ids {
                lastAttempt["\(providerID):\(id)"] = fetchedAt
                readAt["\(providerID):\(id)"] = usage.gauges.filter { $0.account == id }.compactMap(\.readAt).max() ?? fetchedAt
            }
        }
        // A pause that has already passed is over; the attempt count it carried is
        // kept, so a limit still in force doubles from where it left off. A pause
        // stored by home alone waits for the scan to say which login has that home.
        for (key, hold) in stored.rateLimits where hold.retryAt != nil {
            if plugins.contains(where: { key.hasPrefix("\($0.id):") }) {
                rateLimits[key] = hold
            } else {
                legacyRateLimits[key] = hold
            }
        }
    }

    /// Ties what the build before this one stored to the logins the scan found:
    /// meters, and their old marks with their own times, to the one login of the
    /// provider with their name, pauses to the one login with their home. Where two
    /// logins share the name or home, which one it was cannot be told, and the stored
    /// meters are dropped rather than shown for the wrong one. A hidden login could
    /// have been the owner too, and its name is not known here, so a provider with
    /// any hidden login (`providersWithHidden`) adopts no stored meter at all. A
    /// provider with no logins found yet is left as it is.
    private func adoptLegacy(_ accounts: [ProviderAccount], providersWithHidden: Set<String>) {
        for (providerID, usage) in cache where usage.gauges.contains(where: { $0.account == nil }) {
            let own = accounts.filter { $0.providerID == providerID }
            guard !own.isEmpty else { continue }
            let anyHidden = providersWithHidden.contains(providerID)
            var adopted = usage
            var adoptedIDs: [String: Date] = [:]
            var marks = usage.stale?.filter { key, _ in usage.gauges.contains { $0.account == key } } ?? [:]
            adopted.gauges = usage.gauges.compactMap { gauge in
                guard gauge.account == nil else { return gauge }
                let named = own.filter { $0.name == gauge.group }
                guard !anyHidden, named.count == 1 else { return nil }
                let account = named[0]
                if let name = gauge.group, let mark = usage.stale?[name] { marks[account.id] = mark }
                let read = gauge.readAt ?? usage.fetchedAt
                if let read { adoptedIDs[account.id] = max(adoptedIDs[account.id] ?? read, read) }
                return UsageGauge(id: gauge.baseID, label: gauge.label, percentage: gauge.percentage, detail: gauge.detail, isEstimated: gauge.isEstimated, resetsAt: gauge.resetsAt, spend: gauge.spend, windowLength: gauge.windowLength, readAt: read)
                    .grouped(as: account.name, account: account.id)
            }
            for (id, read) in adoptedIDs {
                let key = "\(providerID):\(id)"
                if lastAttempt[key] == nil { lastAttempt[key] = usage.fetchedAt ?? read }
                if readAt[key] == nil { readAt[key] = read }
            }
            adopted.stale = marks.isEmpty ? nil : marks
            cache[providerID] = adopted
        }
        for (home, hold) in legacyRateLimits {
            let matching = accounts.filter { $0.id == home }
            guard !matching.isEmpty else { continue }
            legacyRateLimits[home] = nil
            guard matching.count == 1 else { continue }
            if rateLimits[matching[0].key] == nil { rateLimits[matching[0].key] = hold }
        }
    }

    private func persist() {
        guard let storeURL else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = Store(usage: cache, rateLimits: legacyRateLimits.merging(rateLimits.filter { $0.value.retryAt != nil }) { _, new in new })
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    /// "Refresh usage now" is the user asking on purpose, so it clears every credential
    /// backoff, drops the tokens held in memory, and lets the app read the keychain
    /// again straight away. A pause an endpoint asked for stays in force: asking again
    /// is how it gets longer, and the card says when the next try is.
    public func resetCredentialBackoff() {
        credentialRetry.removeAll()
        tokenCache.removeAll()
        lastAttempt.removeAll()
    }

    /// Stale-while-revalidate: the cached value stays visible while a refresh runs,
    /// and a failure never blanks a good reading. `minimumInterval` lets a caller
    /// that just watched a run finish ask sooner than the ordinary interval. Only the
    /// logins whose own clock is due are asked.
    /// `providersWithHidden` names the providers with a login hidden in Settings,
    /// which could have owned a meter stored by name.
    public func refreshIfNeeded(accounts: [ProviderAccount], interval: TimeInterval = 300, minimumInterval: TimeInterval? = nil, providersWithHidden: Set<String> = [], now: Date = .now) async -> [String: LiveUsage] {
        let wait = minimumInterval ?? interval
        let (off, timesTurnedOff, gates) = requestsOff.start(plugins.map(\.id))
        turnOff(off, timesTurnedOff: timesTurnedOff)
        adoptLegacy(accounts, providersWithHidden: providersWithHidden)
        var due: [(any ProviderPlugin, [ProviderAccount], UsageRequestGate)] = []
        for plugin in plugins where !off.contains(plugin.id) {
            // A fetch before the first scan has found any account is not an attempt,
            // it is a fetch with nothing to fetch. Recording it as one held the card
            // blank for the whole refresh window after every launch.
            let providerAccounts = accounts.filter { account in
                guard account.providerID == plugin.id, !inFlight.contains(account.key) else { return false }
                return lastAttempt[account.key].map { now.timeIntervalSince($0) >= wait } ?? true
            }
            guard !providerAccounts.isEmpty, let gate = gates[plugin.id] else { continue }
            for account in providerAccounts {
                lastAttempt[account.key] = now
                inFlight.insert(account.key)
            }
            due.append((plugin, providerAccounts, gate))
        }
        guard !due.isEmpty else { return cache }
        // Providers refresh together, so one slow endpoint does not delay another.
        typealias Answer = (providerID: String, asked: [ProviderAccount], gate: UsageRequestGate, result: FetchResult?)
        let results = await withTaskGroup(of: Answer.self, returning: [Answer].self) { group in
            for (plugin, providerAccounts, gate) in due {
                group.addTask { (plugin.id, providerAccounts, gate, await self.fetch(plugin, accounts: providerAccounts, gate: gate, now: now)) }
            }
            var collected: [Answer] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (providerID, asked, gate, result) in results {
            inFlight.subtract(asked.map(\.key))
            // Turned off while the request was out, even if on again since: its
            // answer is not shown. The next round drops the clocks of its logins
            // (`turnOff`), so they are asked afresh.
            guard let result, gate.isWanted else { continue }
            cache[providerID] = merged(result, asked: asked, previous: cache[providerID], providerID: providerID, now: now)
        }
        persist()
        return cache
    }

    /// Takes the providers in `off` out of the service: their meters are replaced by
    /// a note saying where limits come from now, everything held for their logins is
    /// forgotten, and every credential copy kept for them is deleted, whichever login
    /// it was for: one hidden or gone since is not among the logins of a round. That
    /// is done on every round while they are off, not once: a request already on its
    /// way when the owner turned it off may still make a copy, and a delete can fail,
    /// as with the keychain locked. It asks the keychain for names only.
    /// A pause an endpoint asked for stays, as with "Refresh usage now". A provider
    /// turned back on loses the note and is asked on the same round, its clocks being
    /// gone.
    private func turnOff(_ off: Set<String>, timesTurnedOff offs: [String: Int]) {
        let before = cache
        for providerID in self.off.subtracting(off) { cache[providerID] = nil }
        self.off = off
        for plugin in plugins {
            let offAndOnUnseen = !off.contains(plugin.id) && offs[plugin.id] != offsSeen[plugin.id]
            offsSeen[plugin.id] = offs[plugin.id]
            if off.contains(plugin.id) {
                cache[plugin.id] = LiveUsage(note: plugin.usageRequestOffText)
                forget(plugin)
                plugin.discardAllCachedCredentials()
            } else if offAndOnUnseen {
                cache[plugin.id] = nil
                forget(plugin)
            }
        }
        if cache != before { persist() }
    }

    /// Drops everything held in memory for a provider's logins.
    private func forget(_ plugin: any ProviderPlugin) {
        let ofProvider: (String) -> Bool = { $0.hasPrefix("\(plugin.id):") }
        tokenCache = tokenCache.filter { !ofProvider($0.key) }
        credentialRetry = credentialRetry.filter { !ofProvider($0.key) }
        lastAttempt = lastAttempt.filter { !ofProvider($0.key) }
        readAt = readAt.filter { !ofProvider($0.key) }
    }

    /// One provider's meters after a round. A login this round said nothing new
    /// about keeps its last meters, beside the logins that did answer, marked old
    /// with why: dropping them made one login's expired or refused token take its
    /// meters off the card until the next round. A login not asked this round keeps
    /// its meters and its marks exactly as they were.
    private func merged(_ result: FetchResult, asked: [ProviderAccount], previous: LiveUsage?, providerID: String, now: Date) -> LiveUsage {
        guard let previous else { return result.usage }
        let askedIDs = Set(asked.map(\.id))
        let names = Dictionary(asked.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let untouched = previous.gauges.filter { $0.account.map { !askedIDs.contains($0) } ?? false }
        // Kept under the login's current name, so a rename made while its refresh
        // fails still shows the new name.
        let kept = previous.gauges
            .filter { $0.account.map(result.retained.contains) ?? false }
            .map { gauge in gauge.account.flatMap { names[$0] }.map(gauge.named) ?? gauge }
        var merged = result.usage
        merged.gauges += kept + untouched
        var stale = previous.stale?.filter { id, _ in !askedIDs.contains(id) } ?? [:]
        stale.merge(staleMarks(kept, providerID: providerID, previous: previous, reasons: result.reasons, now: now)) { _, new in new }
        merged.stale = stale.isEmpty ? nil : stale
        if result.usage.fetchedAt == nil, !merged.gauges.isEmpty { merged.fetchedAt = previous.fetchedAt }
        if merged.gauges.isEmpty { merged.note = result.usage.note ?? previous.note }
        return merged
    }

    /// Marks the accounts whose meters were kept from an earlier round, so old numbers
    /// are not taken for new ones: a token that expired overnight kept a month-old
    /// spend on the card unremarked.
    private func staleMarks(_ kept: [UsageGauge], providerID: String, previous: LiveUsage, reasons: [String: String], now: Date) -> [String: StaleAccount] {
        var stale: [String: StaleAccount] = [:]
        for id in Set(kept.compactMap(\.account)) {
            // A spend reading carries its own time, which the provider's shared fetch
            // time, moved on by the other logins, does not.
            let spentAt = kept.filter { $0.account == id }.compactMap(\.spend?.asOf).min()
            stale[id] = StaleAccount(
                reason: reasons[id] ?? "no new numbers",
                since: previous.stale?[id]?.since ?? readAt["\(providerID):\(id)"] ?? spentAt ?? previous.fetchedAt ?? now
            )
        }
        return stale
    }

    /// Every account is asked separately and its meters carry that account's id.
    /// Nil when the provider's usage request was turned off since the round took its
    /// gate, even if it is on again: a round waits its turn here, and the owner may
    /// have turned it off meanwhile. Nothing is read or sent then. The gate is asked
    /// again before each login's credential, after it, and as each request goes out,
    /// and the provider's own read asks it between its steps (`credential(for:gate:)`).
    /// What a read that was cut short left held here is dropped right after it; it
    /// made no copy (`UsageRequestGate.ifWanted`).
    private func fetch(_ plugin: any ProviderPlugin, accounts: [ProviderAccount], gate: UsageRequestGate, now: Date) async -> FetchResult? {
        func isOff() -> Bool { !gate.isWanted }
        guard !isOff() else { return nil }

        var notes: [String] = []
        var reasons: [String: String] = [:]
        var retained: Set<String> = []
        func record(_ account: ProviderAccount, _ text: String) {
            notes.append("\(account.name): \(text)")
            reasons[account.id] = text
        }
        // Keychain reads stay serial: two overlapping reads can put two permission
        // dialogs on screen at once. Only the network requests run together.
        var resolved: [(account: ProviderAccount, token: CredentialToken)] = []
        for account in accounts {
            guard !isOff() else { return nil }
            if let hold = rateLimits[account.key], hold.isHolding(at: now), let retryAt = hold.retryAt {
                record(account, "rate limited, next try \(retryAt.relativeAgentFutureDescription)")
                retained.insert(account.id)
                continue
            }
            let token = token(for: account, plugin: plugin, gate: gate, now: now)
            guard !isOff() else {
                forget(plugin)
                return nil
            }
            switch token {
            case .failure(.notSignedIn): record(account, "not signed in")
            case .failure(.expired): record(account, "token expired; use the CLI once to refresh it")
            case .failure(.denied): record(account, "keychain access refused")
            case .success(let value): resolved.append((account, value))
            }
            if reasons[account.id] != nil { retained.insert(account.id) }
        }
        guard !isOff() else { return nil }

        var outcomes: [String: UsageOutcome] = [:]
        let sent = await withTaskGroup(of: (String, UsageOutcome?).self, returning: Bool.self) { group in
            for entry in resolved {
                group.addTask {
                    // Each request waits its turn to start, so each asks for itself.
                    guard gate.isWanted else { return (entry.account.id, nil) }
                    return (entry.account.id, await plugin.fetchUsage(token: entry.token, account: entry.account, session: self.session))
                }
            }
            var all = true
            for await (id, outcome) in group {
                if let outcome { outcomes[id] = outcome } else { all = false }
            }
            return all
        }
        guard sent else { return nil }

        var gauges: [UsageGauge] = []
        for entry in resolved {
            guard let outcome = outcomes[entry.account.id] else { continue }
            let key = entry.account.key
            if let note = outcome.note {
                record(entry.account, note)
                // Only a rejected token is worth another keychain read. Clearing the
                // cache on any error at all meant a single unreachable request cost
                // the user a fresh access prompt five minutes later.
                if outcome.unauthorized {
                    tokenCache[key] = nil
                    plugin.discardCachedCredential(for: entry.account)
                }
            }
            if outcome.rateLimited {
                rateLimits[key, default: RateLimitBackoff()].noteRateLimited(retryAfter: outcome.retryAfter, now: now)
            } else if !outcome.gauges.isEmpty {
                rateLimits[key] = nil
            }
            if outcome.gauges.isEmpty {
                retained.insert(entry.account.id)
            } else {
                readAt[key] = now
            }
            // Stamped with the round's time where the provider did not say, so a
            // forecast knows how old the reading is.
            gauges += outcome.gauges.map { $0.grouped(as: entry.account.name, account: entry.account.id).read(at: now) }
        }
        let usage = LiveUsage(
            gauges: gauges,
            fetchedAt: gauges.isEmpty ? nil : now,
            note: gauges.isEmpty ? (notes.first ?? "\(plugin.displayName) reported no quota windows.") : nil
        )
        return FetchResult(usage: usage, retained: retained, reasons: reasons)
    }

    private func token(for account: ProviderAccount, plugin: any ProviderPlugin, gate: UsageRequestGate, now: Date) -> Result<CredentialToken, CredentialFailure> {
        let key = account.key
        // Asked on every use. A token held past a rotation was sent anyway, refused,
        // and the login's meters were dropped with it. Reused only when both
        // revisions are known and equal: two unknown ones say nothing about whether
        // the login changed, as after signing in to another account.
        let revision = plugin.credentialRevision(for: account)
        if let held = tokenCache[key] {
            if !held.token.isExpired, let revision, held.revision == revision { return .success(held.token) }
            tokenCache[key] = nil
        }
        if let hold = credentialRetry[key], hold.until > now {
            let signedInAgain = hold.failure == .notSignedIn && hold.revision != revision
            if !signedInAgain { return .failure(hold.failure) }
        }
        // The revision above asked the keychain too, and may have taken a while.
        guard gate.isWanted else { return .failure(.notSignedIn) }
        let result = plugin.credential(for: account, gate: gate)
        switch result {
        case .success(let value):
            tokenCache[key] = HeldToken(token: value, revision: revision)
            credentialRetry[key] = nil
        case .failure(.denied):
            credentialRetry[key] = CredentialHold(until: now.addingTimeInterval(Self.deniedBackoff), failure: .denied, revision: revision)
        case .failure(.expired):
            // No backoff: the provider checks whether the stored item has changed
            // before reading it again, and that check raises no dialog, so asking on
            // the ordinary clock costs nothing and picks the refreshed token up
            // within one refresh of the CLI writing it.
            credentialRetry[key] = nil
        case .failure(.notSignedIn):
            credentialRetry[key] = CredentialHold(until: now.addingTimeInterval(Self.missingBackoff), failure: .notSignedIn, revision: revision)
        }
        return result
    }
}
