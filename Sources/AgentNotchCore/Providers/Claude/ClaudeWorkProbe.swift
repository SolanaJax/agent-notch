import Foundation

/// Checks a Claude session's outstanding background work against the work itself.
///
/// A launch is easy to see in the transcript; its completion mostly is not. The
/// harness reports a finished task through its queue, and when the main loop is busy
/// at that moment the notice is consumed there and never becomes a record the parser
/// can pair with the launch. The work itself always leaves a trace: an agent writes
/// its own transcript beside the session's, record by record while it runs, and a
/// command writes its output file and closes it with an exit line.
public enum ClaudeWorkProbe {
    /// The harness's per-user temporary root, where command output files land.
    public static let temporaryRoot = URL(fileURLWithPath: "/tmp/claude-\(getuid())", isDirectory: true)

    public struct AgentStatus: Sendable, Hashable {
        public let lastActivity: Date
        /// The agent ended its turn. Only an explicit stop reason counts: measured on
        /// a real session, a text record with no stop reason was followed by a tool
        /// call 233 times out of 243, so on its own it says nothing about being done.
        public let finished: Bool
        /// A tool call the agent issued and has no result for. A subagent blocked on a
        /// permission prompt looks exactly like this: measured on a real session, a
        /// background agent's `Bash` call sat unanswered for 30 minutes while the
        /// prompt waited, and the session read as working the whole time.
        public let openCall: PendingCall?

        public init(lastActivity: Date, finished: Bool, openCall: PendingCall? = nil) {
            self.lastActivity = lastActivity
            self.finished = finished
            self.openCall = openCall
        }
    }

    /// Calls whose name means the agent is waiting on work, not on a person: another
    /// agent, a background task, a workflow, or a tool server. A permission prompt
    /// holds a Bash, Edit or Write call open; these are held open by the work itself.
    static let delegatingCalls: Set<String> = ["Agent", "Task", "TaskOutput", "Monitor", "Workflow", "SendMessage", "Skill"]

    static func isDelegating(_ name: String?) -> Bool {
        guard let name else { return false }
        return delegatingCalls.contains(name) || name.hasPrefix("mcp__")
    }

    /// Calls that run their work as a shell command, which the process table sees as
    /// a running shell under the session's process. That table reading is the only
    /// evidence that separates a long command from a permission prompt, so these
    /// calls are judged on the short threshold and everything else on the long one.
    static let shellCalls: Set<String> = ["Bash", "BashOutput", "KillShell", "KillBash"]

    /// Calls that are a question by definition: the loop is blocked on a person from
    /// the moment one is issued, so waiting for it is never a misreading.
    static let questionCalls: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    /// How long a call of this name may stay open before it counts as a question.
    /// A call the process table can watch, or one that is a question outright, is
    /// judged quickly. Everything else has nothing to contradict it, so it is given
    /// the time the longest honest run of its kind takes.
    static func attentionAfter(for name: String?, thresholds: StateThresholds) -> TimeInterval {
        guard let name, shellCalls.contains(name) || questionCalls.contains(name) else { return thresholds.attentionAfterQuiet }
        return thresholds.attentionAfter
    }

    /// An agent's transcript lives in the session's own directory, beside the
    /// session transcript, under `subagents`.
    public static func agentTranscript(for id: String, session transcript: URL) -> URL {
        subagentsDirectory(session: transcript).appending(path: "agent-\(id).jsonl")
    }

    public static func subagentsDirectory(session transcript: URL) -> URL {
        let sessionID = transcript.deletingPathExtension().lastPathComponent
        return transcript.deletingLastPathComponent()
            .appending(path: sessionID, directoryHint: .isDirectory)
            .appending(path: "subagents", directoryHint: .isDirectory)
    }

    /// Where a command's output lands when its launch message did not say: the
    /// harness's per-user temporary root, then the same project and session names
    /// the transcript uses.
    public static func commandOutput(for id: String, session transcript: URL, temporaryRoot: URL = temporaryRoot) -> URL {
        let sessionID = transcript.deletingPathExtension().lastPathComponent
        let project = transcript.deletingLastPathComponent().lastPathComponent
        return temporaryRoot
            .appending(path: project, directoryHint: .isDirectory)
            .appending(path: sessionID, directoryHint: .isDirectory)
            .appending(path: "tasks", directoryHint: .isDirectory)
            .appending(path: "\(id).output")
    }

