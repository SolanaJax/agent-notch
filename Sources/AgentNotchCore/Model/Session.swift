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
    /// The name of the account this meter belongs to, for drawing. Two logins are two
    /// subscriptions, so their meters are shown side by side, never combined.
    public let group: String?
    /// Which account this meter belongs to: the login's own id, its home path. Names
    /// are only for drawing, so two logins with one name stay two, and a rename keeps
    /// its meters. Nil on meters stored before logins were told apart this way.
    public let account: String?
    /// Kept as a date, not baked into `detail`, so the countdown re-renders as time
    /// passes instead of freezing at whatever it read when the file was parsed.
    public let resetsAt: Date?
    /// Set when the meter is money against a monthly cap rather than a window.
    public let spend: Spend?
    /// How long the window runs, start to reset, as the vendor gave it. Nil when the
    /// vendor did not say, and then nothing is forecast: a window is never assumed
    /// to be five hours or a week.
    public let windowLength: TimeInterval?
    /// When the numbers were read. The pace is worked out from this moment, not
    /// from when the meter is drawn.
    public let readAt: Date?

    /// The longest window taken as real. Every window a vendor sends today is at most
    /// a month; a longer one is junk, and a forecast from it would be too.
    static let longestWindow: TimeInterval = 366 * 86_400

    public init(id: String, label: String, percentage: Double, detail: String, isEstimated: Bool = false, group: String? = nil, account: String? = nil, resetsAt: Date? = nil, spend: Spend? = nil, windowLength: TimeInterval? = nil, readAt: Date? = nil) {
        self.id = id
        self.label = label
        self.percentage = percentage.isFinite ? min(max(percentage, 0), 100) : 0
        self.detail = detail
        self.isEstimated = isEstimated
        self.group = group
        self.account = account
        self.resetsAt = resetsAt
        self.spend = spend
        self.windowLength = windowLength.flatMap { $0.isFinite && $0 > 0 && $0 <= Self.longestWindow ? $0 : nil }
        self.readAt = readAt
    }

    /// What tells one login's meters from another's: its id where known, else its name.
    public var groupKey: String? { account ?? group }

    /// What the ring and its number are coloured by: where the meter is heading. For
    /// a spend cap that is the month's end, for a window its reset, each at the rate
    /// so far, so a limit that will run out shows as one while little of it is used.
    /// The reading itself wherever there is no pace to go by.
    public func pressure(at now: Date) -> Double {
        if let spend { return spend.pace?.percentage ?? percentage }
        return freshWindow(at: now).flatMap(pace(in:))?.percentage ?? percentage
    }

    /// A spend cap read in an earlier month has reset since, on the 1st at 00:00 UTC,
    /// so until new numbers come the month is shown from zero.
    public func rolledOver(at now: Date) -> UsageGauge {
        guard let spend, let start = Spend.calendar.dateInterval(of: .month, for: now)?.start, spend.asOf < start else { return self }
        let reset = Spend(used: 0, limit: spend.limit, currency: spend.currency, asOf: start)
        return UsageGauge(id: id, label: label, percentage: 0, detail: reset.amounts, isEstimated: isEstimated, group: group, account: account, resetsAt: resetsAt, spend: reset, windowLength: windowLength, readAt: readAt)
    }

    /// The same meter stamped with when it was read, unless it already says.
    public func read(at date: Date) -> UsageGauge {
        guard readAt == nil else { return self }
        return UsageGauge(id: id, label: label, percentage: percentage, detail: detail, isEstimated: isEstimated, group: group, account: account, resetsAt: resetsAt, spend: spend, windowLength: windowLength, readAt: date)
    }

    // MARK: Forecast

    /// A forecast needs a tenth of the window gone. Claude's five-hour window opens
    /// on the first message, so its first minutes are nearly always its busiest, and
    /// the average since the start overstates the rate until a fair part has passed.
    /// A tenth is 30 minutes of five hours, 17 hours of a week and 3 days of 30. A
    /// judgement, not a measurement. It also covers a window that has just reset.
    static let forecastMinimumShare = 0.1
    /// A reading older than a tenth of its window, or half an hour if that is longer,
    /// is too old to forecast from: use can have changed since. The half hour keeps
    /// a five-hour window's forecast through a few missed five-minute refreshes.
    static let forecastFreshShare = 0.1
    static let forecastFreshFloor: TimeInterval = 1_800

    /// Where the window is heading at its rate so far, or nil when there is nothing
    /// honest to say. A spend cap has its own pace, `Spend.pace`.
    public func forecast(at now: Date) -> Forecast? {
        guard let window = freshWindow(at: now) else { return nil }
        // A used-up window has nothing left to forecast, however early it is.
        if percentage >= 100 { return .limitReached }
        guard let pace = pace(in: window) else { return nil }
        return pace.capReachedAt.map(Forecast.runsOut(at:)) ?? .lastsUntilReset
    }

    /// The window this reading belongs to, while the reading can still speak for it.
    private func freshWindow(at now: Date) -> DateInterval? {
        // Unknown length: where the window started cannot be worked out.
        guard spend == nil, let windowLength, let resetsAt, let readAt else { return nil }
        // A reset in the past means the window has started over since the reading,
        // and the reading is about the one before.
        guard resetsAt > now else { return nil }
        // Too old, or stamped well into the future, which only a junk clock gives. A
        // few minutes ahead is allowed: a usage round and a scan each take their own
        // time, and the card is drawn at the scan's.
        let age = now.timeIntervalSince(readAt)
        guard age >= -300, age <= max(windowLength * Self.forecastFreshShare, Self.forecastFreshFloor) else { return nil }
        return DateInterval(start: resetsAt.addingTimeInterval(-windowLength), duration: windowLength)
    }

    /// The window's pace as of the reading, on a scale of 100. Nil too early in the
    /// window, and for a reading taken outside it, before it opened or after it reset.
    private func pace(in window: DateInterval) -> Pace? {
        guard let readAt else { return nil }
        return Pace.project(used: percentage, limit: 100, window: window, asOf: readAt, minimumElapsed: window.duration * Self.forecastMinimumShare)
    }

    /// Identity without the account suffix, so the same window can be recognised
    /// across accounts: `quota@work` and `quota` are both the five-hour window.
    public var baseID: String { id.split(separator: "@").first.map(String.init) ?? id }
    /// The rolling short window ("current session" / five-hour).
    public var isSessionWindow: Bool { baseID == "quota" }

    /// Files the meter under a login. The id carries the login's own id when given,
    /// so two logins with one name never share a meter id.
    public func grouped(as group: String, account: String? = nil) -> UsageGauge {
        UsageGauge(id: "\(id)@\(account ?? group)", label: label, percentage: percentage, detail: detail, isEstimated: isEstimated, group: group, account: account, resetsAt: resetsAt, spend: spend, windowLength: windowLength, readAt: readAt)
    }

    /// The same meter under the login's current name, for drawing after a rename.
    public func named(_ group: String) -> UsageGauge {
        UsageGauge(id: id, label: label, percentage: percentage, detail: detail, isEstimated: isEstimated, group: group, account: account, resetsAt: resetsAt, spend: spend, windowLength: windowLength, readAt: readAt)
    }
}

