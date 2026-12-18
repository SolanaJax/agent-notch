import AgentNotchBridgeKit
import Foundation

/// What Claude Code's opt-in status line and lifecycle events have said, kept beside
/// the scanner as a second source of evidence and never instead of it.
///
/// Every kind of evidence ages out on its own clock, so an event that was missed,
/// such as a `Stop` lost while the app was closed, can never hold a session in one
/// state: once a mark is old, or the transcript has moved on past it, the scanner's
/// own reading stands. Each mark keeps the time the bridge ran, not the time it
/// arrived, and a message older than the mark already held changes nothing, so
/// duplicates and late arrivals are harmless. In memory only; nothing is written.
public struct SessionEvidenceStore: Sendable, Equatable {
    /// What a lifecycle event says about a session.
    public enum Lifecycle: Sendable, Hashable {
        /// A turn started: a prompt was submitted, a subagent was started, or
        /// compaction began.
        case working
        /// Claude Code is asking the person something: "permission prompt" or
        /// "input needed", the registry's own words.
        case waiting(String)
        /// The turn ended. `background` counts work still running that will wake the
        /// session again, which keeps it from reading as finished.
        case finished(background: Int)
        /// The turn ended on an API error, with why in plain words when known.
        case failed(String?)
        /// The turn or session ended without anything worth a notice: an interrupt,
        /// the session closing, or a minute of nothing after a finished turn.
        case quiet
    }

    public struct Mark: Sendable, Hashable {
        public let lifecycle: Lifecycle
        public let at: Date
        public let event: String
    }

    /// The latest status line of one session.
    public struct StatusLine: Sendable, Hashable {
        public var at: Date
        public var name: String?
        public var model: String?
        public var contextSize: Double?
        public var inputTokens: Double?
        /// `cost.total_api_duration_ms`, which grows only when a response arrives.
        public var apiMilliseconds: Double?
    }

    /// One login's quota window as its status line reported it.
    public struct RateLimit: Sendable, Hashable {
        public var percentage: Double
        public var resetsAt: Date
        /// When the numbers were last new: a redraw repeats them, and is not a reading.
        /// Nil when no line has shown a response since they were set, as for the
        /// first line seen, which can carry numbers hours old: then they are shown
        /// where nothing else is, but never outrank a reading with a time, and give
        /// no forecast.
        public var readAt: Date?
        /// When they were last reported at all.
        public var seenAt: Date
        /// The session whose line last set the numbers, nil for a line naming none.
        public var sessionID: String? = nil
    }

    // MARK: Ages, each a judgement rather than a measurement

    /// A turn reported started stays working this long without the transcript moving,
    /// the same span the scanner gives a quiet turn by default.
    public static let workingLife: TimeInterval = 15 * 60
    /// A question reported open stays waiting this long at most. The registry and
    /// the transcript take over well before in practice.
    public static let waitingLife: TimeInterval = 30 * 60
    /// An end, failure or interrupt is news for this long; by then the transcript says
    /// the same, or something newer.
    public static let endLife: TimeInterval = 15 * 60
    /// A status line not redrawn for this long no longer speaks for its session's
    /// model, name or context.
    public static let statusLineLife: TimeInterval = 30 * 60
    /// A quota reading is offered until its reset, and never once this old.
    public static let rateLimitLife: TimeInterval = 6 * 3_600
    /// The transcript is written moments after the hook runs, so a record this close
    /// after a mark is the same moment, not newer evidence.
    public static let transcriptLag: TimeInterval = 5
    /// A bridge clock further off than this from the app's is not trusted, and the
    /// arrival time is used instead.
    static let clockSkew: TimeInterval = 300

    private var marks: [String: Mark] = [:]
    private var lines: [String: StatusLine] = [:]
    private var limits: [String: [String: RateLimit]] = [:]
    private var heard: [String: [String: Date]] = [:]
    /// The login folder each session's mark and status line came from, so they go when
    /// that login is taken out of its list (`keep(onlyFrom:)`).
    private var markHomes: [String: String] = [:]
    private var lineHomes: [String: String] = [:]

    public init() {}

    /// Whether a message of `kind` from the login folder `folder` is taken: a status line
    /// only while the folder is in the status line list, an event only while it is in the
    /// events list, to the letter. The folder and the entries come spelled as
    /// `Bridge.loginFolder` gives them (`takes(_:from:)`); nothing is looked up here.
    public static func takes(_ kind: Bridge.Kind, folder: String, statusLine: [String], hooks: [String]) -> Bool {
        (kind == .statusline ? statusLine : hooks).contains { $0.isExactly(folder) }
    }

