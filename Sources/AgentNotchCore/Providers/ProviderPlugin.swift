import Foundation

/// A colour without any UI framework, so the library stays free of AppKit.
public struct RGBA: Sendable, Hashable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// One login of a provider. Claude has one per home directory; Codex has one.
public struct ProviderAccount: Sendable, Hashable, Identifiable {
    public let providerID: String
    /// Stable identity, usually the home directory path.
    public let id: String
    /// Display name, from settings or the provider's own naming.
    public let name: String
    public let home: URL
    /// Meters from the provider's local cache, if it keeps one. Live numbers replace them.
    public let gauges: [UsageGauge]
    public let fetchedAt: Date?
    /// Absolute working directories this account has been used in, from its own
    /// records. Attribution for sessions whose process has already exited.
    public let projectPaths: Set<String>

    public init(providerID: String, id: String, name: String, home: URL, gauges: [UsageGauge] = [], fetchedAt: Date? = nil, projectPaths: Set<String> = []) {
        self.providerID = providerID
        self.id = id
        self.name = name
        self.home = home
        self.gauges = gauges
        self.fetchedAt = fetchedAt
        self.projectPaths = projectPaths
    }
}

/// What a provider needs from the app to do its work. Built once per scan.
public struct ProviderContext: Sendable {
    public let settings: ProviderSettings
    public let thresholds: StateThresholds
    public let contextWindows: [String: Int]
    public let home: URL
    public let now: Date

    public init(settings: ProviderSettings = ProviderSettings(), thresholds: StateThresholds = StateThresholds(), contextWindows: [String: Int] = ModelContextWindows.defaults, home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = .now) {
        self.settings = settings
        self.thresholds = thresholds
        self.contextWindows = contextWindows
        self.home = home
        self.now = now
    }
}

/// Fold state for one transcript. Records fold in one at a time, so the scanner
/// can keep the state and parse only the bytes a file gained since the last scan.
/// Re-folding a record the state has already seen must be harmless.
public protocol TranscriptFolder: Sendable {
    mutating func ingest(line: String)
    func finalize(sessionID: String, now: Date) -> AgentSession?
}

/// The folder of a provider that keeps no transcripts and produces its sessions
/// through `sessions(for:context:)` instead.
public struct EmptyTranscriptFolder: TranscriptFolder {
    public init() {}
    public mutating func ingest(line: String) {}
    public func finalize(sessionID: String, now: Date) -> AgentSession? { nil }
}

public struct CredentialToken: Sendable {
    public let value: String
    /// Extra header some providers require to scope the request to an account.
    public let accountID: String?
    public let expiresAt: Date?

    public init(value: String, accountID: String?, expiresAt: Date?) {
        self.value = value
        self.accountID = accountID
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= .now
    }
}

public enum CredentialFailure: Error, Sendable {
    case notSignedIn
    case expired
    /// The keychain refused the read: the user dismissed or denied the prompt, or
    /// the system would not show one. Asking again straight away only repeats the
    /// same dialog, so callers back off instead of retrying.
    case denied
}

/// One usage request's result.
public struct UsageOutcome: Sendable {
    public let gauges: [UsageGauge]
    /// Why there are no gauges, short, for the card.
    public let note: String?
    /// The endpoint rejected the token, so the cached credential should be dropped.
    public let unauthorized: Bool
    /// The endpoint asked for a pause. The service then backs that account off,
    /// doubling the wait each time it happens in a row, and treats `retryAfter` as
    /// a floor rather than an instruction: a `Retry-After: 0` taken literally would
    /// be no pause at all.
    public let rateLimited: Bool
    public let retryAfter: TimeInterval?

    public init(gauges: [UsageGauge], note: String? = nil, unauthorized: Bool = false, rateLimited: Bool = false, retryAfter: TimeInterval? = nil) {
        self.gauges = gauges
        self.note = note
        self.unauthorized = unauthorized
        self.rateLimited = rateLimited
        self.retryAfter = retryAfter
    }

    public static func failed(_ note: String, unauthorized: Bool = false, rateLimited: Bool = false, retryAfter: TimeInterval? = nil) -> UsageOutcome {
        UsageOutcome(gauges: [], note: note, unauthorized: unauthorized, rateLimited: rateLimited, retryAfter: retryAfter)
    }
}

/// The process behind a session, as the harness itself recorded it.
public struct SessionProcess: Sendable, Hashable {
    public let pid: Int32
    /// When the harness registered the session, moments after its process started.
    /// Compared with the kernel's start time for the pid, so a pid the system has
    /// since handed to an unrelated process is not taken for the session's own.
    public let startedAt: Date?

    public init(pid: Int32, startedAt: Date? = nil) {
        self.pid = pid
        self.startedAt = startedAt
    }
}

/// Everything the app needs to know about one agent product. Adding a provider means
/// one type conforming to this and one line in `ProviderRegistry.builtIn`; the app
/// never names a provider. See docs/providers.md.
public protocol ProviderPlugin: Sendable {
    /// Stable, lowercase, used in settings and cache keys. Never shown.
    var id: String { get }
    var displayName: String { get }
    /// Normalised SVG path data in a 0...1 box: absolute M, L, C and Z only.
    var glyphPathData: String { get }
    var accent: RGBA { get }
    /// Executable names the provider runs under, for the process table. Matched
    /// against the invoked name and the resolved executable's name, so a symlink
    /// named `claude` to a versioned binary still matches.
    var processNames: Set<String> { get }
    /// Substrings of a `node` process's script argument that mean it is this
    /// provider: an npm install runs as `node .../cli.js`. Default none.
    var nodeScriptMarkers: [String] { get }
    /// Environment variable a running process carries that names its account home.
    var accountEnvironmentVariable: String? { get }
    /// The home a process runs under when that variable is unset. Default nil.
    func defaultAccountHome(home: URL) -> URL?
    /// Shown on the card when no quota is available and no better reason is known.
    var quotaUnavailableText: String { get }
    /// Whether the provider's tool is on this Mac. Decides the default for tracking
    /// it, so a provider nobody uses does not put an empty ring on the notch; an
    /// explicit choice in Settings wins either way. Default true.
    func isAvailable(home: URL) -> Bool

