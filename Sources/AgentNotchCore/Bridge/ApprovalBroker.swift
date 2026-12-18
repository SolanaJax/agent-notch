import AgentNotchBridgeKit
import Foundation

/// The one way to answer a held request. `BridgeReply` is the real one; the self-test
/// uses a recorder.
public protocol ApprovalReplying: AnyObject, Sendable {
    var isOpen: Bool { get }
    @discardableResult func send(_ decision: Bridge.Decision, suggestion: Int?) -> Bool
    func whenEnded(_ action: @escaping @Sendable () -> Void)
}

extension BridgeReply: ApprovalReplying {}

/// A Claude permission prompt held for the notch, as the card shows it. In memory
/// only: it is never logged or written, and it is gone once the request ends.
public struct ApprovalRequest: Sendable, Identifiable, Hashable {
    public let id: String
    /// The login's folder, as `Bridge.loginFolder` spells it.
    public let home: String
    public let sessionID: String
    public let kind: Bridge.RequestKind
    public let tool: String
    /// Everything the card shows about what will happen (`Bridge.card`). Nil when it
    /// cannot all be shown, and then nothing is offered but Claude's own prompt.
    public let card: Bridge.Card?
    let suggestionIndex: Int?
    public let receivedAt: Date
    /// When the helper stops waiting, and Claude Code asks in its own window instead.
    public let expiresAt: Date

    public init(_ request: BridgeRequest, receivedAt: Date) {
        id = request.id
        home = Bridge.loginFolder(request.message.home)
        sessionID = request.message.text("session_id") ?? ""
        kind = request.kind
        tool = request.tool
        card = request.card
        suggestionIndex = request.suggestionIndex
        self.receivedAt = receivedAt
        // The helper's clock started the wait. One far off from this one is not trusted.
        let sentAt = request.message.sentAt
        let start = abs(sentAt.timeIntervalSince(receivedAt)) <= 5 ? min(sentAt, receivedAt) : receivedAt
        expiresAt = start.addingTimeInterval(Bridge.answerWait)
    }

    /// Allow is offered only for a permission with a card: only `Bridge.card` makes
    /// one, and only for a request it can show all of, in its fixed rows.
    public var canAllow: Bool {
        kind == .permission && card != nil
    }

    /// Likewise the rules "Always allow" adds, and the suggestion they came from.
    public var canAlwaysAllow: Bool {
        canAllow && card?.rules != nil && suggestionIndex != nil
    }
}

/// The logins answering is on for, in the two forms the app's Claude sources use:
/// the copy they were last brought in line with, for what is only shown and never
/// read from disk, and the record read at the moment, for holding a prompt and
/// sending an answer.
public struct AnsweringLogins {
    /// The copy last brought in line (`ClaudeExtras.sync`).
    public var shown: Set<AnsweringRecord.Entry> = []
    /// Reads the record from disk now (`SettingsKeeper.answeringNow`).
    public var current: (() -> Set<AnsweringRecord.Entry>)?

    public init() {}

    /// What a prompt is held and an answer sent by: the record read now, and none
    /// while there is no way to read it.
    public var deciding: Set<AnsweringRecord.Entry> { current?() ?? [] }

    /// The copy brought in line with `shown`, and what held prompts are kept by from
    /// here (`ApprovalBroker.release(keeping:)`): the record read now, as a click goes
    /// by, never the copy, which can lag the file or keep another spelling of an entry.
    public mutating func sync(_ shown: Set<AnsweringRecord.Entry>) -> Set<AnsweringRecord.Entry> {
        self.shown = shown
        return deciding
    }

    /// The waiting notice's label for a question or a plan (`ApprovalGate.goToClaude`),
    /// by the copy: it is redrawn often and answers nothing.
    public func goToClaude(_ message: BridgeMessage) -> (sessionID: String, kind: Bridge.RequestKind)? {
        ApprovalGate.goToClaude(message, answering: shown)
    }
}

/// Whether a request is held for the notch at all. Every "no" leaves the prompt to
/// Claude Code at once, which is what it would have done without AgentNotch.
public enum ApprovalGate {
    /// Where the person is looking, as far as the app can tell.
    public enum Front: Sendable, Equatable {
        /// The session's own window is in front.
        case window
        /// The app the session runs in is in front, but which of its windows or tabs
        /// is not known.
        case application
        case elsewhere
        /// Where the session runs, or what is in front, is not known.
        case unknown
    }