    /// The two lists as `takes` reads them, each entry with its links resolved now.
    public static func resolved(_ settings: IntegrationSettings) -> (statusLine: [String], hooks: [String]) {
        (settings.claudeStatusLine.map(Bridge.loginFolder), settings.claudeHooks.map(Bridge.loginFolder))
    }

    /// `takes` for a message as it came, by the lists `settings` holds.
    public static func takes(_ message: BridgeMessage, from settings: IntegrationSettings) -> Bool {
        let lists = resolved(settings)
        return takes(message.kind, folder: Bridge.loginFolder(message.home), statusLine: lists.statusLine, hooks: lists.hooks)
    }

    /// Everything heard from a login whose list no longer takes that kind of message
    /// dropped: its sessions' marks and status lines, its quota readings and when it was
    /// last heard.
    public mutating func keep(onlyFrom settings: IntegrationSettings) {
        let lists = Self.resolved(settings)
        func taken(_ kind: Bridge.Kind, _ folder: String?) -> Bool {
            folder.map { Self.takes(kind, folder: $0, statusLine: lists.statusLine, hooks: lists.hooks) } ?? false
        }
        marks = marks.filter { taken(.hook, markHomes[$0.key]) }
        lines = lines.filter { taken(.statusline, lineHomes[$0.key]) }
        markHomes = markHomes.filter { marks[$0.key] != nil }
        lineHomes = lineHomes.filter { lines[$0.key] != nil }
        limits = limits.filter { taken(.statusline, $0.key) }
        for (folder, kinds) in heard {
            let kept = kinds.filter { kind, _ in Bridge.Kind(rawValue: kind).map { taken($0, folder) } ?? false }
            heard[folder] = kept.isEmpty ? nil : kept
        }
    }

    /// The latest message of each kind from a login, for Settings to show it working.
    public func lastHeard(home: String, kind: Bridge.Kind) -> Date? {
        heard[Bridge.loginFolder(home)]?[kind.rawValue]
    }

    // MARK: Ingest

    public mutating func ingest(_ message: BridgeMessage, receivedAt: Date) {
        let at = abs(message.sentAt.timeIntervalSince(receivedAt)) <= Self.clockSkew ? message.sentAt : receivedAt
        let home = Bridge.loginFolder(message.home)
        heard[home, default: [:]][message.kind.rawValue] = max(heard[home]?[message.kind.rawValue] ?? at, at)
        switch message.kind {
        case .hook: ingestHook(message, home: home, at: at)
        case .statusline: ingestStatusLine(message, home: home, at: at)
        }
    }


    private mutating func ingestHook(_ message: BridgeMessage, home: String, at: Date) {
        guard let sessionID = message.text("session_id"), let event = message.text("hook_event_name") else { return }
        // Older than what is held: a late or repeated delivery, which changes nothing.
        if let held = marks[sessionID], held.at >= at { return }
        switch Self.lifecycle(for: event, message: message) {
        case .some(.some(let lifecycle)):
            marks[sessionID] = Mark(lifecycle: lifecycle, at: at, event: event)
            markHomes[sessionID] = home
        case .some(.none):
            marks[sessionID] = nil
            markHomes[sessionID] = nil
        case .none: return
        }
    }

    /// What one event means. Nil: the event says nothing about state. `.some(nil)`:
    /// it ends whatever was held, as a new session or a finished compaction does.
    static func lifecycle(for event: String, message: BridgeMessage) -> Lifecycle?? {
        switch event {
        case "UserPromptSubmit", "PreCompact":
            return .some(.working)
        case "SubagentStart":
            // Claude Code runs agents of its own after a turn, such as prompt
            // suggestions, which carry no agent type and are not the session working.
            return message.text("agent_type") == nil ? nil : .some(.working)
        case "PermissionRequest":
            return .some(.waiting("permission prompt"))
        case "Notification":
            switch message.text("notification_type") {
            case "permission_prompt": return .some(.waiting("permission prompt"))
            case "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input": return .some(.waiting("input needed"))
            case "idle_prompt": return .some(.quiet)
            default: return nil
            }
        case "Stop":
            let background = count(message.number("background_tasks")) + count(message.number("session_crons"))
            return .some(.finished(background: background))
        case "StopFailure":
            return .some(.failed(failureReason(message.text("error"))))
        case "Interrupt", "SessionEnd":
            return .some(.quiet)
        case "SessionStart", "PostCompact":
            return .some(nil)
        default:
            return nil
        }
    }