    /// The subagent a blocked call is waiting on, found through the sidecar the
    /// harness writes beside every agent transcript. The sidecar records the
    /// `toolUseId` that spawned the agent, so a pending call is matched to its agent
    /// exactly. Measured coverage: 525 agent transcripts, 525 sidecars.
    public static func subagent(forCall id: String, session transcript: URL, issuedAt: Date) -> URL? {
        let directory = subagentsDirectory(session: transcript)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        // The sidecar is written as the agent spawns and rewritten when it ends, so
        // anything written before the call is not it. There is no upper bound: an
        // agent that ran for hours has a sidecar hours newer than its call.
        let earliest = issuedAt.addingTimeInterval(-sidecarWindow)
        for entry in entries where entry.lastPathComponent.hasSuffix(".meta.json") {
            guard let written = modificationDate(of: entry), written >= earliest,
                  let data = try? Data(contentsOf: entry),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  JSON.string(root["toolUseId"]) == id else { continue }
            let name = entry.lastPathComponent.replacingOccurrences(of: ".meta.json", with: ".jsonl")
            return directory.appending(path: name)
        }
        return nil
    }

    /// How far before its call a sidecar's write may sit and still be considered,
    /// allowing for clock and flush skew.
    private static let sidecarWindow: TimeInterval = 10 * 60

    /// The session as it stands once every outstanding item has been checked. Work
    /// that is verifiably still running keeps the session working and pushes its
    /// deadline out; anything else is dropped, including work with no trace on disk,
    /// because nothing that is running leaves none.
    public static func settle(_ session: AgentSession, transcript: URL, thresholds: StateThresholds = StateThresholds(), now: Date) -> AgentSession {
        guard !session.backgroundWork.isEmpty || !session.pendingCalls.isEmpty else { return session }
        var running: [BackgroundWork] = []
        var lastActive = session.lastActive
        var agentRunning = false
        var waiting = false
        var blocking: [PendingCall] = []
        // A subagent inside a call that nothing is answering is the same evidence as
        // the main loop inside one: past the attention threshold, a person is being
        // asked. A call that delegates to another agent is work, not a question.
        func noteOpenCall(_ status: AgentStatus) {
            guard let call = status.openCall, !isDelegating(call.name),
                  now.timeIntervalSince(call.issuedAt) >= attentionAfter(for: call.name, thresholds: thresholds),
                  now.timeIntervalSince(call.issuedAt) < thresholds.agentSilence else { return }
            waiting = true
            blocking.append(call)
        }
        for work in session.backgroundWork {
            switch work.kind {
            case .agent:
                guard let status = agentStatus(at: agentTranscript(for: work.id, session: transcript)),
                      now.timeIntervalSince(status.lastActivity) < thresholds.agentSilence else { continue }
                // An ended agent whose last record is older than the main loop's has
                // been read. One that is newer has not, and the notice that wakes the
                // main loop is seconds away, so the session is not finished yet.
                if status.finished, status.lastActivity <= session.lastActive { continue }
                running.append(work)
                agentRunning = true
                lastActive = max(lastActive, status.lastActivity)
                noteOpenCall(status)
            case .command:
                let output = work.outputPath.map { URL(fileURLWithPath: $0) } ?? commandOutput(for: work.id, session: transcript)
                guard commandFinished(at: output) == false,
                      now.timeIntervalSince(session.lastActive) < thresholds.commandHold else { continue }
                // The main loop kept writing long after this command last said
                // anything, so the command is not what the session is waiting on.
                if let written = modificationDate(of: output),
                   session.lastActive.timeIntervalSince(written) > thresholds.commandAbandoned { continue }
                running.append(work)
            }
        }
        // A call the main loop is still inside means the loop is not finished, so
        // this is judged before any verdict the transcript's last record implied.
        for call in session.pendingCalls {
            guard let agent = subagent(forCall: call.id, session: transcript, issuedAt: call.issuedAt) else {
                // No subagent behind it. The loop is blocked only if it has written
                // nothing since; otherwise the answer is simply outside the window.
                guard session.lastActive.timeIntervalSince(call.issuedAt) < thresholds.settledWindow else { continue }
                let open = now.timeIntervalSince(call.issuedAt)
                // Open longer than any measured run: lost, not blocked.
                guard open < thresholds.agentSilence else { continue }
                blocking.append(call)
                // A call that waits on work, not on a person, keeps the loop busy
                // without being a question. Only the other kind is.
                if open >= attentionAfter(for: call.name, thresholds: thresholds), !isDelegating(call.name) { waiting = true }
                continue
            }
            guard let status = agentStatus(at: agent), now.timeIntervalSince(status.lastActivity) < thresholds.agentSilence else { continue }
            blocking.append(call)
            agentRunning = true
            lastActive = max(lastActive, status.lastActivity)
            noteOpenCall(status)
        }

        var settled = session
        settled.lastActive = lastActive
        settled.state = waiting ? .waiting : (running.isEmpty && blocking.isEmpty ? session.state : .working)
        settled.completionSignal = running.isEmpty && blocking.isEmpty && session.completionSignal
        settled.backgroundWork = running
        settled.pendingCalls = blocking
        // A running agent writes steadily, so its silence limit applies from its own
        // last record. A command may write nothing at all, so it gets the long hold.
        guard !running.isEmpty || !blocking.isEmpty else { return settled }
        settled.staleAfter = lastActive.addingTimeInterval(agentRunning || !blocking.isEmpty ? thresholds.agentSilence : thresholds.commandHold)
        return settled
    }

