import Foundation

/// Fold state for a Claude transcript. Claude writes no lifecycle events, so state
/// is reconstructed from evidence: open tool calls, background launches, queue
/// operations, and the stop reason of the newest assistant record.
public struct ClaudeTranscriptFolder: TranscriptFolder {
    let providerID: String
    let thresholds: StateThresholds
    let contextWindows: [String: Int]
    var cwd: String?
    var model: String?
    var lastActive: Date?
    var latestWorkflowState: SessionState?
    var explicitCompletion = false
    /// Token sum of the newest usage block, in file order. Nil when that block had
    /// no counters.
    var usedTokens: Double?
    var contextWindow: Double
    var source: SessionSource = .unknown
    var isSidechain = false
    var gitBranch: String?
    var latestQueueOperation: Date?
    var lastPrompt: Date?
    var lastReply: Date?
    var pendingTasks: [String: BackgroundWork] = [:]
    /// Tool calls issued with no result yet. Kept as a dictionary so a result
    /// simply removes its call, which is exact where matching on wording is not.
    var openCalls: [String: PendingCall] = [:]

    public init(providerID: String = "claude", thresholds: StateThresholds = StateThresholds(), contextWindows: [String: Int] = ModelContextWindows.defaults) {
        self.providerID = providerID
        self.thresholds = thresholds
        self.contextWindows = contextWindows
        contextWindow = Double(ModelContextWindows.fallback)
    }

    public mutating func ingest(line: String) {
        guard let root = JSON.object(line) else { return }
        // The first working directory the transcript names, not the latest. Claude
        // Code records the directory each record was written in, and a command that
        // changes directory changes every record after it, which would rename the
        // session after a subdirectory it happened to step into. The directory the
        // session started in is the one that names it and the one its process runs in.
        // A fork is the exception: it opens on the compaction it was cut from, which
        // may have been written in a subfolder. The scanner names a session by its
        // process's folder where it knows the process.
        cwd = cwd ?? JSON.string(root["cwd"])
        if source == .unknown, let entrypoint = JSON.string(root["entrypoint"]) {
            source = Self.source(forEntrypoint: entrypoint)
        }
        isSidechain = isSidechain || JSON.bool(root["isSidechain"])
        gitBranch = JSON.string(root["gitBranch"]) ?? gitBranch
        let type = JSON.string(root["type"])
        let timestamp = Date.parseAgentTimestamp(root["timestamp"])

        // Records are not strictly ordered in the file, so state always comes from
        // the newest record that carries one rather than the last one read. A
        // finishing record wins ties: compaction writes its boundary and its
        // summary on the same timestamp, and file order should not decide whether
        // the session then reads as busy.
        let starts = timestamp != nil && (lastActive == nil || timestamp! > lastActive!)
        let finishes = timestamp != nil && (lastActive == nil || timestamp! >= lastActive!)

        switch type {
        case "user":
            // Scanned before the ordering guard, because the launch and the
            // completion of background work are a pair and both must be seen.
            if let message = JSON.dictionary(root["message"]) {
                Self.trackBackgroundWork(in: message, pending: &pendingTasks)
                for id in Self.toolResultIDs(in: message) { openCalls.removeValue(forKey: id) }
                if let timestamp, Self.isTypedPrompt(root, message: message) { lastPrompt = max(lastPrompt ?? timestamp, timestamp) }
            }
            guard let timestamp, starts else { return }
            lastActive = timestamp
            // Several `user` records are not turns the user started, and reading
            // one as a prompt is what left a session pinned to "working" the
            // moment compaction finished.
            if Self.isSyntheticUserRecord(root) { return }
            latestWorkflowState = .working
            explicitCompletion = false

        case "system":
            guard let timestamp, finishes else { return }
            lastActive = timestamp
            // A compaction boundary is the end of the compaction run itself, which
            // can take minutes. Until it lands the session is genuinely busy.
            if JSON.string(root["subtype"]) == "compact_boundary" {
                latestWorkflowState = .idle
                explicitCompletion = true
            }

        case "assistant":
            guard let message = JSON.dictionary(root["message"]) else { return }
            // Also before the ordering guard: an issued call and its result are
            // a pair, and both halves must always be seen.
            if let timestamp {
                for call in Self.toolUses(in: message, at: timestamp) { openCalls[call.id] = call }
                // The harness writes errors and interruptions as `<synthetic>` replies.
                if JSON.string(message["model"]) != "<synthetic>" { lastReply = max(lastReply ?? timestamp, timestamp) }
            }
            model = JSON.string(message["model"]) ?? model
            if let usage = JSON.dictionary(message["usage"]) {
                let components = Self.contextTokenKeys.compactMap { JSON.number(usage[$0]) }
                usedTokens = components.isEmpty ? nil : components.reduce(0, +)
                contextWindow = Double(ModelContextWindows.window(for: model, table: contextWindows))
            }
            let stopReason = JSON.string(message["stop_reason"])
            let pending = stopReason == nil || stopReason == "tool_use"
            guard let timestamp, pending ? starts : finishes else { return }
            lastActive = timestamp
            // Only a pending tool call means more work is coming. Every other stop
            // reason - end_turn, stop_sequence, max_tokens, refusal - ends the turn.
            latestWorkflowState = pending ? .working : .idle
            explicitCompletion = !pending

        case "queue-operation":
            // The harness reports finished background work through its queue.
            // When the main loop is busy at that moment the notice is consumed
            // from the queue and never becomes a conversation record, so this is
            // the only place it appears: on a real session, 63 of 79 notices.
            let content = JSON.string(root["content"]) ?? ""
            let isNotice = content.contains("<task-notification>")
            if isNotice {
                for id in Self.tagValues(in: content, tag: "task-id") { pendingTasks.removeValue(forKey: id) }
            }
            // Only a prompt entering or leaving the queue is evidence of work in
            // flight. A notice can sit in the queue unread after the turn has ended,
            // and a removal is housekeeping, so neither may hold a session working.
            guard let timestamp, !isNotice, JSON.string(root["operation"]) != "remove" else { return }
            if latestQueueOperation == nil || timestamp > latestQueueOperation! {
                latestQueueOperation = timestamp
            }

        default:
            return
        }
    }

