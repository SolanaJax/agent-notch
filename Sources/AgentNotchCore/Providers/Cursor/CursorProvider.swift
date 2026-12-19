import Foundation

/// Grok Build desktop uses Cursor's provider ID, executable and data directory. Cursor writes no transcript
/// this app could fold; what it keeps is a row per composer in the SQLite store it
/// inherits from VS Code, with a flag while a run is in flight and another while it
/// is blocked on the person, both live through the store's write-ahead log. Usage
/// comes from the endpoint Cursor's own dashboard reads, sent the session the editor
/// holds, so the account read is always the one signed in there and never a second
/// one created by signing in somewhere else.
public struct CursorProvider: ProviderPlugin {
    public let id = "cursor"
    public let displayName = "Grok Build"
    public let glyphPathData = CursorGlyph.pathData
    public let accent = RGBA(0.780, 0.804, 0.902)
    /// The editor's main process. It runs from `/`, so the process table can say
    /// whether Cursor is open at all, and nothing about which workspace a composer
    /// serves; the store says that.
    public let processNames: Set<String> = ["Cursor"]
    /// The process is the editor itself: what runs in its terminal, a person started.
    public let runsCommands = false
    public let quotaUnavailableText = "Grok Build has reported no usage yet."

    private static let usageURL = URL(string: "https://cursor.com/api/usage-summary")!
    /// Composers read per scan. The store keeps every chat ever opened; only the
    /// recent few can be open.
    static let composerLimit = 40

    public init() {}

    // MARK: Homes

    /// Cursor's `User` directory. Global storage and the per-workspace folders sit
    /// side by side under it, and a second one is a second profile or install.
    public static func defaultHome(home: URL) -> URL {
        home.appending(path: "Library/Application Support/Cursor/User", directoryHint: .isDirectory)
    }

    public static func store(in userDirectory: URL) -> URL {
        userDirectory.appending(path: "globalStorage", directoryHint: .isDirectory).appending(path: "state.vscdb")
    }

    public static func workspaceStorage(in userDirectory: URL) -> URL {
        userDirectory.appending(path: "workspaceStorage", directoryHint: .isDirectory)
    }

    /// Grok Build is installed, or its store has been written this week. The store
    /// outlives an uninstall, and an editor nobody has opened in a week is not worth
    /// a ring on every notch by default; Settings can still turn it on.
    public func isAvailable(home: URL) -> Bool {
        let folders = [URL(fileURLWithPath: "/Applications"), home.appending(path: "Applications")]
        for folder in folders {
            for name in ["Grok Build.app", "Cursor.app"] {
                if FileManager.default.fileExists(atPath: folder.appending(path: name).path) { return true }
            }
        }
        guard let modified = try? Self.store(in: Self.defaultHome(home: home)).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return Date.now.timeIntervalSince(modified) < 7 * 86_400
    }