    /// Nil when there is no transcript: an agent that was never started, or one whose
    /// session directory is gone.
    public static func agentStatus(at url: URL, tailBytes: Int = 16 * 1024) -> AgentStatus? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = UInt64(values.fileSize ?? 0)
        if size > UInt64(tailBytes) { try? handle.seek(toOffset: size - UInt64(tailBytes)) }
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        var lastActivity = modified
        var sawTimestamp = false
        var finished = false
        var sawConversation = false
        var answered = Set<String>()
        var openCall: PendingCall?
        for line in text.components(separatedBy: .newlines).reversed() where !line.isEmpty {
            // The first line of the slice can be a bisected record; it is skipped.
            guard let root = JSON.object(line) else { continue }
            if !sawTimestamp, let timestamp = Date.parseAgentTimestamp(root["timestamp"]) {
                lastActivity = timestamp
                sawTimestamp = true
            }
            // Only conversation records say whether the turn is over; attachments and
            // bookkeeping records are written around them.
            guard let type = JSON.string(root["type"]), type == "assistant" || type == "user",
                  let message = JSON.dictionary(root["message"]) else { continue }
            if !sawConversation {
                sawConversation = true
                let stop = JSON.string(message["stop_reason"])
                finished = type == "assistant" && stop != nil && stop != "tool_use"
                if finished { break }
            }
            // Walking backwards, results are seen before the calls they answer. The
            // newest assistant record that issued calls decides: any of its calls with
            // no result behind it is still open.
            if type == "user" {
                answered.formUnion(ClaudeTranscriptFolder.toolResultIDs(in: message))
                continue
            }
            guard let issuedAt = Date.parseAgentTimestamp(root["timestamp"]) else { break }
            let calls = ClaudeTranscriptFolder.toolUses(in: message, at: issuedAt)
            guard !calls.isEmpty else { continue }
            openCall = calls.first { !answered.contains($0.id) }
            break
        }
        return AgentStatus(lastActivity: lastActivity, finished: finished, openCall: openCall)
    }

    public static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Nil when there is no output file. The harness closes a finished command's file
    /// with a terminal line, so an open file with none is a command still running.
    /// A command the harness stops writes `[killed]` instead of an exit code.
    /// Measured across 248 real output files: 55 exit lines and 5 kills.
    public static func commandFinished(at url: URL) -> Bool? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 256
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let tail = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        return terminalMarkers.contains { tail.contains($0) }
    }

    private static let terminalMarkers = ["[exited with code", "[killed]"]
}
