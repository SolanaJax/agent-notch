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
        /// The paths the watcher reported since the last scan. Nil when nobody can
        /// say what changed, as on the fallback timer, and then every transcript
        /// folder is walked.
        public var changedPaths: Set<String>?
        /// What Claude Code's opt-in status line and lifecycle events said. Empty when
        /// neither is installed, and then it changes nothing.
        public var evidence: SessionEvidenceStore
        /// Claude background sessions from `claude agents`, when that setting is on.
        public var listed: [AgentSession]

        public init(settings: AppSettings = AppSettings(), contextWindows: [String: Int] = ModelContextWindows.defaults, table: ProcessTable? = nil, now: Date = .now, changedPaths: Set<String>? = nil, evidence: SessionEvidenceStore = SessionEvidenceStore(), listed: [AgentSession] = []) {
            self.settings = settings
            self.contextWindows = contextWindows
            self.table = table
            self.now = now
            self.changedPaths = changedPaths
            self.evidence = evidence
            self.listed = listed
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
    /// Transcripts skipped for sharing an id with a newer one, logged once each.
    private var reportedDuplicates: Set<String> = []
    /// Sessions whose process another agent started (`ProcessTable.startedByAgent`),
    /// as provider and session id. They are that agent's work and not listed, and
    /// remembered here for as long as their transcript is a candidate, so one is not
    /// listed, or announced as finished, once its process has exited either. A
    /// process a person started for the same session, by resuming it, takes it out
    /// again: then it is a chat someone has open.
    private var agentRuns: Set<String> = []
    /// Every transcript the last walk of each root found, by path. While the watcher
    /// can name what changed, a scan checks those files alone instead of walking the
    /// root again: an agent at work writes several times a second, and every scan
    /// that followed walked about a thousand entries to find the same ninety
    /// transcripts, which was over half of what a scan cost.
    private var walked: [String: [String: Candidate]] = [:]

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
        /// The bytes just before `consumedThrough` and the file's inode, so a file
        /// replaced or rewritten in place is not taken for the one already folded.
        let boundary: Data
        let fileNumber: UInt64?
    }

    /// One read of a transcript: the lines, where a later read may resume, and what
    /// that later read checks before trusting the resume point.
    public struct TranscriptRead: Sendable {
        public var lines: [String]
        public var consumedThrough: UInt64
        public var skippedAt: Int?
        public var boundary = Data()
        public var fileNumber: UInt64?
    }

    /// How many bytes before the resume point are compared. Enough to cover the end
    /// of the last record, which carries its timestamp and so differs between two
    /// versions of a file even when they are the same length.
    private static let boundaryBytes = 256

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
                paths.append(contentsOf: plugin.watchedDirectories(for: account).map(resolved))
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
        var lingering: [LingeringProcess] = []
        var running: [RunningSession] = []
        var shared = Set<String>()
        var enabledProviders = Set<String>()
        var agentRunsSeen = Set<String>()

        for plugin in ProviderRegistry.enabled(input.settings, from: plugins, home: home) {
            enabledProviders.insert(plugin.id)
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
            var sessionProcesses: [String: (link: SessionProcess, process: AgentProcess, account: ProviderAccount)] = [:]
            // A conversation reopened while an earlier process for it still runs has a
            // live record for each. The newest is the one its panel talks to; the
            // others are only listed as running, so they can be found and ended.
            var older: [String: [(link: SessionProcess, process: AgentProcess)]] = [:]
            // Every session id with more than one live process, before anything is left
            // off the running list: which of them asked is then not known (`ApprovalGate.process`).
            var sharedIDs = Set<String>()
            var seenPIDs: [String: Set<pid_t>] = [:]
            var startedIDs = Set<String>()
            let started = Dictionary((input.table?.startedByAgent ?? []).filter { $0.providerID == plugin.id }.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            for account in providerAccounts {
                for (sessionID, link) in plugin.sessionProcesses(for: account) {
                    if let process = started[link.pid], Self.isSameProcess(link, process) {
                        startedIDs.insert(sessionID)
                        continue
                    }
                    guard let process = live[link.pid], Self.isSameProcess(link, process) else { continue }
                    // The same process found again, through a second login that is one
                    // folder on disk: still one process, the newest or an older one.
                    guard seenPIDs[sessionID, default: []].insert(process.pid).inserted else { continue }
                    if let known = sessionProcesses[sessionID] {
                        sharedIDs.insert(sessionID)
                        let newer = (link.startedAt ?? .distantPast) > (known.link.startedAt ?? .distantPast)
                        older[sessionID, default: []].append(newer ? (known.link, known.process) : (link, process))
                        guard newer else { continue }
                    }
                    sessionProcesses[sessionID] = (link, process, account)
                }
            }
            for sessionID in startedIDs {
                // An agent's run and a process a person started, both live under one
                // session: the person's is listed, and which of the two asked for
                // something is not known (`ApprovalGate.process`).
                if sessionProcesses[sessionID] == nil {
                    agentRuns.insert("\(plugin.id):\(sessionID)")
                } else {
                    sharedIDs.insert(sessionID)
                }
            }
            for sessionID in sessionProcesses.keys { agentRuns.remove("\(plugin.id):\(sessionID)") }
            // What the editor shows in a folder, asked at most once a scan and only
            // where a process may have been left behind.
            var screens: [String: EditorScreen?] = [:]
            func onScreen(_ workspace: String) -> EditorScreen? {
                if let known = screens[workspace] { return known }
                let found = plugin.sessionsOnScreen(workspace: workspace, home: home)
                screens.updateValue(found, forKey: workspace)
                return found
            }
            // A session is named by its transcript's file name, and the same name can
            // sit in two folders or two logins, one an old copy. Candidates come newest
            // first, so the first is the one kept; two sessions with one id would be two
            // rows for one chat, and the notices key on that id.
            var sessionIDs = Set<String>()
            for entry in candidates(for: plugin, accounts: providerAccounts, context: context, keeping: Set(sessionProcesses.keys), changed: input.changedPaths) {
                let sessionID = entry.url.deletingPathExtension().lastPathComponent
                guard sessionIDs.insert(sessionID).inserted else {
                    if reportedDuplicates.insert(entry.url.path).inserted {
                        Log.sessions.notice("skipped \(entry.url.path, privacy: .public), an older transcript with the id of a newer one")
                    }
                    continue
                }
                guard !agentRuns.contains("\(plugin.id):\(sessionID)") else {
                    agentRunsSeen.insert("\(plugin.id):\(sessionID)")
                    continue
                }
                seenKeys.insert(cacheKey(plugin.id, entry.url))
                guard var session = cachedSession(for: entry, plugin: plugin, context: context) else { continue }
                guard providerSettings.sources.contains(session.source) else { continue }
                // The harness's own record of which process runs this transcript
                // comes first; then the running process's account; then the
                // account's project list once the process has exited.
                let matchingProcesses = input.table?.processes(matching: session, home: home) ?? []
                if let exact = sessionProcesses[sessionID] {
                    session.account = exact.account.name
                    // The process stays in the folder the session started in. A fork's
                    // transcript can open in a subfolder of it, written mid-task. A chat
                    // resumed after its project folder was moved or renamed opens on
                    // records that name the old folder, while the transcript itself is
                    // filed under the new one, where the process runs.
                    let processFolder = exact.process.workingDirectory
                    let startedBelow = session.standardizedCWD.hasPrefix(processFolder + "/")
                    let movedHere = session.standardizedCWD != processFolder && plugin.files(entry.url, under: processFolder)
                    if startedBelow || movedHere {
                        session.cwd = processFolder
                    }
                    // A prompt on screen is the plainest sign the session is open.
                    session.attention = exact.link.waitingFor
                    // Only an editor panel leaves conversations running behind it; a
                    // terminal's sessions are each on a screen of their own.
                    // Nor is one with a command or an agent at work: a long command reads
                    // as waiting before the shell under it is counted, which is later.
                    let foldable = session.attention == nil && session.source == .editor && exact.process.tty == nil
                        && !exact.process.isExecuting && session.backgroundWork.isEmpty
                    // Only an idle session is folded away, not one merely not working: a
                    // slow tool, or a prompt an older harness does not record, reads as
                    // waiting. The harness calling it idle counts as idle: a chat forked
                    // mid-turn ends on a prompt, which reads as working for a while.
                    let idle = session.state == .idle || exact.link.idleSince != nil
                    // A lingering process whose window has moved on is closed as far as
                    // anyone can see, unless the editor shows it.
                    let superseded = foldable && idle && input.table?.isSuperseded(exact.process.pid, since: session.lastActive) == true
                    // Switching back to an older conversation leaves no start-time
                    // trail, so there only the editor's saved state can fold one away.
                    let leftBehind = foldable && idle && !superseded && input.table?.hasSibling(exact.process.pid) == true
                    let screen = superseded || leftBehind ? onScreen(exact.process.workingDirectory) : nil
                    if superseded, screen?.shown.contains(sessionID) != true {
                        if let ending = endable(session, sessionID: sessionID, link: exact.link, process: exact.process, screen: screen, transcript: entry, input: input) {
                            lingering.append(ending)
                        }
                        session = ProcessTable.dead(session)
                    } else if leftBehind, let screen, !screen.shown.isEmpty, !screen.shown.contains(sessionID),
                              // State saved before the session's last record cannot know
                              // whether the window moved on from it: a new conversation
                              // that answered within a minute is not in it yet.
                              screen.savedAt > session.lastActive {
                        session = ProcessTable.dead(session)
                    } else {
                        session.processIdentifier = exact.process.pid
                    }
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
                var settled = judged(session, table: input.table, context: context, accountGauges: accountGauges)
                // Applied last, over the transcript's reading and the shell check: the
                // harness knows a prompt is open, which neither can see.
                if settled.attention != nil { settled.state = .waiting }
                // Claude Code's own events, when installed, over all of the above: they
                // are said at the moment, where the transcript and table are read after.
                if plugin.id == "claude" {
                    let executing = input.table?.isExecuting(settled, home: home) == true
                    settled = input.evidence.applied(to: settled, now: now, executing: executing)
                }
                sessions.append(settled)
                if sharedIDs.contains(sessionID) { shared.insert(settled.id) }
                if let exact = sessionProcesses[sessionID] {
                    running.append(RunningSession(session: settled, process: exact.process, title: exact.link.title))
                    // The transcript's state is the newer process's doing, so an older one
                    // is listed only where the harness itself calls it idle, from an
                    // editor and running nothing. One in a terminal, or busy, may be
                    // someone's live work under a resumed id, and is not offered for ending.
                    for duplicate in older[sessionID] ?? [] where duplicate.process.tty == nil && !duplicate.process.isExecuting && duplicate.link.idleSince != nil {
                        running.append(RunningSession(session: ProcessTable.dead(settled), process: duplicate.process, title: duplicate.link.title))
                    }
                }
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
        sessions = Self.merged(sessions, listed: input.listed.filter { enabledProviders.contains($0.providerID) })
        // Entries whose files have left the candidate set would otherwise sit in the
        // cache for as long as the app runs.
        if cache.count > seenKeys.count {
            for key in cache.keys where !seenKeys.contains(key) { cache.removeValue(forKey: key) }
        }
        // Kept only while the transcript is still a candidate, like the cache above.
        agentRuns.formIntersection(agentRunsSeen)
        let liveSessionIDs = Set(sessions.map(\.id))
        if lastExecuting.count > liveSessionIDs.count {
            for key in lastExecuting.keys where !liveSessionIDs.contains(key) { lastExecuting.removeValue(forKey: key) }
        }
        return DashboardSnapshot(
            sessions: sessions.sorted { $0.lastActive > $1.lastActive },
            scannedAt: now,
            cachedQuotaFetchedAt: cachedQuotaFetchedAt,
            accounts: accounts,
            openSessionHorizon: input.settings.advanced.openSessionHorizon,
            lingering: lingering,
            running: running,
            sharedSessions: shared
        )
    }

    /// Background sessions laid over the scan. One whose transcript was read keeps
    /// it, with the listing's state, which comes from the harness and outranks the
    /// transcript, and is no longer judged closed for want of a process of its own:
    /// a background session's process is the supervisor's. One with no transcript
    /// yet is added as listed.
    public static func merged(_ sessions: [AgentSession], listed: [AgentSession]) -> [AgentSession] {
        guard !listed.isEmpty else { return sessions }
        var result = sessions
        var index = Dictionary(sessions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in listed {
            guard let at = index[entry.id] else {
                index[entry.id] = result.count
                result.append(entry)
                continue
            }
            var session = result[at]
            session.isBackground = true
            session.isClosed = false
            session.state = entry.state
            session.attention = entry.attention
            session.completionSignal = entry.completionSignal
            session.runFailed = entry.runFailed
            if session.title == nil { session.title = entry.title }
            if session.account == nil { session.account = entry.account }
            if session.processIdentifier == nil { session.processIdentifier = entry.processIdentifier }
            session.lastActive = max(session.lastActive, entry.lastActive)
            result[at] = session
        }
        return result
    }

    /// A superseded process that may be ended: the setting is on, it belongs to an
    /// editor rather than a terminal, nothing runs under it or is outstanding, the
    /// harness itself calls it idle in a record with a start time that agrees with the
    /// kernel's (`isSameProcess` trusts a record without one; this does not), and
    /// nothing has moved for `lingeringQuiet`. The
    /// editor's saved state must name what its window shows, so state this build
    /// cannot read ends nothing. It must also be whole, every editor's store on the
    /// folder read, and saved after the session went quiet: state older than that
    /// cannot know the window has moved on from it. Nor is one chosen that anything
    /// else shows in use: a lifecycle event or status line for it (`showsActivity`),
    /// or a listing of it as a background session. When in doubt, nothing is ended.
    private func endable(_ session: AgentSession, sessionID: String, link: SessionProcess, process: AgentProcess, screen: EditorScreen?, transcript: Candidate, input: Input) -> LingeringProcess? {
        guard input.settings.apps.endLingeringProcesses,
              session.source == .editor, process.tty == nil,
              session.state == .idle, session.pendingCalls.isEmpty, session.backgroundWork.isEmpty, !process.isExecuting,
              !input.evidence.showsActivity(for: sessionID, now: input.now),
              !input.listed.contains(where: { $0.id == session.id }),
              let screen, screen.isComplete, !screen.shown.isEmpty,
              let idleSince = link.idleSince, let startTime = process.startTime,
              let recordedStart = link.startedAt, abs(startTime.timeIntervalSince(recordedStart)) < Self.registryStartTolerance else { return nil }
        let quietSince = max(session.lastActive, idleSince, transcript.modified)
        guard input.now.timeIntervalSince(quietSince) >= input.settings.advanced.lingeringQuiet,
              screen.savedAt > quietSince else { return nil }
        // Every file is kept with the date it had when it was read, never a date taken
        // now, which could belong to a newer write the scan never saw. Each is checked
        // here and again right before the signal.
        guard let written = LingeringProcess.modificationDate(of: transcript.url.path),
              abs(written.timeIntervalSince(transcript.modified)) < 0.001,
              let record = link.record, let recorded = link.recordModified,
              LingeringProcess.modificationDate(of: record.path) == recorded,
              !screen.evidence.isEmpty else { return nil }
        var evidence = screen.evidence
        evidence[transcript.url.path] = written
        evidence[record.path] = recorded
        let ending = LingeringProcess(pid: process.pid, parentPID: process.parentPID, startTime: startTime, sessionID: sessionID, workspace: process.workingDirectory, quietSince: quietSince, evidence: evidence, rowID: session.id, record: record, recordedStart: recordedStart)
        guard ending.isUnchanged else { return nil }
        return ending
    }

    private func judged(_ session: AgentSession, table: ProcessTable?, context: ProviderContext, accountGauges: [UsageGauge]) -> AgentSession {
        var session = session
        if let table {
            session = table.apply(to: session, home: home)
            session = holdRecentlyExecuting(session, table: table, now: context.now, grace: context.thresholds.executingGrace)
            session.isClosed = session.processIdentifier == nil && table.isClosed(session, home: home)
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
    /// walked once even when several logins share one through a symlink. The
    /// transcripts of sessions in `keeping` are kept however old: an editor can hold
    /// a running session for days, and that is the kind to find and end.
    private func candidates(for plugin: any ProviderPlugin, accounts: [ProviderAccount], context: ProviderContext, keeping: Set<String>, changed: Set<String>?) -> [Candidate] {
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
                for candidate in recentJSONLFiles(in: root, plugin: plugin, limit: maximumSessions, keeping: keeping, changed: changed) where seenPaths.insert(candidate.url.path).inserted {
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

    private func recentJSONLFiles(in root: URL, plugin: any ProviderPlugin, limit: Int, keeping: Set<String>, changed: Set<String>?) -> [Candidate] {
        let known = walked[root.path]
        let checked = changed.flatMap { changed in known.flatMap { refreshed($0, changed: changed, root: root, plugin: plugin) } }
        let found = checked ?? walk(root, plugin: plugin)
        walked[root.path] = found

        let newest = found.values.sorted(by: Self.newerFirst)
        return Array(newest.prefix(limit)) + newest.dropFirst(limit).filter { keeping.contains($0.url.deletingPathExtension().lastPathComponent) }
    }

    /// Two files written in the same instant are ordered by path, so a walk and a
    /// check of the changed files agree on which are the newest.
    private static func newerFirst(_ a: Candidate, _ b: Candidate) -> Bool {
        a.modified == b.modified ? a.url.path < b.url.path : a.modified > b.modified
    }

    /// The root as the file system names it, which is how the watcher reports a path
    /// and how a walk names what it finds. `resolved` is not that: Foundation drops
    /// the `/private` from `/private/var` and `/private/tmp`, and a change under
    /// such a root would be taken for one somewhere else.
    private static func realPath(_ url: URL) -> String {
        guard let real = realpath(url.path, nil) else { return url.path }
        defer { free(real) }

        return String(cString: real)
    }

    private func walk(_ root: URL, plugin: any ProviderPlugin) -> [String: Candidate] {
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: Array(Self.candidateKeys), options: [.skipsHiddenFiles]) else { return [:] }
        var found: [String: Candidate] = [:]
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: Self.candidateKeys)
            // Providers can skip whole directories (Claude's `subagents`), which saves
            // a stat per file for hundreds of files the walk would only discard.
            if values?.isDirectory == true, plugin.skipsDirectory(named: url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard url.pathExtension == "jsonl", values?.isRegularFile == true else { continue }
            found[url.path] = Candidate(url: url, modified: values?.contentModificationDate ?? .distantPast, size: UInt64(values?.fileSize ?? 0))
        }
        return found
    }

    /// The last walk's transcripts with the changed paths checked again, or nil when
    /// a change cannot be placed and only a walk will do. A changed transcript is
    /// read again, a new one is added, and one that is gone is dropped. A folder that
    /// appeared or changed, or one that vanished with transcripts inside it, is not
    /// followed here: what is under it now is exactly what a walk finds out. The same
    /// goes for the root itself or a folder above it, which is what the watcher
    /// reports when it lost track of the changes beneath.
    private func refreshed(_ known: [String: Candidate], changed: Set<String>, root: URL, plugin: any ProviderPlugin) -> [String: Candidate]? {
        let rootPath = Self.realPath(root)
        let below = rootPath + "/"
        var found = known

        for reported in changed {
            let path = reported.count > 1 && reported.hasSuffix("/") ? String(reported.dropLast()) : reported
            if path == rootPath || below.hasPrefix(path + "/") { return nil }
            guard path.hasPrefix(below) else { continue }

            // What the walk never reaches is no news: hidden entries, and whatever
            // sits in a directory the provider skips.
            let components = path.dropFirst(below.count).split(separator: "/")
            let unreached = components.contains { $0.hasPrefix(".") || plugin.skipsDirectory(named: String($0)) }
            if unreached { continue }

            let url = URL(fileURLWithPath: path, isDirectory: false)
            let values = try? url.resourceValues(forKeys: Self.candidateKeys)
            if values?.isDirectory == true { return nil }

            let heldTranscripts = values == nil && known.keys.contains { $0.hasPrefix(path + "/") }
            if heldTranscripts { return nil }

            let isTranscript = url.pathExtension == "jsonl" && values?.isRegularFile == true
            found[path] = isTranscript
                ? Candidate(url: url, modified: values?.contentModificationDate ?? .distantPast, size: UInt64(values?.fileSize ?? 0))
                : nil
        }

        return found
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
        // The same date and size is only the same transcript while it is the same
        // file: one put in its place keeps neither its inode nor, often, its content.
        if let cached = cache[key], cached.modificationDate == entry.modified, cached.size == entry.size,
           cached.fileNumber == Self.fileNumber(atPath: entry.url.path) {
            return refreshedState(settled(cached.session, transcript: entry.url, plugin: plugin, context: context), now: now, thresholds: context.thresholds)
        }
        let id = entry.url.deletingPathExtension().lastPathComponent
        var folder: any TranscriptFolder
        let read: TranscriptRead
        // `consumedThrough` never passes the size the last read was bounded to, but a
        // file rewritten shorter and grown again can be measured below it. The
        // subtraction is unsigned, so the order of these checks is what keeps it safe.
        if let cached = cache[key],
           entry.size > cached.size,
           entry.size > cached.consumedThrough,
           entry.size - cached.consumedThrough <= UInt64(Self.headBytes + Self.tailBytes),
           let grown = Self.readGrown(entry.url, from: cached.consumedThrough, boundary: cached.boundary, fileNumber: cached.fileNumber, size: entry.size) {
            // The file only grew, and by less than a full window: fold in the new
            // bytes alone. An active transcript gains a few KB per write; re-reading
            // and re-parsing an 832 KB window for each one was the scanner's
            // dominant steady-state cost. A file that is the same size, shorter, or
            // a different file is read again from the start.
            folder = cached.folder
            read = grown
        } else {
            folder = plugin.makeFolder(context: context)
            read = Self.window(entry.url, size: entry.size)
        }
        for (index, line) in read.lines.enumerated() {
            if index == read.skippedAt { folder.skipped() }
            folder.ingest(line: line)
        }
        let session = folder.finalize(sessionID: id, now: now)
        // A read that claims more than the file was measured at is not one a later
        // read may resume from; the next scan folds the file again from the start.
        if read.consumedThrough <= entry.size {
            cache[key] = CachedSession(modificationDate: entry.modified, size: entry.size, session: session, folder: folder,
                                       consumedThrough: read.consumedThrough, boundary: read.boundary, fileNumber: read.fileNumber)
        } else {
            cache[key] = nil
        }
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
    /// `skippedAt` is the index of the first tail line when bytes between the two
    /// were never read.
    public static func readWindow(_ url: URL, size: UInt64) -> (lines: [String], consumedThrough: UInt64, skippedAt: Int?) {
        let read = window(url, size: size)
        return (read.lines, read.consumedThrough, read.skippedAt)
    }

    public static func window(_ url: URL, size: UInt64) -> TranscriptRead {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return TranscriptRead(lines: [], consumedThrough: 0) }
        defer { try? handle.close() }
        let fileNumber = fileNumber(of: handle)
        guard size > UInt64(headBytes + tailBytes) else {
            // Small enough to read whole, so it is read as one piece: cutting it at
            // 64 KiB with no gap lost the record, and any character, that crossed
            // the cut. Only up to the size measured: bytes written since belong to
            // the next scan, which resumes from what this one consumed.
            let data = (try? handle.read(upToCount: Int(size))) ?? Data()
            let consumed = lineTerminatedLength(of: data)
            return TranscriptRead(lines: nonEmptyLines(String(decoding: data, as: UTF8.self)), consumedThrough: UInt64(consumed),
                                  boundary: boundary(of: data, through: consumed), fileNumber: fileNumber)
        }
        let head = (try? handle.read(upToCount: headBytes)) ?? Data()
        let start = size - UInt64(tailBytes)
        try? handle.seek(toOffset: start)
        let tail = (try? handle.read(upToCount: tailBytes)) ?? Data()
        // Decode slices independently and lossily: an arbitrary byte boundary can bisect UTF-8.
        // Incomplete boundary JSON records are rejected by the parser, while valid nearby records survive.
        var lines = nonEmptyLines(String(decoding: head, as: UTF8.self))
        let skippedAt = lines.count
        lines.append(contentsOf: nonEmptyLines(String(decoding: tail, as: UTF8.self)))
        let consumedInTail = lineTerminatedLength(of: tail)
        return TranscriptRead(lines: lines, consumedThrough: start + UInt64(consumedInTail), skippedAt: skippedAt,
                              boundary: boundary(of: tail, through: consumedInTail), fileNumber: fileNumber)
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

    /// The bytes a file gained since `offset`, or nil when it is not the file that
    /// was read before: another inode, or different bytes just before `offset`. A
    /// file replaced by a longer one, or rewritten and then grown, has the size of a
    /// grown file, and folding only its new end onto the old one mixed two files.
    /// Read only up to `size` when given, the size the scan measured.
    public static func readGrown(_ url: URL, from offset: UInt64, boundary expected: Data, fileNumber expectedNumber: UInt64?, size: UInt64? = nil) -> TranscriptRead? {
        guard offset >= UInt64(expected.count), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard fileNumber(of: handle) == expectedNumber else { return nil }
        let start = offset - UInt64(expected.count)
        if let size, size <= start { return nil }
        let wanted = size.map { Int(clamping: $0 - start) } ?? Int.max
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.read(upToCount: wanted),
              data.count > expected.count, data.prefix(expected.count) == expected else { return nil }
        let fresh = data.dropFirst(expected.count)
        let consumedInFresh = lineTerminatedLength(of: fresh)
        let consumedInData = expected.count + consumedInFresh
        return TranscriptRead(lines: nonEmptyLines(String(decoding: fresh, as: UTF8.self)), consumedThrough: offset + UInt64(consumedInFresh),
                              boundary: boundary(of: data, through: consumedInData), fileNumber: expectedNumber)
    }

    private static func boundary(of data: Data, through length: Int) -> Data {
        Data(data.prefix(length).suffix(boundaryBytes))
    }

    private static func fileNumber(of handle: FileHandle) -> UInt64? {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    private static func fileNumber(atPath path: String) -> UInt64? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return UInt64(info.st_ino)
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