    /// Held only when answering is on for that login (`AnsweringRecord.lists`, with
    /// `answering` as the app holds the record now), the request is a permission whose
    /// whole command or input the card can show, it names its session, and the session
    /// is known not to be in front. In front, maybe in front, or not known, Claude asks
    /// in place.
    public static func shouldHold(_ request: ApprovalRequest, answering: Set<AnsweringRecord.Entry>, front: Front) -> Bool {
        grant(for: request, answering: answering, front: front) != nil
    }

    /// The record entry a request is held under (`shouldHold`), to hold with it
    /// (`ApprovalBroker.hold`); nil when it is not held.
    public static func grant(for request: ApprovalRequest, answering: Set<AnsweringRecord.Entry>, front: Front) -> AnsweringRecord.Entry? {
        guard request.canAllow, !request.sessionID.isEmpty, front == .elsewhere else { return nil }
        return AnsweringRecord.grant(answering, home: request.home)
    }

    /// A question or a plan from a login with answering on: never answered from the
    /// notch, only named on the waiting notice as something to go to Claude for. Gives
    /// the session id and the kind, and nothing of the question or plan itself.
    public static func goToClaude(_ message: BridgeMessage, answering: Set<AnsweringRecord.Entry>) -> (sessionID: String, kind: Bridge.RequestKind)? {
        guard message.kind == .hook,
              case .text("PermissionRequest") = message.fields["hook_event_name"],
              case .text(let tool) = message.fields["tool_name"],
              case .text(let sessionID) = message.fields["session_id"], !sessionID.isEmpty,
              AnsweringRecord.lists(answering, home: message.home) else { return nil }
        switch tool {
        case "AskUserQuestion": return (sessionID, .question)
        case "ExitPlanMode": return (sessionID, .plan)
        default: return nil
        }
    }

    /// Where a session is, by its process, when its window is not known: in front
    /// when the app in front is one of the process's ancestors, as a terminal or an
    /// editor is. Not known when that chain could not be read to its end, since the
    /// app in front could be in the part not read.
    public static func front(ancestry: [pid_t]?, frontmost: pid_t) -> Front {
        guard let ancestry else { return .unknown }
        return ancestry.contains(frontmost) ? .application : .elsewhere
    }

    /// The session a request names, when it can be told for certain: the login's
    /// account is known, the session was seen under that login by name, and no
    /// other login of the provider has that name. Nil otherwise, which leaves the
    /// prompt to Claude.
    public static func session(_ sessionID: String, home: String, sessions: [AgentSession], accounts: [ProviderAccount]) -> AgentSession? {
        let claude = accounts.filter { $0.providerID == "claude" }
        guard let account = claude.first(where: { Bridge.sameLogin($0.home.path, home) }),
              claude.filter({ $0.name == account.name }).count == 1 else { return nil }
        // To the letter: Swift's == would also match an id or a name spelt with other
        // code points that only look the same. The name check above stays loose, which
        // can only leave more requests to Claude.
        let matching = sessions.filter { $0.id.isExactly("claude:\(sessionID)") && ($0.account?.isExactly(account.name) ?? false) }
        return matching.count == 1 ? matching[0] : nil
    }

    /// The agent process of a session, only when it is known to be the session's own:
    /// Claude Code's own record of the session (`sessions/<pid>.json` in the login's
    /// folder) names this session and the pid, the process table lists that pid, and
    /// its start time agrees with the record's when the record has one
    /// (`SessionScanner.isSameProcess`), and exactly one such process is linked to the
    /// session. Nothing else establishes it: a process that merely runs in the
    /// session's folder, even the only one there, may belong to another session or
    /// another app, so with no record the process, and so the front, is not known.
    /// `shared` is the scan's own list of sessions it found with more than one live
    /// process (`DashboardSnapshot.sharedSessions`), taken before `running` leaves any
    /// out: one of those is never placed, even when `running` shows a single process.
    public static func process(for session: AgentSession, running: [RunningSession], shared: Set<String>) -> AgentProcess? {
        guard !shared.contains(where: { $0.isExactly(session.id) }) else { return nil }
        let linked = running.filter { $0.session.id.isExactly(session.id) }
        return linked.count == 1 ? linked[0].process : nil
    }

    /// Whether a run notice stays silent. The session's own window in front always
    /// quiets it. Its app in front quiets it only when the scan matched no window, as
    /// the app alone is then the best match there is; with a known window that is not
    /// in front, the person is looking at another tab or window and still hears it.
    public static func quietsSound(front: Front, windowKnown: Bool) -> Bool {
        switch front {
        case .window: true
        case .application: !windowKnown
        case .elsewhere, .unknown: false
        }
    }
}

