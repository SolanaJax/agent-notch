import Foundation

/// OpenAI Codex: the CLI and the VS Code extension. One account per home
/// (`CODEX_HOME`, default `~/.codex`), transcripts under `sessions/`, token in
/// `auth.json`, quota from the ChatGPT usage endpoint.
public struct CodexProvider: ProviderPlugin {
    public let id = "codex"
    public let displayName = "Codex"
    public let glyphPathData = CodexGlyph.pathData
    public let accent = RGBA(0.353, 0.855, 0.945)
    public let processNames: Set<String> = ["codex"]
    public let nodeScriptMarkers = ["@openai/codex", "codex/bin/codex.js"]
    public let accountEnvironmentVariable: String? = "CODEX_HOME"

    public func defaultAccountHome(home: URL) -> URL? { home.appending(path: ".codex", directoryHint: .isDirectory) }
    public let quotaUnavailableText = "Codex reports no rate-limit counters yet."

    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private static let keychainService = "Codex Auth"

    public init() {}

    public func accounts(context: ProviderContext) -> [ProviderAccount] {
        var homes: [URL] = []
        if let value = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
            homes.append(URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true))
        }
        homes.append(context.home.appending(path: ".codex", directoryHint: .isDirectory))
        homes.append(contentsOf: context.settings.extraHomes.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) })
        var seen = Set<String>()
        return homes
            .map { $0.standardizedFileURL }
            .filter { seen.insert($0.path).inserted }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .filter { !context.settings.hiddenAccounts.contains($0.path) }
            .map { home in
                let fallback = home.lastPathComponent == ".codex" ? "default" : home.lastPathComponent
                return ProviderAccount(providerID: id, id: home.path, name: context.settings.accountNames[home.path] ?? fallback, home: home)
            }
    }

    public func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] {
        [account.home.appending(path: "sessions", directoryHint: .isDirectory)]
    }

    public func makeFolder(context: ProviderContext) -> any TranscriptFolder {
        CodexTranscriptFolder(providerID: id, thresholds: context.thresholds)
    }

    // MARK: Thread index

    /// Codex's own index of its threads, `state_<n>.sqlite` in the home. The newest
    /// schema version present is used, so a Codex release that bumps the number is
    /// picked up without a change here.
    public static func indexFile(in home: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let indexed = names.compactMap { name -> (version: Int, name: String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst("state_".count).dropLast(".sqlite".count)) else { return nil }
            return (version, name)
        }
        return indexed.max { $0.version < $1.version }.map { home.appending(path: $0.name) }
    }

    /// The rollouts worth reading, named by the index rather than found by walking
    /// the sessions tree: the newest threads a person started, with archived threads
    /// and the subagents a run spawns left out before a byte of them is read. On one
    /// machine the tree held 269 rollouts of which 11 were a person's own; the walk
    /// stat-ed every one on every scan. The index can trail a thread that has only
    /// just started, so the files written today and yesterday are read as well, still
    /// minus the ones the index knows to be archived or a subagent's. Nil when there
    /// is no index or it cannot be opened, and the scanner walks the tree as before.
    public func transcriptCandidates(for account: ProviderAccount, context: ProviderContext) -> [URL]? {
        guard let index = Self.indexFile(in: account.home),
              let rows = SQLiteReader.rows(in: index, sql: Self.threadQuery) else { return nil }
        var listed: [URL] = []
        var excluded = Set<String>()
        for row in rows {
            guard let path = row["rollout_path"] else { continue }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            if row["archived"] == "0", row["thread_source"] == "user" {
                listed.append(url)
            } else {
                excluded.insert(url.path)
            }
        }
        let recent = Self.recentRollouts(under: account.home.appending(path: "sessions", directoryHint: .isDirectory), now: context.now)
        var seen = Set<String>()
        return (Array(listed.prefix(Self.indexedThreadLimit)) + recent)
            .filter { !excluded.contains($0.path) && seen.insert($0.path).inserted }
    }

    /// Newest first, and bounded, so a long history costs the same on every scan.
    static let threadQuery = "select rollout_path, archived, thread_source from threads order by updated_at_ms desc limit 500"
    static let indexedThreadLimit = 80

    /// Rollouts are filed by day, `sessions/YYYY/MM/DD/`, so everything a fresh
    /// thread could have written sits in two folders at most.
    public static func recentRollouts(under root: URL, now: Date, calendar: Calendar = .current) -> [URL] {
        var found: [URL] = []
        for daysAgo in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else { continue }
            let folder = root.appending(path: String(format: "%04d/%02d/%02d", year, month, dayOfMonth), directoryHint: .isDirectory)
            let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            found.append(contentsOf: entries.filter { $0.pathExtension == "jsonl" }.map { $0.standardizedFileURL })
        }
        return found
    }

    // MARK: Credentials

    public func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        let candidates = [account.home.appending(path: "auth.json")]
        if let raw = candidates.lazy.compactMap({ try? Data(contentsOf: $0) }).first {
            guard let token = Self.parseCredentials(raw) else { return .failure(.notSignedIn) }
            return token.isExpired ? .failure(.expired) : .success(token)
        }
        // Untested path: every Codex install seen so far writes auth.json. Read the
        // item silently, then through the security tool; never with a dialog.
        var outcome = Keychain.value(service: Self.keychainService, interactive: false)
        if case .failure(.denied) = outcome, let raw = Keychain.securityToolRead(service: Self.keychainService) {
            outcome = .success(raw)
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let raw):
            guard let token = Self.parseCredentials(raw) else { return .failure(.notSignedIn) }
            return token.isExpired ? .failure(.expired) : .success(token)
        }
    }

    /// When `auth.json` was last written, which the CLI does each time it refreshes
    /// the token. Nil when the token comes from the keychain or the file is missing.
    public func credentialRevision(for account: ProviderAccount) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: account.home.appending(path: "auth.json").path)
        return (attributes?[.modificationDate] as? Date).map { String(format: "%.3f", $0.timeIntervalSince1970) }
    }

    /// Shape written by the Codex CLI: `{ "tokens": { access_token, account_id } }`.
    /// An `OPENAI_API_KEY`-only file cannot serve the usage API, so it is rejected.
    /// Codex stores no explicit expiry beside the token, but its access token is a JWT
    /// whose `exp` claim is readable without verifying the signature.
    public static func parseCredentials(_ data: Data) -> CredentialToken? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let value = access.trimmingCharacters(in: .whitespacesAndNewlines)
        return CredentialToken(value: value, accountID: tokens["account_id"] as? String, expiresAt: Keychain.jwtExpiry(value))
    }

    // MARK: Usage

    public func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountID = token.accountID {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("unexpected response") }
            switch http.statusCode {
            case 200:
                let gauges = Self.gauges(from: data)
                return gauges.isEmpty ? .failed("no quota windows reported") : UsageOutcome(gauges: gauges)
            case 401, 403:
                // No refresh by design: rotating the token here could invalidate the
                // CLI's own copy. Using the CLI refreshes it in place.
                return .failed("rejected the stored token; use the CLI once", unauthorized: true)
            case 429:
                return .failed("rate limited", rateLimited: true, retryAfter: RetryAfter.seconds(from: http))
            default:
                return .failed("HTTP \(http.statusCode)")
            }
        } catch {
            return .failed("unreachable")
        }
    }

    /// Codex windows are classified by their own duration, never by which slot they
    /// arrive in. It moves a sole weekly limit into `primary_window` and leaves
    /// `secondary_window` null, so trusting the slot mislabels a weekly window as a
    /// session one. Verified against a live response: `limit_window_seconds` 18000
    /// (5h) in primary, 604800 (7d) with secondary null.
    public static func gauges(from data: Data) -> [UsageGauge] {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var gauges: [UsageGauge] = []
        var seen = Set<String>()

        func append(_ window: Any?, namePrefix: String?) {
            guard let window = window as? [String: Any],
                  let percent = JSON.number(window["used_percent"]) else { return }
            let seconds = JSON.number(window["limit_window_seconds"])
            let kind = windowKind(seconds: seconds ?? 0)
            let label = namePrefix.map { "\($0) \(kind.label.lowercased())" } ?? kind.label
            let id = namePrefix == nil ? kind.id : "quota-\(label)"
            guard seen.insert(id).inserted else { return }
            let reset = JSON.number(window["reset_at"]).map { Date(timeIntervalSince1970: $0) }
                ?? JSON.number(window["reset_after_seconds"]).map { Date(timeIntervalSinceNow: $0) }
            gauges.append(UsageGauge(
                id: id,
                label: label,
                percentage: percent,
                detail: reset.map { "resets \($0.relativeAgentFutureDescription)" } ?? "live",
                resetsAt: reset,
                windowLength: seconds
            ))
        }

        let rateLimit = body["rate_limit"] as? [String: Any]
        append(rateLimit?["primary_window"], namePrefix: nil)
        append(rateLimit?["secondary_window"], namePrefix: nil)

        for entry in body["additional_rate_limits"] as? [[String: Any]] ?? [] {
            let raw = (entry["limit_name"] ?? entry["metered_feature"]) as? String
            let name = raw.map { $0.replacingOccurrences(of: "_", with: " ") }
            guard let nested = entry["rate_limit"] as? [String: Any] else { continue }
            // An untouched model-scoped limit tells the user nothing; only show it
            // once it has actually been consumed.
            let used = [nested["primary_window"], nested["secondary_window"]].contains {
                ($0 as? [String: Any]).flatMap { JSON.number($0["used_percent"]) }.map { $0 > 0 } ?? false
            }
            guard used else { continue }
            append(nested["primary_window"], namePrefix: name)
            append(nested["secondary_window"], namePrefix: name)
        }
        return gauges
    }

    /// A window by its length: up to a day is the session window, up to eight days
    /// the weekly one, and anything longer is named by its days. Codex also sends
    /// 30-day windows, which "longer than a day" used to call weekly. An unknown
    /// length (0) stays the session window, as before.
    public static func windowKind(seconds: Double) -> (label: String, id: String) {
        guard seconds.isFinite, seconds > 86_400 else { return ("Current session", "quota") }
        guard seconds > 8 * 86_400 else { return ("Weekly", "quota-weekly") }
        let days = Int(min(seconds / 86_400, 10_000).rounded())
        return ("\(days)-day", "quota-\(days)d")
    }
}

