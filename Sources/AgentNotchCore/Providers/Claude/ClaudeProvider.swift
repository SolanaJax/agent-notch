import CryptoKit
import Foundation

/// Anthropic's Claude Code: the CLI and the editor extensions. One account per
/// config home (`~/.claude`, `~/.claude-<name>`, or any `CLAUDE_CONFIG_DIR`),
/// transcripts under `projects/`, the OAuth token in the keychain, quota from the
/// OAuth usage endpoint.
public struct ClaudeProvider: ProviderPlugin {
    public let id = "claude"
    public let displayName = "Claude"
    public let glyphPathData = ClaudeGlyph.pathData
    public let accent = RGBA(0.851, 0.467, 0.341)
    public let processNames: Set<String> = ["claude"]
    public let nodeScriptMarkers = ["@anthropic-ai/claude-code", "claude-code/cli.js"]
    public let accountEnvironmentVariable: String? = "CLAUDE_CONFIG_DIR"

    public func defaultAccountHome(home: URL) -> URL? { home.appending(path: ".claude", directoryHint: .isDirectory) }
    public let quotaUnavailableText = "No usage data available yet."

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// Local caches refresh whenever the user works, so they run hours old rather
    /// than minutes. Accept a wide window and let the UI show the age.
    public static let cacheMaximumAge: TimeInterval = 12 * 3600

    public init() {}

    // MARK: Accounts

    /// Every directory named `~/.claude` or `~/.claude-<name>` plus the extra homes
    /// from settings, when it holds a readable `.claude.json`.
    public func accounts(context: ProviderContext) -> [ProviderAccount] {
        Self.candidateHomes(home: context.home, extra: context.settings.extraHomes)
            .filter { !context.settings.hiddenAccounts.contains($0.path) }
            .compactMap { account(at: $0, context: context) }
    }

