import Foundation

/// Finds every provider's transcripts, folds them incrementally, and judges each
/// session's state with the provider's own rules, the process table, and the
/// settings. The result is one snapshot the UI can draw.
public actor SessionScanner {
    public struct Input: Sendable {
        public var settings: AppSettings
        public var contextWindows: [String: Int]
        public var table: ProcessTable?
        public var now: Date

        public init(settings: AppSettings = AppSettings(), contextWindows: [String: Int] = ModelContextWindows.defaults, table: ProcessTable? = nil, now: Date = .now) {
            self.settings = settings
            self.contextWindows = contextWindows
            self.table = table
            self.now = now
        }
    }

    private let fileManager = FileManager.default
    private let home: URL
    private let plugins: [any ProviderPlugin]
    private let maximumSessions = 80
    private static let headBytes = 64 * 1024
    private static let tailBytes = 768 * 1024
    private var cache: [String: CachedSession] = [:]
    /// Accounts re-derive once a minute, so a login created after launch is scanned
    /// without a restart, while a scan per transcript write stays cheap.
    private var accountCache: [String: (readAt: Date, key: String, accounts: [ProviderAccount])] = [:]
    /// When each session's process was last seen running a shell command. A scan can
    /// land in the gap between a command's shell exiting and its result reaching the
    /// transcript, and that gap looks exactly like a permission prompt, so a session
    /// that was running a moment ago is given the benefit of the doubt.
    private var lastExecuting: [String: Date] = [:]

    /// How far a process's kernel start time may sit from the harness's record of
    /// when its session registered. The harness registers within seconds of the
    /// process starting, and a pid is handed on only once its first process has
    /// exited, so a start time further off than this belongs to another process
    /// that happens to have the same number.
    public static let registryStartTolerance: TimeInterval = 5 * 60

    private struct CachedSession: Sendable {
        let modificationDate: Date
        let size: UInt64
        let session: AgentSession?
        let folder: any TranscriptFolder
        /// Byte offset just past the last complete line already folded into `folder`,
        /// so a grown file is parsed from here instead of from a full window.
        let consumedThrough: UInt64
    }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, plugins: [any ProviderPlugin] = ProviderRegistry.builtIn) {
        self.home = home
        self.plugins = plugins
    }

    /// Directories whose changes mean a rescan is worthwhile. Resolved and
    /// deduplicated, because separate logins often share one transcript directory
    /// through a symlink.
    public static func watchedDirectories(
        settings: AppSettings,
        plugins: [any ProviderPlugin] = ProviderRegistry.builtIn,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        contextWindows: [String: Int] = ModelContextWindows.defaults
    ) -> [URL] {
        var paths: [URL] = []
        for plugin in ProviderRegistry.enabled(settings, from: plugins, home: home) {
            let context = ProviderContext(settings: settings.provider(plugin.id), thresholds: settings.advanced, contextWindows: contextWindows, home: home)
            for account in plugin.accounts(context: context) {
                paths.append(contentsOf: plugin.transcriptRoots(for: account, context: context).map(resolved))
            }
            paths.append(contentsOf: plugin.watchedDirectories(context: context).map(resolved))
        }
        return deduplicated(paths).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func resolved(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func deduplicated(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    /// Whether a process the table lists is the one the harness recorded for a
    /// session, and not a later process that inherited its pid. Without a start time
    /// on either side there is nothing to compare, and the pid is trusted.
    public static func isSameProcess(_ link: SessionProcess, _ process: AgentProcess) -> Bool {
        guard let recorded = link.startedAt, let actual = process.startTime else { return true }
        return abs(actual.timeIntervalSince(recorded)) < registryStartTolerance
    }

    public func scan(_ input: Input) -> DashboardSnapshot {
        let now = input.now
        var seenKeys = Set<String>()
        var sessions: [AgentSession] = []
        var accounts: [ProviderAccount] = []
        var cachedQuotaFetchedAt: [String: Date] = [:]

        for plugin in ProviderRegistry.enabled(input.settings, from: plugins, home: home) {
            let providerSettings = input.settings.provider(plugin.id)
            let context = ProviderContext(settings: providerSettings, thresholds: input.settings.advanced, contextWindows: input.contextWindows, home: home, now: now)
            let providerAccounts = cachedAccounts(for: plugin, context: context)
            accounts.append(contentsOf: providerAccounts)
            if let newest = providerAccounts.compactMap(\.fetchedAt).max() { cachedQuotaFetchedAt[plugin.id] = newest }
            let accountGauges = providerAccounts.flatMap(\.gauges)

            // Exact session-to-process links, where the harness records them. A pid
            // counts only while the table lists it, and only when the kernel's start
            // time for it agrees with the harness's own record: the files of exited
            // processes linger, and the system hands a pid on to the next process.
            let live = Dictionary((input.table?.processes(for: plugin.id) ?? []).map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            var sessionProcesses: [String: (pid: Int32, account: ProviderAccount)] = [:]
            for account in providerAccounts {
                for (sessionID, link) in plugin.sessionProcesses(for: account) {
                    guard let process = live[link.pid], Self.isSameProcess(link, process) else { continue }
                    sessionProcesses[sessionID] = (link.pid, account)
                }
            }
            for entry in candidates(for: plugin, accounts: providerAccounts, context: context) {
                seenKeys.insert(cacheKey(plugin.id, entry.url))
                guard var session = cachedSession(for: entry, plugin: plugin, context: context) else { continue }
                guard providerSettings.sources.contains(session.source) else { continue }
                let sessionID = entry.url.deletingPathExtension().lastPathComponent
                // The harness's own record of which process runs this transcript
                // comes first; then the running process's account; then the
                // account's project list once the process has exited.
                let matchingProcesses = input.table?.processes(matching: session, home: home) ?? []
                if let exact = sessionProcesses[sessionID] {
                    session.processIdentifier = exact.pid
                    session.account = exact.account.name
                } else if let owner = matchingProcesses.compactMap(\.accountHome).compactMap({ path in providerAccounts.first { $0.home.standardizedFileURL.path == path } }).first {
                    session.account = owner.name
                } else if matchingProcesses.contains(where: { $0.accountHome == nil }),
                          let defaultHome = plugin.defaultAccountHome(home: home)?.standardizedFileURL.path,
                          let owner = providerAccounts.first(where: { $0.home.standardizedFileURL.path == defaultHome }) {
                    // A live process with the account variable unset runs under the
                    // default home. That outranks the project lists, where several
                    // homes can list the same folder.
                    session.account = owner.name
                } else if let owner = plugin.attributeAccount(for: session, accounts: providerAccounts) {
                    session.account = owner.name
                }
                sessions.append(judged(session, table: input.table, context: context, accountGauges: accountGauges))
            }
            // Sessions the provider reads from a store of its own rather than from a
            // transcript. They are judged the same way once they exist.
            for account in providerAccounts {
                for var session in plugin.sessions(for: account, context: context) {
                    guard providerSettings.sources.contains(session.source) else { continue }
                    if session.account == nil { session.account = account.name }
                    guard let aged = refreshedState(session, now: now, thresholds: context.thresholds) else { continue }
                    sessions.append(judged(aged, table: input.table, context: context, accountGauges: accountGauges))
                }
            }
        }
        // Entries whose files have left the candidate set would otherwise sit in the
        // cache for as long as the app runs.
        if cache.count > seenKeys.count {
            for key in cache.keys where !seenKeys.contains(key) { cache.removeValue(forKey: key) }
        }
        let liveSessionIDs = Set(sessions.map(\.id))
        if lastExecuting.count > liveSessionIDs.count {
            for key in lastExecuting.keys where !liveSessionIDs.contains(key) { lastExecuting.removeValue(forKey: key) }
        }
        return DashboardSnapshot(
            sessions: sessions.sorted { $0.lastActive > $1.lastActive },
            scannedAt: now,
            cachedQuotaFetchedAt: cachedQuotaFetchedAt,
            accounts: accounts,
            openSessionHorizon: input.settings.advanced.openSessionHorizon
        )
    }

    private func judged(_ session: AgentSession, table: ProcessTable?, context: ProviderContext, accountGauges: [UsageGauge]) -> AgentSession {
        var session = session
        if let table {
            session = table.apply(to: session, home: home)
            session = holdRecentlyExecuting(session, table: table, now: context.now, grace: context.thresholds.executingGrace)
        }
        if !accountGauges.isEmpty { session.gauges = accountGauges + session.gauges }
        return session
    }

    private func cachedAccounts(for plugin: any ProviderPlugin, context: ProviderContext) -> [ProviderAccount] {
        let key = "\(context.settings.extraHomes)|\(context.settings.accountNames)|\(context.settings.hiddenAccounts.sorted())"
        if let cached = accountCache[plugin.id], cached.key == key, context.now.timeIntervalSince(cached.readAt) < 60 {
            return cached.accounts
        }
        let accounts = plugin.accounts(context: context)
        accountCache[plugin.id] = (context.now, key, accounts)
        return accounts
    }

    private func cacheKey(_ providerID: String, _ url: URL) -> String {
        "\(providerID):\(url.path)"
    }

    private struct Candidate { let url: URL; let modified: Date; let size: UInt64 }

    /// The transcripts to fold this scan, newest first. A provider with an index of
    /// its own names them; otherwise the transcript roots are walked. Roots are
    /// walked once even when several logins share one through a symlink.
    private func candidates(for plugin: any ProviderPlugin, accounts: [ProviderAccount], context: ProviderContext) -> [Candidate] {
        var found: [Candidate] = []
        var seenPaths = Set<String>()
        var walkedRoots = Set<String>()
        for account in accounts {
            if let listed = plugin.transcriptCandidates(for: account, context: context) {
                for url in listed.map(Self.resolved) where seenPaths.insert(url.path).inserted {
                    if let candidate = candidate(at: url) { found.append(candidate) }
                }
                continue
            }
            for root in plugin.transcriptRoots(for: account, context: context).map(Self.resolved) where walkedRoots.insert(root.path).inserted {
                for candidate in recentJSONLFiles(in: root, plugin: plugin, limit: maximumSessions) where seenPaths.insert(candidate.url.path).inserted {
                    found.append(candidate)
                }
            }
        }
        return found.sorted { $0.modified > $1.modified }
    }

    private static let candidateKeys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey, .isDirectoryKey]

    private func candidate(at url: URL) -> Candidate? {
        guard let values = try? url.resourceValues(forKeys: Self.candidateKeys), values.isRegularFile == true else { return nil }
        return Candidate(url: url, modified: values.contentModificationDate ?? .distantPast, size: UInt64(values.fileSize ?? 0))
    }

    private func recentJSONLFiles(in root: URL, plugin: any ProviderPlugin, limit: Int) -> [Candidate] {
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: Array(Self.candidateKeys), options: [.skipsHiddenFiles]) else { return [] }
        var candidates: [Candidate] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Self.candidateKeys)
            // Providers can skip whole directories (Claude's `subagents`), which saves
            // a stat per file for hundreds of files the walk would only discard.
            if values?.isDirectory == true, plugin.skipsDirectory(named: url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard url.pathExtension == "jsonl", values?.isRegularFile == true else { continue }
            candidates.append(Candidate(url: url, modified: values?.contentModificationDate ?? .distantPast, size: UInt64(values?.fileSize ?? 0)))
        }
        return Array(candidates.sorted { $0.modified > $1.modified }.prefix(limit))
    }

    /// Keeps a session working while its process is running a command, and for a
    /// short while after the last time it was seen doing so. Without the hold, a
    /// single scan taken in the moment between a shell exiting and its output being
    /// written reads as a question and raises a notice for work that never stopped.
    /// Spelt `.some(true)` rather than `true`: only Swift 6.2 and later read bare
    /// boolean literals over a `Bool?` as exhaustive, and CI builds on 6.0.
    private func holdRecentlyExecuting(_ session: AgentSession, table: ProcessTable, now: Date, grace: TimeInterval) -> AgentSession {
        switch table.isExecuting(session, home: home) {
        case .some(true):
            lastExecuting[session.id] = now
            return session
        case .some(false):
            guard session.state == .waiting, let seen = lastExecuting[session.id], now.timeIntervalSince(seen) < grace else { return session }
            var held = session
            held.state = .working
            return held
        case .none:
            // No process could be matched, so the table says nothing either way.
            return session
        }
    }

    private func cachedSession(for entry: Candidate, plugin: any ProviderPlugin, context: ProviderContext) -> AgentSession? {
        let key = cacheKey(plugin.id, entry.url)
        let now = context.now
        if let cached = cache[key], cached.modificationDate == entry.modified, cached.size == entry.size {
            return refreshedState(settled(cached.session, transcript: entry.url, plugin: plugin, context: context), now: now, thresholds: context.thresholds)
        }
        let id = entry.url.deletingPathExtension().lastPathComponent
        var folder: any TranscriptFolder
        let read: (lines: [String], consumedThrough: UInt64)
        if let cached = cache[key],
           entry.size >= cached.size,
           entry.size >= cached.consumedThrough,
           entry.size - cached.consumedThrough <= UInt64(Self.headBytes + Self.tailBytes) {
            // The file only grew, and by less than a full window: fold in the new
            // bytes alone. An active transcript gains a few KB per write; re-reading
            // and re-parsing an 832 KB window for each one was the scanner's
            // dominant steady-state cost.
            folder = cached.folder
            read = Self.readAppended(entry.url, from: cached.consumedThrough, size: entry.size)
        } else {
            folder = plugin.makeFolder(context: context)
            read = Self.readWindow(entry.url, size: entry.size)
        }
        for line in read.lines { folder.ingest(line: line) }
        let session = folder.finalize(sessionID: id, now: now)
        cache[key] = CachedSession(modificationDate: entry.modified, size: entry.size, session: session, folder: folder, consumedThrough: read.consumedThrough)
        return refreshedState(settled(session, transcript: entry.url, plugin: plugin, context: context), now: now, thresholds: context.thresholds)
    }

    /// Checked on every scan, cached or not: the session's agents write their own
    /// transcripts and its commands their own output files, and none of that moves
    /// the session transcript the cache is keyed on.
    private func settled(_ session: AgentSession?, transcript: URL, plugin: any ProviderPlugin, context: ProviderContext) -> AgentSession? {
        session.map { plugin.settle($0, transcript: transcript, context: context) }
    }

    /// Head and tail of a file too big to read whole, plus the offset a later
    /// incremental read may resume from: just past the last complete line. A torn
    /// trailing line is still handed to the parser - it may be complete but simply
    /// unterminated - and folding it again after the next append is harmless.
    public static func readWindow(_ url: URL, size: UInt64) -> (lines: [String], consumedThrough: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], 0) }
        defer { try? handle.close() }
        let headLength = min(size, UInt64(headBytes))
        let head = (try? handle.read(upToCount: Int(headLength))) ?? Data()
        let start = size > UInt64(headBytes + tailBytes) ? size - UInt64(tailBytes) : UInt64(headBytes)
        var tail = Data()
        if size > headLength {
            try? handle.seek(toOffset: start)
            tail = (try? handle.readToEnd()) ?? Data()
        }
        // Decode slices independently and lossily: an arbitrary byte boundary can bisect UTF-8.
        // Incomplete boundary JSON records are rejected by the parser, while valid nearby records survive.
        var lines = nonEmptyLines(String(decoding: head, as: UTF8.self))
        lines.append(contentsOf: nonEmptyLines(String(decoding: tail, as: UTF8.self)))
        let consumed = tail.isEmpty
            ? UInt64(lineTerminatedLength(of: head))
            : start + UInt64(lineTerminatedLength(of: tail))
        return (lines, consumed)
    }

    /// Only the bytes a file gained since `offset`, which the caller guarantees sits
    /// just past a newline.
    public static func readAppended(_ url: URL, from offset: UInt64, size: UInt64) -> (lines: [String], consumedThrough: UInt64) {
        guard size > offset, let handle = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        let lines = nonEmptyLines(String(decoding: data, as: UTF8.self))
        return (lines, offset + UInt64(lineTerminatedLength(of: data)))
    }

    /// Byte length of the data up to and including its last newline. Measured on the
    /// raw bytes, not the decoded string, so a torn multi-byte character cannot skew
    /// the offset.
    private static func lineTerminatedLength(of data: Data) -> Int {
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return 0 }
        return lastNewline - data.startIndex + 1
    }

    private static func nonEmptyLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Ages a session whose deadline has passed. The deadline comes from the parser
    /// or the provider's probe: a flat rule here was a second, shorter staleness rule
    /// that silently undid the longer hold a session gets while a background agent is
    /// still running, and reported it idle mid-run.
    private func refreshedState(_ session: AgentSession?, now: Date, thresholds: StateThresholds) -> AgentSession? {
        guard let session, session.state == .working else { return session }
        let deadline = session.staleAfter ?? session.lastActive.addingTimeInterval(thresholds.quietTurn)
        guard now >= deadline else { return session }
        var stale = session
        stale.state = .idle
        stale.completionSignal = false
        return stale
    }
}