    /// A prompt or reply from the head of a long file is among the first, not the
    /// last; the newest may sit in the part that was skipped.
    public mutating func skipped() {
        lastPrompt = nil
        lastReply = nil
    }

    public func finalize(sessionID: String, now: Date) -> AgentSession? {
        var lastActive = lastActive
        var workflowState = latestWorkflowState
        var completion = explicitCompletion
        // Compaction writes nothing to the transcript while it runs: its own records
        // are flushed, and re-parented onto the compacted conversation, only once it
        // has finished, so the run itself is invisible. The queue log is the single
        // live trace, and a prompt queued with no conversation record after it is
        // work still in flight.
        if let latestQueueOperation, lastActive == nil || latestQueueOperation > lastActive! {
            lastActive = latestQueueOperation
            workflowState = .working
            completion = false
        }
        guard !isSidechain, let cwd, let lastActive else { return nil }
        var gauges: [UsageGauge] = []
        // A transcript can carry a usage block with every counter at zero; a
        // 0% context meter is noise, so leave the gauge off entirely.
        if let usedTokens, contextWindow > 0, usedTokens > 0 {
            // The window table is hand-kept. A model missing from it shows as
            // 200k, and the moment a session has used more than that the table
            // is provably wrong: nothing fits more than its window. Correct
            // upward rather than draw a meter past 100%.
            let window = usedTokens > 200_000 ? max(contextWindow, 1_000_000) : contextWindow
            gauges.append(UsageGauge(id: "context", label: "Context", percentage: usedTokens / window * 100, detail: "\(JSON.formatTokens(usedTokens)) / \(JSON.formatTokens(window))", isEstimated: true))
        }
        // This is the main loop's own verdict. Work it handed to the background
        // outlives the turn that started it, so what is still outstanding is listed
        // for the probe to check on disk rather than guessed at here.
        let state: SessionState = workflowState == .working && now.timeIntervalSince(lastActive) < thresholds.quietTurn ? .working : .idle
        var session = AgentSession(id: "\(providerID):\(sessionID)", providerID: providerID, cwd: cwd, lastActive: lastActive, state: state, model: model, branch: Self.branch(gitBranch), gauges: gauges, completionSignal: completion, source: source)
        session.staleAfter = lastActive.addingTimeInterval(thresholds.quietTurn)
        session.backgroundWork = pendingTasks.values.sorted { $0.id < $1.id }
        session.lastPrompt = lastPrompt
        session.lastReply = lastReply
        session.contextTokens = usedTokens.flatMap { $0 > 0 ? $0 : nil }
        // Only a scan window holds the whole file, so a call issued long before
        // the newest records may simply have had its result in the skipped
        // middle. Anything older than the horizon is that, not a blocked loop.
        let horizon = lastActive.addingTimeInterval(-thresholds.pendingCallHorizon)
        session.pendingCalls = openCalls.values
            .filter { $0.issuedAt >= horizon }
            .sorted { $0.issuedAt < $1.issuedAt }
        return session
    }