/// Fold state for a Codex rollout.
public struct CodexTranscriptFolder: TranscriptFolder {
    let providerID: String
    let thresholds: StateThresholds
    var cwd: String?
    var model: String?
    var lastActive: Date?
    var lastEvent = ""
    var lastRunFailed = false
    var currentContextTokens: Double?
    var contextWindow: Double?
    var quota: Double?
    var quotaMinutes: Int?
    var quotaReset: Date?
    var quotaReadAt: Date?
    var branch: String?
    var isTopLevelUserSession = true
    var source: SessionSource = .unknown

    public init(providerID: String = "codex", thresholds: StateThresholds = StateThresholds()) {
        self.providerID = providerID
        self.thresholds = thresholds
    }

    public mutating func ingest(line: String) {
        guard let root = JSON.object(line) else { return }
        let type = JSON.string(root["type"]) ?? JSON.string(root["event_type"])
        let payload = JSON.dictionary(root["payload"]) ?? root
        let timestamp = Date.parseAgentTimestamp(root["timestamp"] ?? payload["timestamp"])
        if let timestamp, lastActive == nil || timestamp > lastActive! { lastActive = timestamp }

        switch type {
        case "session_meta":
            cwd = JSON.string(payload["cwd"]) ?? cwd
            model = JSON.string(payload["model"]) ?? model
            branch = JSON.string(payload["git"]) ?? JSON.string(JSON.dictionary(payload["git"])?["branch"]) ?? branch
            if let threadSource = JSON.string(payload["thread_source"]), threadSource != "user" {
                isTopLevelUserSession = false
            }
            // Newer rollouts describe a subagent through a `source` object instead.
            if let sourceObject = JSON.dictionary(payload["source"]), sourceObject["subagent"] != nil {
                isTopLevelUserSession = false
            }
            let sourceName = (JSON.string(payload["source"]) ?? "").lowercased()
            let originator = (JSON.string(payload["originator"]) ?? "").lowercased()
            // The extension has used both `vscode` and more descriptive strings across
            // releases; match loosely rather than pinning one build.
            if sourceName.contains("vscode") || sourceName.contains("visual studio code") || originator.contains("vscode") {
                source = .editor
            } else if ["cli", "tui"].contains(sourceName) || originator.contains("codex_cli") || originator.contains("codex_tui") {
                source = .terminal
            } else if !sourceName.isEmpty || !originator.isEmpty {
                // `codex exec` reaches here on purpose: a one-shot headless run, usually
                // started by another agent rather than typed, with no window or tab to
                // focus. It reports `thread_source: user`, so the subagent filter keeps
                // it, and calling it a terminal session put a second row on a workspace
                // where only the extension session was open.
                source = .unknown
            }
        case "event_msg":
            let eventType = JSON.string(payload["type"]) ?? JSON.string(payload["event_type"])
            if eventType == "token_count" {
                let info = JSON.dictionary(payload["info"]) ?? [:]
                let latest = JSON.dictionary(info["last_token_usage"]) ?? [:]
                currentContextTokens = JSON.number(latest["total_tokens"]) ?? Self.nestedTokenTotal(latest) ?? currentContextTokens
                contextWindow = JSON.number(info["model_context_window"]) ?? contextWindow
                let limits = JSON.dictionary(info["rate_limits"]) ?? JSON.dictionary(payload["rate_limits"]) ?? [:]
                let primary = JSON.dictionary(limits["primary"]) ?? [:]
                // One reading is taken whole: keeping each field's last value on its
                // own mixed a later reading's percentage with an earlier one's window.
                if let used = JSON.number(primary["used_percent"]) {
                    quota = used
                    quotaMinutes = JSON.number(primary["window_minutes"]).flatMap { Int(exactly: $0.rounded()) }
                    quotaReset = Date.parseAgentTimestamp(primary["resets_at"])
                    quotaReadAt = timestamp
                }
            }
            if let eventType, let lifecycle = Self.lifecycle[eventType] {
                noteLifecycle(lifecycle, payload: payload)
            }
        case "turn_context":
            model = JSON.string(payload["model"]) ?? model
            contextWindow = JSON.number(payload["model_context_window"]) ?? contextWindow
        case "token_usage_record":
            // Written after every response with the model that answered. A
            // turn_context comes once per turn, so in a long rollout the last one
            // can sit in the middle part that is never read.
            model = JSON.string(payload["model"]) ?? model
        case let type? where Self.lifecycle[type] != nil:
            // Older logs put these event types at the root.
            noteLifecycle(Self.lifecycle[type] ?? type, payload: payload)
        default: break
        }
    }

