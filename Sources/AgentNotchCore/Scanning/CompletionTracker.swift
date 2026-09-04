import Foundation

public struct CompletionNotice: Identifiable, Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// A run ended on an explicit completion.
        case finished
        /// A run stopped to ask something of the user.
        case waiting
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

    private static func waitKey(_ session: AgentSession) -> String {
        "\(session.id):waiting:\(session.pendingCalls.last?.id ?? "call")"
    }

    public mutating func ingest(_ sessions: [AgentSession]) -> [CompletionNotice] {
        defer {
            previous = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            hasBaseline = true
        }
        guard hasBaseline else {
            announcedWaits = []
            return []
        }
        var notices: [CompletionNotice] = []
        var stillWaiting: Set<String> = []
        for session in sessions {
            guard let old = previous[session.id] else { continue }
            if session.state == .waiting {
                let key = Self.waitKey(session)
                stillWaiting.insert(key)
                // Waiting on one scan is not enough. A command whose shell has exited
                // but whose output has not landed reads as waiting for that one scan,
                // and a notice raised then is about work that never stopped. The same
                // call still waiting on the next scan is a real question.
                guard old.state == .waiting, Self.waitKey(old) == key, !announcedWaits.contains(key) else { continue }
                announcedWaits.insert(key)
                notices.append(CompletionNotice(id: key, kind: .waiting, session: session))
                continue
            }
            guard old.state != .idle,
                  session.state == .idle,
                  session.completionSignal,
                  session.lastActive >= old.lastActive else { continue }
            notices.append(CompletionNotice(id: "\(session.id):\(session.lastActive.timeIntervalSince1970)", kind: .finished, session: session))
        }
        announcedWaits.formIntersection(stillWaiting)
        return notices
    }
}
