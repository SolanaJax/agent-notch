import Foundation

public struct CompletionNotice: Identifiable, Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// A run ended on an explicit completion.
        case finished
        /// A run stopped to ask something of the user.
        case waiting
        /// A run ended on an explicit completion that reported an error.
        case failed
    }

    public let id: String
    public let kind: Kind
    public let session: AgentSession

    public init(id: String, kind: Kind, session: AgentSession) {
        self.id = id
        self.kind = kind
        self.session = session
    }
}

/// Emits only transitions observed after launch, so opening the app never surfaces
/// old completed work as a new notification.
public struct CompletionTracker: Sendable {
    private var previous: [String: AgentSession] = [:]
    private var hasBaseline = false
    /// Waiting notices already raised, keyed the same way the notice is. Cleared
    /// for a session as soon as it stops waiting, so a later wait notifies again.
    private var announcedWaits: Set<String> = []

    public init() {}

    /// A prompt the harness records is one question however its open calls shift
    /// meanwhile, as a subagent's do; one read from the transcript is its open call.
    private static func waitKey(_ session: AgentSession) -> String {
        session.attention != nil ? "\(session.id):waiting:prompt" : callKey(session)
    }

    private static func callKey(_ session: AgentSession) -> String {
        "\(session.id):waiting:\(session.pendingCalls.last?.id ?? "call")"
    }

    public mutating func ingest(_ sessions: [AgentSession]) -> [CompletionNotice] {
        defer {
            // Never trapping on a repeated id: the scanner keeps one per id, but a
            // repeat from anywhere must cost a notice at most, not the app.
            previous = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            hasBaseline = true
        }
        guard hasBaseline else {
            announcedWaits = []
            return []
        }
        var notices: [CompletionNotice] = []
        var stillWaiting: Set<String> = []
        for session in sessions {
            // A session first seen after launch can already be waiting: a prompt the
            // harness records is raised at once, so only the other checks need a
            // previous scan.
            let old = previous[session.id]
            if session.state == .waiting {
                let key = Self.waitKey(session)
                stillWaiting.insert(key)
                // The call a recorded prompt holds open is the same question: once the
                // prompt is answered, a slow tool still inside that call must not
                // read as a new one.
                if session.attention != nil {
                    stillWaiting.insert(Self.callKey(session))
                    announcedWaits.insert(Self.callKey(session))
                }
                // Waiting on one scan is not enough. A command whose shell has exited
                // but whose output has not landed reads as waiting for that one scan,
                // and a notice raised then is about work that never stopped. The same
                // call still waiting on the next scan is a real question. The harness
                // saying a prompt is open needs no second look.
                guard session.attention != nil || (old.map { $0.state == .waiting && Self.waitKey($0) == key } == true), !announcedWaits.contains(key) else { continue }
                announcedWaits.insert(key)
                notices.append(CompletionNotice(id: key, kind: .waiting, session: session))
                continue
            }
            guard let old, old.state != .idle,
                  session.state == .idle,
                  session.completionSignal,
                  session.lastActive >= old.lastActive else { continue }
            notices.append(CompletionNotice(id: "\(session.id):\(session.lastActive.timeIntervalSince1970)", kind: session.runFailed ? .failed : .finished, session: session))
        }
        announcedWaits.formIntersection(stillWaiting)
        return notices
    }
}
