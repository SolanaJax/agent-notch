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
                return .failed("rate limited")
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
            let seconds = JSON.number(window["limit_window_seconds"]) ?? 0
            let isWeekly = seconds > 86_400
            let base = isWeekly ? "Weekly" : "Current session"
            let label = namePrefix.map { "\($0) \(base.lowercased())" } ?? base
            let id = namePrefix == nil ? (isWeekly ? "quota-weekly" : "quota") : "quota-\(label)"
            guard seen.insert(id).inserted else { return }
            let reset = JSON.number(window["reset_at"]).map { Date(timeIntervalSince1970: $0) }
                ?? JSON.number(window["reset_after_seconds"]).map { Date(timeIntervalSinceNow: $0) }
            gauges.append(UsageGauge(
                id: id,
                label: label,
                percentage: percent,
                detail: reset.map { "resets \($0.relativeAgentFutureDescription)" } ?? "live",
                resetsAt: reset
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
}

/// Fold state for a Codex rollout.
public struct CodexTranscriptFolder: TranscriptFolder {
    let providerID: String
    let thresholds: StateThresholds
    var cwd: String?
    var model: String?
    var lastActive: Date?
    var lastEvent = ""
    var currentContextTokens: Double?
    var contextWindow: Double?
    var quota: Double?
    var quotaMinutes: Int?
    var quotaReset: Date?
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
                quota = JSON.number(primary["used_percent"]) ?? quota
                quotaMinutes = JSON.number(primary["window_minutes"]).flatMap { Int(exactly: $0.rounded()) } ?? quotaMinutes
                quotaReset = Date.parseAgentTimestamp(primary["resets_at"]) ?? quotaReset
            }
            if ["task_started", "task_complete", "turn_aborted"].contains(eventType ?? "") {
                lastEvent = eventType ?? lastEvent
                contextWindow = JSON.number(payload["model_context_window"]) ?? contextWindow
            }
        case "turn_context":
            model = JSON.string(payload["model"]) ?? model
            contextWindow = JSON.number(payload["model_context_window"]) ?? contextWindow
        case "task_started", "task_complete", "turn_aborted":
            // Older logs put these event types at the root.
            lastEvent = type ?? lastEvent
            contextWindow = JSON.number(payload["model_context_window"]) ?? contextWindow
        default: break
        }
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
            gauges.append(UsageGauge(id: "quota", label: "Quota", percentage: quota, detail: window + reset))
        }
        let state: SessionState = lastEvent == "task_started" && now.timeIntervalSince(lastActive) < thresholds.quietTurn ? .working : .idle
        return AgentSession(id: "\(providerID):\(sessionID)", providerID: providerID, cwd: cwd, lastActive: lastActive, state: state, model: model, branch: branch, gauges: gauges, completionSignal: lastEvent == "task_complete", source: source)
    }

    private static func nestedTokenTotal(_ value: Any?) -> Double? {
        guard let dictionary = JSON.dictionary(value) else { return nil }
        return ["total", "input_tokens", "total_tokens"].compactMap { JSON.number(dictionary[$0]) }.first
    }
}