    public static func candidateHomes(home: URL, extra: [String] = []) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        var homes = contents
            .filter { $0 == ".claude" || $0.hasPrefix(".claude-") }
            .sorted()
            .map { home.appending(path: $0, directoryHint: .isDirectory) }
        homes.append(contentsOf: extra.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) })
        var seen = Set<String>()
        return homes
            .map { $0.standardizedFileURL }
            .filter { seen.insert($0.path).inserted }
            .filter { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            }
    }

    /// The config file of a home. Claude Code writes the default home's file to
    /// `~/.claude.json`, beside `~/.claude`, not inside it; a `CLAUDE_CONFIG_DIR` home
    /// gets `<dir>/.claude.json`. A stub can exist at `~/.claude/.claude.json` from a
    /// run that pointed the variable at the default home, so the real file is
    /// preferred and the stub is the fallback.
    public static func configFile(for home: URL) -> URL {
        let inside = home.appending(path: ".claude.json")
        guard home.lastPathComponent == ".claude" else { return inside }
        let beside = home.deletingLastPathComponent().appending(path: ".claude.json")
        return FileManager.default.fileExists(atPath: beside.path) ? beside : inside
    }

    public func account(at home: URL, context: ProviderContext) -> ProviderAccount? {
        let data = try? Data(contentsOf: Self.configFile(for: home))
        let hasTranscripts = FileManager.default.fileExists(atPath: home.appending(path: "projects").path)
        // A home is a login when it has a config file or transcripts. A directory with
        // neither is a backup or an empty folder.
        guard data != nil || hasTranscripts else { return nil }
        let result = data.map { ClaudeQuotaCache.result(from: $0, now: context.now, maximumAge: Self.cacheMaximumAge) }
        let name = context.settings.accountNames[home.path] ?? Self.displayName(for: home)
        return ProviderAccount(
            providerID: id,
            id: home.path,
            name: name,
            home: home,
            gauges: result?.gauges.map { $0.grouped(as: name) } ?? [],
            fetchedAt: result?.fetchedAt,
            projectPaths: data.map(Self.projectPaths(from:)) ?? []
        )
    }

    /// `~/.claude` is "default"; `~/.claude-work` is "work"; anything else is its
    /// directory name.
    public static func displayName(for home: URL) -> String {
        let component = home.lastPathComponent
        if component == ".claude" { return "default" }
        if component.hasPrefix(".claude-") { return String(component.dropFirst(".claude-".count)) }
        return component
    }

    private static func projectPaths(from data: Data) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = root["projects"] as? [String: Any] else { return [] }
        return Set(projects.keys.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    }

    // MARK: Transcripts

    public func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] {
        [account.home.appending(path: "projects", directoryHint: .isDirectory)]
    }

    /// The harness's temporary root: a background command's exit line lands there,
    /// and watching it turns that into a rescan within a second instead of on the
    /// fallback timer. The controller ignores everything under it but `tasks/`.
    public func watchedDirectories(context: ProviderContext) -> [URL] {
        [ClaudeWorkProbe.temporaryRoot]
    }

    /// Agents write their transcripts under `subagents`, and the probe reads those
    /// directly.
    public func skipsDirectory(named name: String) -> Bool { name == "subagents" }

    public func makeFolder(context: ProviderContext) -> any TranscriptFolder {
        ClaudeTranscriptFolder(providerID: id, thresholds: context.thresholds, contextWindows: context.contextWindows)
    }

    public func settle(_ session: AgentSession, transcript: URL, context: ProviderContext) -> AgentSession {
        ClaudeWorkProbe.settle(session, transcript: transcript, thresholds: context.thresholds, now: context.now)
    }

    /// Claude Code writes `<home>/sessions/<pid>.json` for every running session,
    /// naming its session id, working directory, and when it registered. That is an
    /// exact link from a transcript to its process, where the working directory alone
    /// cannot separate two sessions in one folder. Files of exited processes linger;
    /// the caller checks the pid against the process table and its start time against
    /// the record, so neither a stale file nor a recycled pid claims a session. The
    /// file carries no state: it says which process, never what it is doing.
    public func sessionProcesses(for account: ProviderAccount) -> [String: SessionProcess] {
        let directory = account.home.appending(path: "sessions", directoryHint: .isDirectory)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [:] }
        var mapping: [String: SessionProcess] = [:]
        for entry in entries where entry.pathExtension == "json" {
            guard let data = try? Data(contentsOf: entry), let link = Self.sessionProcess(from: data) else { continue }
            mapping[link.sessionID] = link.process
        }
        return mapping
    }

    /// One registry record. `startedAt` is epoch milliseconds; `procStart`, a ctime
    /// string in UTC, is the same fact and is not read, because a timezone slip there
    /// is a whole day of error.
    public static func sessionProcess(from data: Data) -> (sessionID: String, process: SessionProcess)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = JSON.string(root["sessionId"]),
              let pid = JSON.number(root["pid"]).flatMap({ Int32(exactly: $0) }) else { return nil }
        return (sessionID, SessionProcess(pid: pid, startedAt: Date.parseAgentTimestamp(root["startedAt"])))
    }

    // MARK: Credentials

    /// The keychain service holding a login's OAuth token.
    ///
    /// Every `CLAUDE_CONFIG_DIR` gets its own item, named for the first eight hex
    /// digits of the SHA-256 of the directory's absolute path; the default `~/.claude`
    /// home uses the bare name.
    public static func keychainService(for configHome: URL) -> String {
        let path = configHome.standardizedFileURL.path
        guard path.hasSuffix("/.claude") == false else { return "Claude Code-credentials" }
        return "Claude Code-credentials-\(shortHash(path))"
    }

    /// Where this app keeps its own copy of a login's token. An app reads an item it
    /// created itself without any prompt, so the token is copied here once and read
    /// from here afterwards; that is what makes a keychain prompt a one-time event.
    public static func cacheKeychainService(for configHome: URL) -> String {
        "AgentNotch-credentials-\(shortHash(configHome.standardizedFileURL.path))"
    }

    private static func shortHash(_ path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(8))
    }

    /// Token for one login, from the cheapest source that has a live one: a
    /// `.credentials.json` file, this app's own keychain copy, Claude Code's item read
    /// silently, the `security` tool, and only then Claude Code's item with a dialog.
    ///
    /// macOS gates each item twice: an access list naming this app by its signing
    /// identity, and a partition list naming it by the hash of the exact binary when
    /// the certificate carries no Team ID. A rebuilt app is a stranger to every item
    /// until allowed once more, and Claude Code itself sometimes resets the whole
    /// list when it refreshes a token. The `security` tool is the one reader those
    /// resets always readmit, because the item is written through it.
    public func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        Self.credential(configHome: account.home)
    }

    public static func credential(configHome: URL) -> Result<CredentialToken, CredentialFailure> {
        // A credentials file is used when it holds a live token; an expired or
        // unreadable one does not stop the keychain from being asked.
        if let raw = try? Data(contentsOf: configHome.appending(path: ".credentials.json")),
           let token = parseCredentials(raw), !token.isExpired {
            return .success(token)
        }
        let cacheService = cacheKeychainService(for: configHome)
        let claudeService = keychainService(for: configHome)
        // Claude Code's item is asked when it last changed, which needs no access to
        // its data and raises no dialog. The copy this app keeps records the stamp it
        // was taken at, so the two together say whether a re-read could return
        // anything new. An unchanged item cannot, and re-reading one can only cost a
        // dialog; an expired token stays unchanged until the CLI rotates it, which
        // can be hours.
        let sourceStamp = Keychain.modificationDate(service: claudeService).map(stamp)
        let own = Keychain.readOwnItem(service: cacheService)
        let cached = own.flatMap { parseCredentials($0.data) }
        switch reuse(cached: cached, storedStamp: own?.comment, sourceStamp: sourceStamp) {
        case .serveCached:
            if let cached { return .success(cached) }
        case .expiredUnchanged:
            return .failure(.expired)
        case .readSource:
            break
        }
        let silent = Keychain.value(service: claudeService, interactive: false)
        let outcome: Result<Data, CredentialFailure>
        if case .failure(.denied) = silent {
            if let raw = Keychain.securityToolRead(service: claudeService) {
                outcome = .success(raw)
            } else if let cached, !cached.isExpired {
                // The item moved but will not be read silently. A live copy in hand
                // beats a dialog; the copy is re-checked against the item next time.
                return .success(cached)
            } else {
                outcome = Keychain.value(service: claudeService, interactive: true)
            }
        } else {
            outcome = silent
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let raw):
            guard let token = parseCredentials(raw) else { return .failure(.notSignedIn) }
            // The copy is kept whether the token is live or expired, with the stamp of
            // the item it came from. An expired copy is what lets the next call answer
            // "still expired" from the stamp alone instead of reading the item again.
            Keychain.replaceOwnItem(service: cacheService, label: "Agent Notch usage token cache", data: raw, comment: sourceStamp)
            return token.isExpired ? .failure(.expired) : .success(token)
        }
    }

    /// What a credential read should do, given the copy in hand and whether the
    /// source item has changed since the copy was taken.
    public enum CredentialReuse: Sendable, Equatable {
        /// The copy is live and the source has not moved, or cannot be asked.
        case serveCached
        /// The copy is expired and the source has not moved, so reading it would
        /// return the same expired token.
        case expiredUnchanged
        /// No copy, or the source has changed since it was taken.
        case readSource
    }

    public static func reuse(cached: CredentialToken?, storedStamp: String?, sourceStamp: String?) -> CredentialReuse {
        guard let cached else { return .readSource }
        let comparable = storedStamp != nil && sourceStamp != nil
        let unchanged = comparable && storedStamp == sourceStamp
        if !cached.isExpired { return !comparable || unchanged ? .serveCached : .readSource }
        return unchanged ? .expiredUnchanged : .readSource
    }

    /// The stamp stored beside the copy: the source item's modification time, to
    /// the millisecond, as text the keychain will hold in a comment attribute.
    static func stamp(_ date: Date) -> String {
        String(format: "%.3f", date.timeIntervalSince1970)
    }

    public func discardCachedCredential(for account: ProviderAccount) {
        Keychain.deleteOwnItem(service: Self.cacheKeychainService(for: account.home))
    }

    /// Shape written by Claude Code: `{ "claudeAiOauth": { accessToken, expiresAt } }`,
    /// where `expiresAt` is epoch milliseconds.
    public static func parseCredentials(_ data: Data) -> CredentialToken? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let expiry = JSON.number(oauth["expiresAt"]).map {
            Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1_000 : $0)
        }
        return CredentialToken(value: access.trimmingCharacters(in: .whitespacesAndNewlines), accountID: nil, expiresAt: expiry)
    }

    // MARK: Usage

    public func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        var request = URLRequest(url: Self.usageURL)
        request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("unexpected response") }
            switch http.statusCode {
            case 200:
                guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return .failed("unreadable response")
                }
                return UsageOutcome(gauges: ClaudeQuotaCache.gauges(fromUtilization: body))
            case 401, 403:
                return .failed("sign in again", unauthorized: true)
            case 429:
                return .failed("rate limited", rateLimited: true, retryAfter: RetryAfter.seconds(from: http))
            default:
                return .failed("HTTP \(http.statusCode)")
            }
        } catch {
            return .failed("unreachable")
        }
    }
}