/// Where a quota window is heading, as the card says it.
public enum Forecast: Sendable, Hashable {
    /// At the rate so far, what is left lasts until the window resets.
    case lastsUntilReset
    /// At the rate so far, the limit is reached at this moment, before the reset.
    case runsOut(at: Date)
    /// The reading is already at the limit.
    case limitReached
}

/// Where a metered allowance is heading if use goes on at its average rate since
/// its window opened. The one implementation behind a monthly spend cap's pace and
/// a quota window's forecast.
public struct Pace: Sendable, Hashable {
    /// Use at the window's end, in the limit's units.
    public let projected: Double
    /// That use as a share of the limit; above 100 when it runs out first.
    public let percentage: Double
    /// When the limit is reached at this rate, if within the window; the reading time
    /// itself once it has been.
    public let capReachedAt: Date?

    /// Nil when less than `minimumElapsed` of the window had passed at the reading,
    /// when the reading falls outside the window, and for a junk reading.
    public static func project(used: Double, limit: Double, window: DateInterval, asOf: Date, minimumElapsed: TimeInterval) -> Pace? {
        guard limit > 0 else { return nil }
        let elapsed = asOf.timeIntervalSince(window.start)
        guard elapsed > 0, elapsed >= minimumElapsed, elapsed <= window.duration else { return nil }
        let rate = used / elapsed
        let projected = rate * window.duration
        let capReachedAt = used >= limit
            ? asOf
            : projected > limit ? asOf.addingTimeInterval((limit - used) / rate) : nil
        // Capped so a junk reading cannot reach the Int the card formats it with.
        let percentage = projected / limit * 100
        guard percentage.isFinite else { return nil }
        return Pace(projected: projected, percentage: min(percentage, 999_999), capReachedAt: capReachedAt)
    }
}