    /// A count from a message, kept to a sane range: a number too large for an `Int`,
    /// or not finite, traps when converted unchecked. Past a thousand the exact
    /// count says nothing more than "there is work".
    static func count(_ value: Double?) -> Int {
        guard let value, value.isFinite, value > 0 else { return 0 }
        return Int(min(value, 1_000))
    }

    /// `StopFailure`'s error type in plain words. Nil for `unknown` and for anything
    /// this build does not know, so the notice says only that it failed.
    public static func failureReason(_ error: String?) -> String? {
        switch error {
        case "rate_limit": "hit a usage limit"
        case "authentication_failed", "oauth_org_not_allowed": "needs signing in again"
        case "billing_error", "account_on_hold": "a billing problem"
        case "server_error": "a server error"
        case "invalid_request": "the request was refused"
        case "model_not_found": "the model is not available"
        case "max_output_tokens": "the reply was too long"
        case "cloud_credential_error": "cloud sign-in failed"
        default: nil
        }
    }

    private mutating func ingestStatusLine(_ message: BridgeMessage, home: String, at: Date) {
        if let sessionID = message.text("session_id") {
            let previous = lines[sessionID]
            if previous.map({ $0.at <= at }) ?? true {
                lines[sessionID] = StatusLine(
                    at: at,
                    name: message.text("session_name"),
                    model: message.text("model.id"),
                    contextSize: message.number("context_window.context_window_size").flatMap { $0 > 0 ? $0 : nil },
                    inputTokens: message.number("context_window.total_input_tokens").flatMap { $0 >= 0 ? $0 : nil },
                    apiMilliseconds: message.number("cost.total_api_duration_ms")
                )
                lineHomes[sessionID] = home
            }
            // A response arrived since this session's last line: the limits it carries
            // were read just now, even if they did not change. A session's first line
            // proves no such thing: a redraw of a session idle for hours carries the
            // limits of its own last response, however old.
            let responded = previous.map { old in
                old.at <= at && (message.number("cost.total_api_duration_ms") ?? 0) > (old.apiMilliseconds ?? 0)
            } ?? false
            ingestLimits(message, home: home, at: at, fresh: responded, sessionID: sessionID)
        } else {
            ingestLimits(message, home: home, at: at, fresh: false, sessionID: nil)
        }
    }

    private mutating func ingestLimits(_ message: BridgeMessage, home: String, at: Date, fresh: Bool, sessionID: String?) {
        for window in ["five_hour", "seven_day"] {
            guard let used = message.number("rate_limits.\(window).used_percentage"),
                  let reset = message.number("rate_limits.\(window).resets_at").flatMap(Date.agentEpoch) else { continue }
            let percentage = min(max(used, 0), 100)
            let held = limits[home]?[window]
            // An older line than the one held says nothing new.
            if let held, held.seenAt > at { continue }
            let changed = held.map { $0.percentage != percentage || $0.resetsAt != reset } ?? true
            // The limits are the login's, but each session's line carries those of its
            // own last response. Another session's line with no new response may be
            // repeating older numbers, and does not replace a reading still current.
            if changed, !fresh, let held, held.resetsAt > at, held.sessionID == nil || held.sessionID != sessionID { continue }
            // Only a response proves when the numbers were read. Changed numbers with
            // none behind them are shown, but not as read now.
            let readAt: Date? = fresh ? at : changed ? nil : held?.readAt
            limits[home, default: [:]][window] = RateLimit(percentage: percentage, resetsAt: reset, readAt: readAt, seenAt: at, sessionID: changed || fresh ? sessionID : held?.sessionID)
        }
    }

    /// Drops what has aged out, so the store stays small however long the app runs.
    public mutating func prune(now: Date) {
        marks = marks.filter { now.timeIntervalSince($0.value.at) < Self.life(of: $0.value.lifecycle) }
        lines = lines.filter { now.timeIntervalSince($0.value.at) < Self.statusLineLife }
        markHomes = markHomes.filter { marks[$0.key] != nil }
        lineHomes = lineHomes.filter { lines[$0.key] != nil }
        limits = limits.compactMapValues { windows in
            let kept = windows.filter { $0.value.resetsAt > now && now.timeIntervalSince($0.value.seenAt) < Self.rateLimitLife }
            return kept.isEmpty ? nil : kept
        }
    }

    static func life(of lifecycle: Lifecycle) -> TimeInterval {
        switch lifecycle {
        case .working: workingLife
        case .waiting: waitingLife
        case .finished, .failed, .quiet: endLife
        }
    }