/// The requests waiting for a person, each answered at most once and only while its
/// connection is still open. An answer must name the request, login and session it
/// is for, so a click can never land on a different prompt than the one on the card.
public actor ApprovalBroker {
    public enum Answer: Sendable, Equatable {
        case allowOnce
        case deny
        case alwaysAllow
        /// No decision: Claude Code asks in its own window.
        case answerInClaude
    }

    private var held: [String: (request: ApprovalRequest, reply: any ApprovalReplying, grant: AnsweringRecord.Entry?)] = [:]
    private var observer: (@Sendable ([ApprovalRequest]) -> Void)?

    public init() {}

    /// Called with the waiting requests, oldest first, whenever they change.
    public func observe(_ observer: @escaping @Sendable ([ApprovalRequest]) -> Void) {
        self.observer = observer
        observer(requests)
    }

    public var requests: [ApprovalRequest] {
        held.values.map(\.request).sorted { $0.receivedAt < $1.receivedAt || ($0.receivedAt == $1.receivedAt && $0.id < $1.id) }
    }

    /// Holds a request for the card, with the record entry it is held under
    /// (`ApprovalGate.grant`): the click and every release go by that very entry
    /// (`AnsweringRecord.stillGrants`), and one held with none is never answered once
    /// the record is asked. When it cannot be held (already over, the same id twice,
    /// more than `BridgeListener.maximumWaiting`) it is let go with no decision.
    @discardableResult
    public func hold(_ request: ApprovalRequest, reply: any ApprovalReplying, grant: AnsweringRecord.Entry? = nil) -> Bool {
        guard reply.isOpen, held[request.id] == nil, held.count < BridgeListener.maximumWaiting else {
            reply.send(.none, suggestion: nil)
            return false
        }
        held[request.id] = (request, reply, grant)
        let id = request.id
        reply.whenEnded { [weak self] in
            Task { await self?.ended(id) }
        }
        publish()
        return true
    }

    /// Sends one answer. False, and nothing sent, when the request is not waiting any
    /// more, when the login or session given is not the one it came from, or when the
    /// card did not offer that answer for it. `answering` is the logins answering is on
    /// for as they are at the click, and there is no answer without it: a request whose
    /// grant is no longer that very entry for that very folder
    /// (`AnsweringRecord.stillGrants`) is let go with no decision instead.
    @discardableResult
    public func answer(_ answer: Answer, id: String, home: String, sessionID: String, answering: Set<AnsweringRecord.Entry>) -> Bool {
        guard let entry = held[id], entry.request.home.isExactly(home), entry.request.sessionID.isExactly(sessionID), entry.reply.isOpen else { return false }
        guard Self.stillGranted(entry.grant, answering, home: entry.request.home) else {
            held[id] = nil
            publish()
            entry.reply.send(.none, suggestion: nil)
            return false
        }
        let decision: Bridge.Decision
        var suggestion: Int?
        switch answer {
        case .allowOnce:
            guard entry.request.canAllow else { return false }
            decision = .allow
        case .alwaysAllow:
            guard entry.request.canAlwaysAllow, let index = entry.request.suggestionIndex else { return false }
            decision = .always
            suggestion = index
        case .deny:
            decision = .deny
        case .answerInClaude:
            decision = .none
        }
        held[id] = nil
        publish()
        return entry.reply.send(decision, suggestion: suggestion)
    }

    /// Lets go of the requests that match with no decision, such as every request of
    /// a login whose answering was just turned off.
    public func release(where matches: @Sendable (ApprovalRequest) -> Bool = { _ in true }) {
        let gone = held.values.filter { matches($0.request) }
        guard !gone.isEmpty else { return }
        for entry in gone {
            held[entry.request.id] = nil
            entry.reply.send(.none, suggestion: nil)
        }
        publish()
    }

    /// Lets go, with no decision, of every request whose grant `answering` no longer
    /// holds, or that no longer leads to the folder it was granted for
    /// (`AnsweringRecord.stillGrants`): called whenever the logins answered for change,
    /// for any reason.
    public func release(keeping answering: Set<AnsweringRecord.Entry>) {
        let gone = held.values.filter { !Self.stillGranted($0.grant, answering, home: $0.request.home) }.map(\.request.id)
        release { gone.contains($0.id) }
    }

    private static func stillGranted(_ grant: AnsweringRecord.Entry?, _ answering: Set<AnsweringRecord.Entry>, home: String) -> Bool {
        grant.map { AnsweringRecord.stillGrants(answering, $0, home: home) } ?? false
    }

    private func ended(_ id: String) {
        guard held.removeValue(forKey: id) != nil else { return }
        publish()
    }

    private func publish() {
        observer?(requests)
    }
}