    /// `claude-vscode` and other IDE plugins are editor sessions; a bare `cli` is a
    /// terminal; `sdk-cli` and anything unrecognised is left as unknown.
    static func source(forEntrypoint entrypoint: String) -> SessionSource {
        let value = entrypoint.lowercased()
        if value.contains("vscode") || value.contains("jetbrains") || value.contains("cursor") || value.contains("ide") { return .editor }
        if value == "cli" { return .terminal }
        return .unknown
    }

    /// `HEAD` is what a detached checkout reports and names no branch, so it is
    /// dropped rather than shown as though it were one.
    static func branch(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != "HEAD" else { return nil }
        return value
    }

    /// The tool calls one assistant record issues.
    static func toolUses(in message: [String: Any], at issuedAt: Date) -> [PendingCall] {
        guard let parts = message["content"] as? [Any] else { return [] }
        return parts.compactMap { part in
            guard let block = JSON.dictionary(part), JSON.string(block["type"]) == "tool_use",
                  let id = JSON.string(block["id"]) else { return nil }
            return PendingCall(id: id, name: JSON.string(block["name"]), issuedAt: issuedAt)
        }
    }

    /// The calls one user record answers.
    static func toolResultIDs(in message: [String: Any]) -> [String] {
        guard let parts = message["content"] as? [Any] else { return [] }
        return parts.compactMap { part in
            guard let block = JSON.dictionary(part), JSON.string(block["type"]) == "tool_result" else { return nil }
            return JSON.string(block["tool_use_id"])
        }
    }

