import Foundation

/// Where a session was started. Recorded, not filtered: the settings decide which
/// sources are shown.
public enum SessionSource: String, Codable, Sendable, Hashable, CaseIterable {
    case editor
    case terminal
    /// SDK runs, or a transcript whose entry point this build does not recognise.
    case unknown
}

public enum SessionState: String, Sendable {
    case working = "Recently active"
    /// Blocked on a person: a question, a permission prompt, a plan to approve.
    /// The main loop is inside a tool call that has no agent behind it and has
    /// been open far longer than any real tool takes to answer.
    case waiting = "Waiting for you"
    case idle = "Idle"
}

public struct UsageGauge: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public let label: String
    public let percentage: Double
    public let detail: String
    public let isEstimated: Bool
    /// Which account this meter belongs to. Two logins are two subscriptions, so
    /// their meters are shown side by side, never combined.
    public let group: String?
    /// Kept as a date, not baked into `detail`, so the countdown re-renders as time
    /// passes instead of freezing at whatever it read when the file was parsed.
    public let resetsAt: Date?

    public init(id: String, label: String, percentage: Double, detail: String, isEstimated: Bool = false, group: String? = nil, resetsAt: Date? = nil) {
        self.id = id
        self.label = label
        self.percentage = min(max(percentage, 0), 100)
        self.detail = detail
        self.isEstimated = isEstimated
        self.group = group
        self.resetsAt = resetsAt
    }

    /// Identity without the account suffix, so the same window can be recognised
    /// across accounts: `quota@work` and `quota` are both the five-hour window.
    public var baseID: String { id.split(separator: "@").first.map(String.init) ?? id }
    /// The rolling short window ("current session" / five-hour).
    public var isSessionWindow: Bool { baseID == "quota" }

    public func grouped(as group: String) -> UsageGauge {
        UsageGauge(id: "\(id)@\(group)", label: label, percentage: percentage, detail: detail, isEstimated: isEstimated, group: group, resetsAt: resetsAt)
    }
}

/// A window of an editor or terminal, as the Accessibility API reports it.
public struct HostWindow: Identifiable, Sendable, Hashable {
    public let id: String
    public let applicationName: String
    public let bundleIdentifier: String
    public let processIdentifier: Int32
    public let title: String
    public let documentURL: String?

    public init(id: String, applicationName: String, bundleIdentifier: String, processIdentifier: Int32, title: String, documentURL: String?) {
        self.id = id
        self.applicationName = applicationName
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.title = title
        self.documentURL = documentURL
    }

    public var editorName: String { applicationName.isEmpty ? "the editor" : applicationName }
}

/// One launch a session made in the background: an agent, or a shell command.
public struct BackgroundWork: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case agent
        case command
    }

    public let id: String
    public let kind: Kind
    /// Where a command writes its output, as its launch message said.
    public let outputPath: String?

    public init(id: String, kind: Kind, outputPath: String?) {
        self.id = id
        self.kind = kind
        self.outputPath = outputPath
    }
}

/// A tool call the main loop issued and has not yet been given a result for.
///
/// While one of these is open the main loop is blocked inside that call, whatever
/// the last record's stop reason says. Measured on real transcripts, that is the
/// only reliable way to see a session that is waiting on a subagent: the parent
/// writes nothing at all for as long as the child runs.
public struct PendingCall: Sendable, Hashable {
    /// The `tool_use` id, which is also what a subagent's sidecar records as its
    /// `toolUseId`, so the two can be matched exactly.
    public let id: String
    public let name: String?
    public let issuedAt: Date

    public init(id: String, name: String?, issuedAt: Date) {
        self.id = id
        self.name = name
        self.issuedAt = issuedAt
    }
}

public struct AgentSession: Identifiable, Sendable, Hashable {
    public let id: String
    public let providerID: String
    public let cwd: String
    public var lastActive: Date
    public var state: SessionState
    public let model: String?
    public let branch: String?
    public var gauges: [UsageGauge]
    /// True only when the local transcript contains an explicit successful end signal.
    public var completionSignal: Bool
    public var source: SessionSource
    public var window: HostWindow?
    /// Which account (login) owns this session, when it can be attributed.
    public var account: String?
    /// When a working session should be treated as stale. Set by whoever judged the
    /// session last: the parser for the main loop, the probe once the session's
    /// outstanding background work has been checked on disk.
    public var staleAfter: Date?
    /// Work this session handed to the background that the transcript has not yet
    /// reported finished. The parser lists it and the provider checks each item on
    /// disk, because most completions are consumed from the harness's queue and never
    /// become a record the parser could pair with the launch.
    public var backgroundWork: [BackgroundWork] = []
    /// Tool calls the main loop is currently blocked inside. Listed by the parser
    /// and judged by the probe, which can tell a subagent still working from a call
    /// whose session died.
    public var pendingCalls: [PendingCall] = []
    /// The agent process the process table matched to this session, if any.
    public var processIdentifier: Int32?

    public init(
        id: String,
        providerID: String,
        cwd: String,
        lastActive: Date,
        state: SessionState,
        model: String?,
        branch: String?,
        gauges: [UsageGauge],
        completionSignal: Bool,
        source: SessionSource = .unknown,
        window: HostWindow? = nil,
        account: String? = nil,
        staleAfter: Date? = nil,
        backgroundWork: [BackgroundWork] = [],
        pendingCalls: [PendingCall] = [],
        processIdentifier: Int32? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.cwd = cwd
        self.lastActive = lastActive
        self.state = state
        self.model = model
        self.branch = branch
        self.gauges = gauges
        self.completionSignal = completionSignal
        self.source = source
        self.window = window
        self.account = account
        self.staleAfter = staleAfter
        self.backgroundWork = backgroundWork
        self.pendingCalls = pendingCalls
        self.processIdentifier = processIdentifier
    }

    public var workspaceName: String {
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty || name == "/" ? "Unknown workspace" : name
    }

    public var standardizedCWD: String { URL(fileURLWithPath: cwd).standardizedFileURL.path }

    public var hasWindow: Bool { window != nil }

    /// This session's own context pressure, if the transcript reported usage.
    public var contextGauge: UsageGauge? { gauges.first { $0.id == "context" } }

    /// `claude-opus-5` -> `opus 5`, `gpt-5.6-sol` -> `gpt 5.6`.
    public var shortModelName: String? {
        guard let model, !model.isEmpty, model != "<synthetic>" else { return nil }
        let trimmed = model.replacingOccurrences(of: "claude-", with: "")
        let parts = trimmed.split(separator: "-").prefix(2)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Copy-and-mutate on purpose: rebuilding through the initializer silently
    /// dropped every field added later.
    public func matched(to window: HostWindow) -> AgentSession {
        var copy = self
        copy.window = window
        return copy
    }
}