    /// Run lifecycle events under both names Codex has used, mapped to the older one.
    private static let lifecycle = [
        "task_started": "task_started", "turn_started": "task_started",
        "task_complete": "task_complete", "turn_complete": "task_complete",
        "turn_aborted": "turn_aborted"
    ]

    private mutating func noteLifecycle(_ event: String, payload: [String: Any]) {
        lastEvent = event
        // A completed turn carries an `error` object when it failed. Only whether
        // there is one is kept: its message can quote the prompt or paths.
        let error = payload["error"]
        lastRunFailed = event == "task_complete" && error != nil && !(error is NSNull)
        contextWindow = JSON.number(payload["model_context_window"]) ?? contextWindow
    }

    public func finalize(sessionID: String, now: Date) -> AgentSession? {
        guard isTopLevelUserSession, let cwd, let lastActive else { return nil }
        var gauges: [UsageGauge] = []
        if let currentContextTokens, let contextWindow, contextWindow > 0 {
            gauges.append(UsageGauge(id: "context", label: "Context", percentage: currentContextTokens / contextWindow * 100, detail: "\(JSON.formatTokens(currentContextTokens)) / \(JSON.formatTokens(contextWindow))"))
        }
        if let quota {
            let window = quotaMinutes.map { "\($0)-minute window" } ?? "rate-limit window"
            let reset = quotaReset.map { " · resets \($0.relativeAgentFutureDescription)" } ?? ""
            // A weekly or 30-day primary window is not the session window, so it
            // must not take the session window's id and ring.
            let kind = CodexProvider.windowKind(seconds: Double(quotaMinutes ?? 0) * 60)
            gauges.append(UsageGauge(id: kind.id, label: kind.id == "quota" ? "Quota" : kind.label, percentage: quota, detail: window + reset, resetsAt: quotaReset, windowLength: quotaMinutes.map { Double($0) * 60 }, readAt: quotaReadAt))
        }
        let state: SessionState = lastEvent == "task_started" && now.timeIntervalSince(lastActive) < thresholds.quietTurn ? .working : .idle
        var session = AgentSession(id: "\(providerID):\(sessionID)", providerID: providerID, cwd: cwd, lastActive: lastActive, state: state, model: model, branch: branch, gauges: gauges, completionSignal: lastEvent == "task_complete", source: source)
        session.runFailed = lastRunFailed
        return session
    }

    private static func nestedTokenTotal(_ value: Any?) -> Double? {
        guard let dictionary = JSON.dictionary(value) else { return nil }
        return ["total", "input_tokens", "total_tokens"].compactMap { JSON.number(dictionary[$0]) }.first
    }
}