/// The spend cap's pace is the shared one; the name is kept for its callers.
public typealias SpendPace = Pace

/// Money spent against a monthly cap, for a plan billed by use instead of metered in
/// windows. Amounts are in the currency's units.
public struct Spend: Sendable, Hashable, Codable {
    public let used: Double
    public let limit: Double
    public let currency: String
    /// When the amounts were read; the month is projected from here.
    public let asOf: Date

    public init(used: Double, limit: Double, currency: String, asOf: Date) {
        self.used = used
        self.limit = limit
        self.currency = currency
        self.asOf = asOf
    }

    /// Where the month ends if spending goes on at its rate so far. The cap resets at
    /// 00:00 UTC on the 1st, so the month is a UTC month. Nil through its first day,
    /// when a few hours of use would project wildly.
    public var pace: SpendPace? {
        guard let month = Self.calendar.dateInterval(of: .month, for: asOf) else { return nil }
        return Pace.project(used: used, limit: limit, window: month, asOf: asOf, minimumElapsed: 86_400)
    }

    /// In the Mac's own currency format, with cents only where there are some.
    public func formatted(_ amount: Double) -> String {
        amount.formatted(.currency(code: currency).precision(.fractionLength(amount == amount.rounded() ? 0 : 2)))
    }

    /// "772,47 US$ of 5.000 US$", in the Mac's format.
    public var amounts: String { "\(formatted(used)) of \(formatted(limit))" }

    /// The cap's month, `2026-10`.
    public var month: String { Self.month(of: asOf) }

    /// The UTC month a moment falls in, `2026-10`, which sorts as text.
    public static func month(of date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    static let calendar: Calendar = {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return utc
    }()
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
    public var cwd: String
    public var lastActive: Date
    public var state: SessionState
    /// A `var` so the status line, which knows a model switch before the next reply
    /// is written, can correct it.
    public var model: String?
    public let branch: String?
    public var gauges: [UsageGauge]
    /// True only when the local transcript contains an explicit end signal.
    public var completionSignal: Bool
    /// The explicit end said the run failed, such as a Codex turn that completed
    /// with an error. Only the fact is kept, never the error text, which can hold
    /// the prompt or file paths.
    public var runFailed = false
    /// Why the run failed, in plain words, when Claude Code's lifecycle events said:
    /// "hit a usage limit", "needs signing in again". Never the error's own text.
    public var failureReason: String?
    /// The session's name, from Claude Code's status line when that is installed.
    public var title: String?
    /// A Claude background session from `claude agents`, which has its own row
    /// whether or not a process is behind it.
    public var isBackground = false
    /// Tokens in the context at the newest usage record, so a real window size from
    /// the status line can replace the table's estimate.
    public var contextTokens: Double?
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
    /// The newest prompt the person typed, and the newest record the model wrote,
    /// within the part of the transcript that was read.
    public var lastPrompt: Date?
    public var lastReply: Date?
    /// What the harness itself says the session is waiting on a person for, such as
    /// "permission prompt". It overrules what the transcript implies: a prompt opening
    /// writes no transcript record at all.
    public var attention: String?
    /// No agent process runs in the session's folder, and the table could place every
    /// process it lists, so the chat is closed rather than merely quiet.
    public var isClosed = false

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
        // Keep the release and family visible on the narrow session row.
        let id = model.lowercased()
        if id == "gpt-6.3-astra" || id.hasPrefix("gpt-6.3-astra-") { return "GPT-6.3 Astra" }
        if id == "claude-fable-5-2" || id.hasPrefix("claude-fable-5-2-") { return "Fable 5.2" }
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