    // MARK: Read

    /// The lifecycle mark for a session, while it is still young enough to count.
    public func mark(for sessionID: String, now: Date) -> Mark? {
        guard let mark = marks[sessionID], now.timeIntervalSince(mark.at) < Self.life(of: mark.lifecycle) else { return nil }
        return mark
    }

    /// Whether a session's lifecycle mark and status line are the same in both
    /// stores. A process ended for being left behind is checked this way right
    /// before the signal: an event or a redraw since the scan means work may have
    /// resumed, so it is left running. Kept whole, not by age, so a mark that aged
    /// out between the two also counts as a change, which only delays the end.
    public func sameActivity(for sessionID: String, as other: SessionEvidenceStore) -> Bool {
        marks[sessionID] == other.marks[sessionID] && lines[sessionID] == other.lines[sessionID]
    }

    /// Whether anything heard says the session is in use: a mark of work, an open
    /// prompt, or a turn that ended with work left in the background, while young
    /// enough to count, or a status line drawn for it within `statusLineLife`. Read
    /// on its own, not weighed against the transcript as `applied` does: a process is
    /// never ended on the word of a transcript the events may be ahead of. Holding a
    /// process for a while longer than needed costs nothing.
    public func showsActivity(for sessionID: String, now: Date) -> Bool {
        if statusLine(for: sessionID, now: now) != nil { return true }
        guard let mark = mark(for: sessionID, now: now) else { return false }
        switch mark.lifecycle {
        case .working, .waiting: return true
        case .finished(let background): return background > 0
        case .failed, .quiet: return false
        }
    }

    /// Whether a left-behind process of the session may be ended now, by what was
    /// heard: nothing shows the session in use, and nothing new about it came in
    /// since `scanned`, the evidence of the scan that chose it. The first alone would
    /// let an event already there at the scan through, the second alone a prompt that
    /// was open before the scan began.
    public func allowsEnding(_ sessionID: String, since scanned: SessionEvidenceStore, now: Date) -> Bool {
        sameActivity(for: sessionID, as: scanned) && !showsActivity(for: sessionID, now: now)
    }

    public func statusLine(for sessionID: String, now: Date) -> StatusLine? {
        guard let line = lines[sessionID], now.timeIntervalSince(line.at) < Self.statusLineLife else { return nil }
        return line
    }

    /// A login's five-hour and weekly meters from its status line, under the same ids
    /// and labels the usage endpoint's meters have, each with the time its numbers
    /// were last new. Nothing past its reset.
    public func rateLimitGauges(home: String, name: String, account: String, now: Date) -> [UsageGauge] {
        let home = Bridge.loginFolder(home)
        let windows: [(key: String, id: String, label: String, length: TimeInterval)] = [
            ("five_hour", "quota", "Current Session", 5 * 3_600),
            ("seven_day", "quota-seven-day", "All Models", 7 * 86_400)
        ]
        return windows.compactMap { window in
            guard let reading = limits[home]?[window.key], reading.resetsAt > now,
                  now.timeIntervalSince(reading.seenAt) < Self.rateLimitLife else { return nil }
            return UsageGauge(
                id: window.id,
                label: window.label,
                percentage: reading.percentage,
                detail: "resets \(reading.resetsAt.relativeAgentFutureDescription)",
                resetsAt: reading.resetsAt,
                windowLength: window.length,
                readAt: reading.readAt
            ).grouped(as: name, account: account)
        }
    }

    /// Live usage with each Claude login's status line readings laid in where the
    /// usage endpoint has nothing, or nothing as new. Compared by when the numbers
    /// were read, so a status line repeating an old reading never covers a fresher
    /// answer from the endpoint.
    public func mergingRateLimits(into live: [String: LiveUsage], accounts: [ProviderAccount], now: Date) -> [String: LiveUsage] {
        var merged = live
        for account in accounts where account.providerID == "claude" {
            let readings = rateLimitGauges(home: account.home.path, name: account.name, account: account.id, now: now)
            guard !readings.isEmpty else { continue }
            var usage = merged["claude"] ?? LiveUsage()
            var newest: Date?
            for reading in readings {
                let readAt = reading.readAt ?? .distantPast
                if let index = usage.gauges.firstIndex(where: { $0.id == reading.id }) {
                    let held = usage.gauges[index]
                    let heldCurrent = (held.resetsAt ?? .distantFuture) > now
                    guard !heldCurrent || (held.readAt ?? .distantPast) < readAt else { continue }
                    usage.gauges[index] = reading
                } else {
                    usage.gauges.append(reading)
                }
                newest = max(newest ?? readAt, readAt)
            }
            // Numbers newer than the endpoint's last success answer the note about
            // why the endpoint had nothing.
            if let newest, let stale = usage.stale?[account.id], stale.since < newest {
                usage.stale?[account.id] = nil
                if usage.stale?.isEmpty == true { usage.stale = nil }
            }
            if usage.note != nil, !usage.gauges.isEmpty { usage.note = nil }
            merged["claude"] = usage
        }
        return merged
    }