    private static let contextTokenKeys = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]

    /// Not every `user` record is a turn the user started. Compaction writes its
    /// summary, the caveat above it, and the command's own stdout as user records,
    /// all of them after it has already finished.
    private static func isSyntheticUserRecord(_ root: [String: Any]) -> Bool {
        if JSON.bool(root["isCompactSummary"]) || JSON.bool(root["isMeta"]) || JSON.bool(root["isVisibleInTranscriptOnly"]) {
            return true
        }
        guard let message = JSON.dictionary(root["message"]) else { return false }
        // A slash command's captured output is written back as a user record: it is
        // the command reporting, not the user typing.
        return userText(message).hasPrefix("<local-command-stdout>")
    }

    /// Text the person typed: not a tool result, which carries no text of its own,
    /// not a record the harness wrote, and not a finished-work notice it delivers.
    private static func isTypedPrompt(_ root: [String: Any], message: [String: Any]) -> Bool {
        let text = userText(message)
        return !text.isEmpty && !text.hasPrefix("<task-notification>") && !isSyntheticUserRecord(root)
    }

    /// Background work this session started and has not yet been told about.
    ///
    /// Both halves are matched on where they appear, not just on what they say. A
    /// launch is the opening sentence of the tool result that reports it, and a
    /// completion is a notice delivered as its own message. Matching the wording
    /// anywhere in any text made a session that merely reads a transcript, greps a
    /// log or prints a launch line look permanently busy on someone else's work.
    private static func trackBackgroundWork(in message: [String: Any], pending: inout [String: BackgroundWork]) {
        for text in contentTexts(message, toolResults: true) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(asyncAgentMarker) {
                for id in identifiers(in: trimmed, after: "agentId: ") {
                    pending[id] = BackgroundWork(id: id, kind: .agent, outputPath: nil)
                }
            }
            if trimmed.hasPrefix(backgroundCommandMarker) {
                let path = outputPath(in: trimmed)
                for id in identifiers(in: trimmed, after: backgroundCommandMarker) {
                    pending[id] = BackgroundWork(id: id, kind: .command, outputPath: path)
                }
            }
        }
        let narrative = contentTexts(message, toolResults: false).joined(separator: " ")
        guard narrative.contains("<task-notification>") else { return }
        for id in tagValues(in: narrative, tag: "task-id") { pending.removeValue(forKey: id) }
    }

    private static let asyncAgentMarker = "Async agent launched successfully"
    private static let backgroundCommandMarker = "Command running in background with ID: "
    private static let outputPathMarker = "Output is being written to: "

    /// The output file a command launch names, so its exit can be checked on disk.
    private static func outputPath(in text: String) -> String? {
        guard let marker = text.range(of: outputPathMarker) else { return nil }
        let rest = text[marker.upperBound...]
        let end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
        var path = String(rest[..<end])
        while path.hasSuffix(".") { path.removeLast() }
        return path.hasPrefix("/") ? path : nil
    }

    /// The text of a record's blocks, either the tool results or everything else.
    private static func contentTexts(_ message: [String: Any], toolResults: Bool) -> [String] {
        if let text = JSON.string(message["content"]) { return toolResults ? [] : [text] }
        guard let parts = message["content"] as? [Any] else { return [] }
        return parts.compactMap { part -> String? in
            guard let block = JSON.dictionary(part) else { return nil }
            let isToolResult = JSON.string(block["type"]) == "tool_result"
            guard isToolResult == toolResults else { return nil }
            if let text = JSON.string(block["text"]) { return text }
            guard let content = block["content"] else { return nil }
            if let text = JSON.string(content) { return text }
            guard let nested = content as? [Any] else { return nil }
            return nested.compactMap { JSON.string(JSON.dictionary($0)?["text"]) }.joined(separator: " ")
        }
    }

    private static func identifiers(in text: String, after marker: String) -> [String] {
        var found: [String] = []
        var searchRange = text.startIndex..<text.endIndex
        while let match = text.range(of: marker, range: searchRange) {
            var end = match.upperBound
            while end < text.endIndex, text[end].isLetter || text[end].isNumber || text[end] == "_" || text[end] == "-" {
                end = text.index(after: end)
            }
            let value = String(text[match.upperBound..<end])
            if value.count >= 6 { found.append(value) }
            searchRange = end..<text.endIndex
        }
        return found
    }

    static func tagValues(in text: String, tag: String) -> [String] {
        let open = "<\(tag)>", close = "</\(tag)>"
        var found: [String] = []
        var searchRange = text.startIndex..<text.endIndex
        while let start = text.range(of: open, range: searchRange),
              let end = text.range(of: close, range: start.upperBound..<text.endIndex) {
            found.append(String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            searchRange = end.upperBound..<text.endIndex
        }
        return found
    }

    private static func userText(_ message: [String: Any]) -> String {
        if let text = JSON.string(message["content"]) {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let parts = message["content"] as? [Any] else { return "" }
        return parts
            .compactMap { JSON.string(JSON.dictionary($0)?["text"]) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
