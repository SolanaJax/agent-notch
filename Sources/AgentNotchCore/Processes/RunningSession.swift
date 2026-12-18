import Foundation

/// A session whose own agent process is running right now, linked through the
/// harness's record of it. Listed whether or not the session is a row on the card,
/// so a process the card has folded away can still be found and ended.
public struct RunningSession: Identifiable, Sendable, Hashable {
    public let session: AgentSession
    public let process: AgentProcess
    /// The name the harness shows for the conversation.
    public let title: String?

    public init(session: AgentSession, process: AgentProcess, title: String?) {
        self.session = session
        self.process = process
        self.title = title
    }

    /// The pid and its start time, so a pid handed on to a later process is a new id.
    public var id: String { "\(process.pid):\(process.startTime?.timeIntervalSince1970 ?? 0)" }
}