    // MARK: Apply

    /// The session with this store's evidence laid over the scanner's reading.
    ///
    /// - The status line names the session and gives the real context window, so the
    ///   meter is no longer the table's estimate. Its model and token count are used
    ///   when the line is at least as new as the transcript.
    /// - A lifecycle mark counts only while no transcript record is clearly newer.
    ///   The registry's own "waiting" stays in charge; a reported question is not
    ///   believed while a command runs under the session's process; a reported end
    ///   is not believed while work it handed to the background is still running.
    public func applied(to session: AgentSession, now: Date, executing: Bool = false) -> AgentSession {
        var session = session
        let sessionID = session.id.split(separator: ":", maxSplits: 1).last.map(String.init) ?? session.id
        if let line = statusLine(for: sessionID, now: now) {
            let current = line.at >= session.lastActive.addingTimeInterval(-Self.transcriptLag)
            if let name = line.name { session.title = name }
            if current, let model = line.model { session.model = model }
            if let size = line.contextSize, let tokens = current ? line.inputTokens ?? session.contextTokens : session.contextTokens, tokens > 0 {
                session.gauges.removeAll { $0.id == "context" }
                session.gauges.append(UsageGauge(id: "context", label: "Context", percentage: tokens / size * 100, detail: "\(JSON.formatTokens(tokens)) / \(JSON.formatTokens(size))"))
            }
        }
        guard let mark = mark(for: sessionID, now: now),
              session.lastActive <= mark.at.addingTimeInterval(Self.transcriptLag) else { return session }
        switch mark.lifecycle {
        case .working:
            guard !session.isClosed, session.attention == nil else { return session }
            session.state = .working
            session.completionSignal = false
            session.runFailed = false
            session.failureReason = nil
            session.lastActive = max(session.lastActive, mark.at)
        case .waiting(let reason):
            guard !session.isClosed, !executing else { return session }
            session.state = .waiting
            session.attention = session.attention ?? reason
        case .finished(let background):
            guard background == 0, session.backgroundWork.isEmpty, session.attention == nil else { return session }
            session.state = .idle
            session.completionSignal = true
            session.lastActive = max(session.lastActive, mark.at)
        case .failed(let reason):
            guard session.attention == nil else { return session }
            session.state = .idle
            session.completionSignal = true
            session.runFailed = true
            session.failureReason = reason
            session.lastActive = max(session.lastActive, mark.at)
        case .quiet:
            guard session.attention == nil else { return session }
            session.state = .idle
            session.completionSignal = false
        }
        return session
    }
}

/// A shared, thread-safe home for the store: the listener writes from its own
/// queue, and each scan takes a copy. A message goes in only from a login whose list
/// takes its kind (`SessionEvidenceStore.takes`), by the lists last given
/// (`take(from:)`); none before the first.
public actor SessionEvidenceHub {
    private var store = SessionEvidenceStore()
    private var lists = IntegrationSettings()

    public init() {}

    /// A message from a login not in its kind's list is dropped unread.
    public func ingest(_ message: BridgeMessage, receivedAt: Date = .now) {
        guard SessionEvidenceStore.takes(message, from: lists) else { return }
        store.ingest(message, receivedAt: receivedAt)
    }

    /// The lists messages are taken by from now on, as the settings hold them; what was
    /// heard from a login they no longer take is dropped (`SessionEvidenceStore.keep`).
    public func take(from settings: IntegrationSettings) {
        lists = settings
        store.keep(onlyFrom: settings)
    }

    public func snapshot(now: Date = .now) -> SessionEvidenceStore {
        store.prune(now: now)
        return store
    }

    public func reset() {
        store = SessionEvidenceStore()
    }
}

extension Date {
    /// Epoch seconds, or milliseconds when the number is too big to be seconds.
    static func agentEpoch(_ value: Double) -> Date? {
        guard value.isFinite, value > 0 else { return nil }
        return Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1_000 : value)
    }
}