    public func accounts(context: ProviderContext) -> [ProviderAccount] {
        let standard = Self.defaultHome(home: context.home).standardizedFileURL
        var homes = [standard]
        homes.append(contentsOf: context.settings.extraHomes.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL })
        var seen = Set<String>()
        return homes
            .filter { seen.insert($0.path).inserted }
            .filter { FileManager.default.fileExists(atPath: Self.store(in: $0).path) }
            .filter { !context.settings.hiddenAccounts.contains($0.path) }
            .map { home in
                let fallback = home.path == standard.path ? "default" : home.lastPathComponent
                return ProviderAccount(providerID: id, id: home.path, name: context.settings.accountNames[home.path] ?? fallback, home: home)
            }
    }

    // MARK: Sessions

    public func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] { [] }

    /// The store's directory. Every composer change lands in the write-ahead log
    /// beside the database, and the watcher turns that into a scan.
    public func watchedDirectories(context: ProviderContext) -> [URL] {
        accounts(context: context).map { $0.home.appending(path: "globalStorage", directoryHint: .isDirectory) }
    }

    public func makeFolder(context: ProviderContext) -> any TranscriptFolder { EmptyTranscriptFolder() }

    public func sessions(for account: ProviderAccount, context: ProviderContext) -> [AgentSession] {
        guard let rows = SQLiteReader.rows(in: Self.store(in: account.home), sql: Self.composerQuery) else { return [] }
        let storage = Self.workspaceStorage(in: account.home)
        return rows.compactMap { row in
            guard let composerID = row["composerId"], let value = row["value"], let header = JSON.object(value) else { return nil }
            return Self.session(
                composerID: composerID,
                header: header,
                workspaceID: row["workspaceId"],
                createdAt: row["createdAt"].flatMap(Double.init).flatMap { Date.parseAgentTimestamp($0) },
                lastUpdatedAt: row["lastUpdatedAt"].flatMap(Double.init).flatMap { Date.parseAgentTimestamp($0) },
                workspaceFolder: { Self.workspaceFolder(id: $0, storage: storage) },
                thresholds: context.thresholds,
                now: context.now
            )
        }
    }

    /// Archived chats and the subcomposers a best-of-n run spawns are not sessions.
    static let composerQuery = "select composerId, workspaceId, createdAt, lastUpdatedAt, value from composerHeaders where isArchived = 0 and isSubagent = 0 order by recency desc limit \(composerLimit)"

    /// One composer as a session. Nil for a draft nobody has sent, a row that is not
    /// a conversation of its own, or a chat with no workspace: one in an empty window
    /// has no folder to name it by and no window to focus.
    ///
    /// `unfinishedRunAt` is set while a run is in flight and cleared when it ends;
    /// `hasBlockingPendingActions` and `hasPendingPlan` are set while it wants the
    /// person. Those are the editor's own words, so a run is trusted past the quiet
    /// turn limit; the silence limit still caps a flag a crash left behind.
    public static func session(
        composerID: String,
        header: [String: Any],
        workspaceID: String?,
        createdAt: Date?,
        lastUpdatedAt: Date?,
        workspaceFolder: (String) -> String?,
        thresholds: StateThresholds,
        now: Date
    ) -> AgentSession? {
        guard !JSON.bool(header["isDraft"]), !JSON.bool(header["isBestOfNSubcomposer"]), !JSON.bool(header["isArchived"]) else { return nil }
        if let type = JSON.string(header["type"]), type != "head" { return nil }
        guard let cwd = workspacePath(header: header, workspaceID: workspaceID, workspaceFolder: workspaceFolder) else { return nil }
        let running = Date.parseAgentTimestamp(header["unfinishedRunAt"])
        let blocked = JSON.bool(header["hasBlockingPendingActions"]) || JSON.bool(header["hasPendingPlan"])
        let lastActive = running ?? Date.parseAgentTimestamp(header["lastUpdatedAt"]) ?? lastUpdatedAt ?? createdAt ?? now
        let state: SessionState = blocked ? .waiting : (running != nil ? .working : .idle)
        var session = AgentSession(
            id: "cursor:\(composerID)",
            providerID: "cursor",
            cwd: cwd,
            lastActive: lastActive,
            state: state,
            model: nil,
            branch: nil,
            gauges: [],
            completionSignal: state == .idle,
            source: .editor
        )
        if let running { session.staleAfter = running.addingTimeInterval(thresholds.agentSilence) }
        return session
    }

    /// The folder a composer belongs to: the path its workspace identifier carries
    /// when Cursor recorded one, else the workspace's own folder file. `empty-window`
    /// and a bare timestamp name windows that have no folder.
    static func workspacePath(header: [String: Any], workspaceID: String?, workspaceFolder: (String) -> String?) -> String? {
        let identifier = JSON.dictionary(header["workspaceIdentifier"])
        if let uri = JSON.dictionary(identifier?["uri"]) {
            if let path = JSON.string(uri["fsPath"]), !path.isEmpty { return path }
            if let external = JSON.string(uri["external"]), let url = URL(string: external), url.isFileURL { return url.path }
        }
        return (workspaceID ?? JSON.string(identifier?["id"])).flatMap(workspaceFolder)
    }

    /// `workspaceStorage/<id>/workspace.json` names the folder a workspace opened.
    public static func workspaceFolder(id: String, storage: URL) -> String? {
        let file = storage.appending(path: id, directoryHint: .isDirectory).appending(path: "workspace.json")
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let folder = JSON.string(root["folder"]), let url = URL(string: folder), url.isFileURL else { return nil }
        return url.path
    }

    // MARK: Credentials

    /// The session the editor keeps for itself, in the same store. Read only: the
    /// editor mints and rotates it. The usage endpoint wants it as one cookie,
    /// account id and token together, and the id is the token's own subject when
    /// the store does not record it separately.
    public func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        let store = Self.store(in: account.home)
        guard let token = Self.item("cursorAuth/accessToken", in: store), !token.isEmpty else { return .failure(.notSignedIn) }
        guard let accountID = Self.item("cursorAuth/stripeMembershipAuthId", in: store) ?? Keychain.jwtSubject(token) else { return .failure(.notSignedIn) }
        let credential = CredentialToken(value: token, accountID: accountID, expiresAt: Keychain.jwtExpiry(token))
        return credential.isExpired ? .failure(.expired) : .success(credential)
    }

    /// A value from VS Code's key-value table. Newer rows hold JSON, so a string
    /// arrives quoted; older rows are bare.
    static func item(_ key: String, in store: URL) -> String? {
        guard let raw = SQLiteReader.value(in: store, sql: "select value from ItemTable where key = ?", parameters: [key]) else { return nil }
        if let data = raw.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String {
            return decoded
        }
        return raw
    }

    // MARK: Usage

    public func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        var request = URLRequest(url: Self.usageURL)
        request.setValue("WorkosCursorSessionToken=\(token.accountID ?? "")::\(token.value)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("unexpected response") }
            switch http.statusCode {
            case 200:
                let gauges = Self.gauges(from: data)
                return gauges.isEmpty ? .failed("nothing is metered on this plan") : UsageOutcome(gauges: gauges)
            case 401, 403:
                return .failed("rejected the editor's session; sign in to Grok Build again", unauthorized: true)
            case 429:
                return .failed("rate limited", rateLimited: true, retryAfter: RetryAfter.seconds(from: http))
            default:
                return .failed("HTTP \(http.statusCode)")
            }
        } catch {
            return .failed("unreachable")
        }
    }

    /// Cursor meters an allowance, not requests. The dashboard's "included usage,
    /// N% used" is `totalPercentUsed`; `used` and `limit` sit at zero on a free plan
    /// while real usage is happening, because the allowance arrives as a bonus rather
    /// than as a limit, so they are never the reading. The API share and on-demand
    /// spend get rows of their own once they have been touched. The window is the
    /// billing cycle, and it drives the ring because it is the one window Cursor has.
    public static func gauges(from data: Data) -> [UsageGauge] {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let reset = Date.parseAgentTimestamp(body["billingCycleEnd"])
        // The cycle's own length, from its two ends: cycles follow the signup day,
        // so their length varies with the month.
        let length = Date.parseAgentTimestamp(body["billingCycleStart"]).flatMap { start in reset.map { $0.timeIntervalSince(start) } }
        let cycle = reset.map { "billing cycle · resets \($0.relativeAgentFutureDescription)" } ?? "billing cycle"
        let usage = JSON.dictionary(body["individualUsage"]) ?? [:]
        let plan = JSON.dictionary(usage["plan"]) ?? [:]
        var gauges: [UsageGauge] = []
        if let total = JSON.number(plan["totalPercentUsed"]) {
            gauges.append(UsageGauge(id: "quota", label: "Included usage", percentage: total, detail: cycle, resetsAt: reset, windowLength: length))
        }
        if let api = JSON.number(plan["apiPercentUsed"]), api > 0 {
            gauges.append(UsageGauge(id: "quota-api", label: "API usage", percentage: api, detail: cycle, resetsAt: reset, windowLength: length))
        }
        if let onDemand = JSON.dictionary(usage["onDemand"]), JSON.bool(onDemand["enabled"]),
           let limit = JSON.number(onDemand["limit"]), limit > 0, let used = JSON.number(onDemand["used"]) {
            gauges.append(UsageGauge(id: "quota-on-demand", label: "On-demand spend", percentage: used / limit * 100, detail: "\(Self.whole(used)) of \(Self.whole(limit)) · \(cycle)", resetsAt: reset, windowLength: length))
        }
        return gauges
    }

    /// The whole part, as `Int(...)` wrote it, without trapping on a number too big for Int.
    static func whole(_ amount: Double) -> String {
        String(format: "%.0f", amount.rounded(.towardZero))
    }
}