    /// Every account on this machine, after settings (extra homes, names, hidden).
    func accounts(context: ProviderContext) -> [ProviderAccount]
    /// Where an account's transcripts live. Resolved and deduplicated by the scanner.
    func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL]
    /// The transcripts worth reading, for a provider that keeps an index of its own
    /// and can name them without a directory walk. Nil, the default, means the
    /// scanner walks the transcript roots. An empty array is a real answer.
    func transcriptCandidates(for account: ProviderAccount, context: ProviderContext) -> [URL]?
    /// Directories whose changes should trigger a scan, beyond the transcript roots.
    func watchedDirectories(context: ProviderContext) -> [URL]
    /// Whether the scanner should skip a directory while enumerating transcripts.
    func skipsDirectory(named name: String) -> Bool

    func makeFolder(context: ProviderContext) -> any TranscriptFolder
    /// Sessions the provider produces from a store that is not a transcript, such
    /// as an editor's own database. They pass through the same attribution, process
    /// table and settings filters as folded sessions. Default none.
    func sessions(for account: ProviderAccount, context: ProviderContext) -> [AgentSession]
    /// Check outstanding work against the files it writes. Default: unchanged.
    func settle(_ session: AgentSession, transcript: URL, context: ProviderContext) -> AgentSession
    /// Which account a finished session belongs to. Default: the account whose
    /// project paths contain the session's working directory.
    func attributeAccount(for session: AgentSession, accounts: [ProviderAccount]) -> ProviderAccount?
    /// The process behind each live session this account knows about, keyed by the
    /// transcript's session id, when the harness records that. Default: none. Lets
    /// two sessions in one folder be told apart.
    func sessionProcesses(for account: ProviderAccount) -> [String: SessionProcess]

    /// Read-only. Never refresh a token: refresh tokens rotate, and refreshing one
    /// without writing it back would sign the user out of their own CLI.
    func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure>
    /// Drop any copy of a credential this provider keeps, after the endpoint rejected it.
    func discardCachedCredential(for account: ProviderAccount)
    func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome

    /// Where a new account named `name` would live, or nil when the provider has one
    /// account per machine. Declared here, not only in the extension, so a call
    /// through `any ProviderPlugin` reaches the provider's own implementation.
    func newAccountHome(named name: String, home: URL) -> URL?
    /// The steps a person follows to sign in to that account.
    func newAccountGuide(name: String, accountHome: URL) -> AccountGuide?
}

public extension ProviderPlugin {
    var accountEnvironmentVariable: String? { nil }
    func defaultAccountHome(home: URL) -> URL? { nil }
    var nodeScriptMarkers: [String] { [] }
    var quotaUnavailableText: String { "This provider reports no usage counters." }
    func isAvailable(home: URL) -> Bool { true }

    func transcriptCandidates(for account: ProviderAccount, context: ProviderContext) -> [URL]? { nil }
    func watchedDirectories(context: ProviderContext) -> [URL] { [] }
    func skipsDirectory(named name: String) -> Bool { false }

    func sessions(for account: ProviderAccount, context: ProviderContext) -> [AgentSession] { [] }
    func settle(_ session: AgentSession, transcript: URL, context: ProviderContext) -> AgentSession { session }

    func sessionProcesses(for account: ProviderAccount) -> [String: SessionProcess] { [:] }

    func attributeAccount(for session: AgentSession, accounts: [ProviderAccount]) -> ProviderAccount? {
        let cwd = session.standardizedCWD
        if let owner = accounts.first(where: { $0.projectPaths.contains(cwd) }) { return owner }
        return accounts.count == 1 ? accounts.first : nil
    }

    func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> { .failure(.notSignedIn) }
    func discardCachedCredential(for account: ProviderAccount) {}
    func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        .failed(quotaUnavailableText)
    }
}

public enum ProviderRegistry {
    /// Providers compiled into this build, in notch order.
    public static let builtIn: [any ProviderPlugin] = [CodexProvider(), ClaudeProvider(), CursorProvider()]

    public static func plugin(_ id: String, from plugins: [any ProviderPlugin] = builtIn) -> (any ProviderPlugin)? {
        plugins.first { $0.id == id }
    }

    public static func enabled(_ settings: AppSettings, from plugins: [any ProviderPlugin] = builtIn, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [any ProviderPlugin] {
        plugins.filter { settings.isEnabled($0, home: home) }
    }
}

/// What a person has to do to add another account of a provider. The app creates
/// the directory and shows these steps; it never performs a login itself.
public struct AccountGuide: Sendable, Hashable {
    public struct Step: Sendable, Hashable {
        public let title: String
        public let text: String
        /// Shown in a copyable code block when present.
        public let snippet: String?

        public init(title: String, text: String, snippet: String? = nil) {
            self.title = title
            self.text = text
            self.snippet = snippet
        }
    }

    public let summary: String
    public let steps: [Step]
    /// The file whose appearance means the login has completed.
    public let completionMarker: String

    public init(summary: String, steps: [Step], completionMarker: String) {
        self.summary = summary
        self.steps = steps
        self.completionMarker = completionMarker
    }
}

public extension ProviderPlugin {
    /// Nil when the provider has one account per machine.
    func newAccountHome(named name: String, home: URL) -> URL? { nil }
    func newAccountGuide(name: String, accountHome: URL) -> AccountGuide? { nil }
}