public extension ClaudeProvider {
    /// `~/.claude-<name>`, which discovery picks up without any settings entry.
    func newAccountHome(named name: String, home: URL) -> URL? {
        let slug = name.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !slug.isEmpty else { return nil }
        return home.appending(path: ".claude-\(slug)", directoryHint: .isDirectory)
    }

    func newAccountGuide(name: String, accountHome: URL) -> AccountGuide? {
        let path = accountHome.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "$HOME")
        let editorSnippet = """
        "claudeCode.environmentVariables": [
          { "name": "CLAUDE_CONFIG_DIR", "value": "\(accountHome.path)" }
        ]
        """
        return AccountGuide(
            summary: "Claude Code keeps one login per config directory. Pointing CLAUDE_CONFIG_DIR at a directory gives that login its own account, quota, and settings. Agent Notch shows each one separately.",
            steps: [
                .init(title: "Sign in from a terminal", text: "Run these two lines. The browser opens for the login, and Claude Code writes its files into the new directory.", snippet: "export CLAUDE_CONFIG_DIR=\"\(path)\"\nclaude /login"),
                .init(title: "Use it in the terminal", text: "Export the same variable in any shell where this login should be used, or add the export to a shell profile for a dedicated terminal."),
                .init(title: "Use it in an editor", text: "In the Claude Code extension settings, add the variable. A VS Code profile per login keeps the two apart.", snippet: editorSnippet),
                .init(title: "Done", text: "The login appears here as soon as the directory holds a .claude.json.")
            ],
            completionMarker: ".claude.json"
        )
    }
}
