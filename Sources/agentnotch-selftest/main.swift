import AgentNotchCore
import Darwin
import Foundation
import SQLite3

// Framework-free checks against the fixtures in Tests/Fixtures. Runs with the
// Command Line Tools alone: `swift run agentnotch-selftest Tests/Fixtures`.

guard CommandLine.arguments.count == 2 else {
    print("usage: agentnotch-selftest <fixtures-directory>")
    print("       agentnotch-selftest --inspect     print the live process table and scan")
    exit(2)
}

// A diagnostic for contributors: what the core sees on this machine right now,
// with the default settings. Nothing is written.
if CommandLine.arguments[1] == "--inspect" {
    let plugins = ProviderRegistry.builtIn
    let table = ProcessTable.read(plugins: plugins)
    print("Process table: \(table?.processes.count ?? -1) agent process(es)")
    for process in table?.processes ?? [] {
        print("  \(process.providerID) pid \(process.pid) ppid \(process.parentPID) cwd \(process.workingDirectory) tty \(process.tty ?? "-") account \(process.accountHome ?? "-") started \(process.startTime?.relativeAgentDescription ?? "-")\(process.isExecuting ? " [shell child]" : "")")
    }
    let scanner = SessionScanner(plugins: plugins)
    // Top-level code runs on the main actor, so the scan runs detached and the main
    // thread waits in the dispatch loop instead of blocking the actor it needs.
    Task.detached {
        let snapshot = await scanner.scan(.init(table: table))
        print("Accounts:")
        for account in snapshot.accounts { print("  \(account.providerID) \(account.name) \(account.home.path) cached gauges \(account.gauges.count) projects \(account.projectPaths.count)") }
        print("Sessions (newest first, up to 15):")
        for session in snapshot.sessions.prefix(15) {
            print("  \(session.providerID) \(session.source.rawValue) \(session.state.rawValue) \(session.workspaceName) account \(session.account ?? "-") pid \(session.processIdentifier.map(String.init) ?? "-") last \(session.lastActive.relativeAgentDescription)")
        }
        for plugin in plugins {
            let open = snapshot.openSessions(for: plugin.id)
            print("\(plugin.displayName) rows on the card: \(open.count) of \(snapshot.sessions(for: plugin.id).count) scanned")
            for session in open {
                print("  \(session.source.rawValue) \(session.state.rawValue) \(session.workspaceName) last \(session.lastActive.relativeAgentDescription)")
            }
        }
        exit(0)
    }
    dispatchMain()
}

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var failures: [String] = []
var checkCount = 0
let thresholds = StateThresholds()

@MainActor func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    checkCount += 1
    if !condition() { failures.append(message) }
}

@MainActor func lines(_ name: String) -> [String] {
    let providers = (try? FileManager.default.contentsOfDirectory(atPath: fixtures.path))?.sorted() ?? []
    for provider in providers {
        let url = fixtures.appending(path: provider).appending(path: "\(name).jsonl")
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
        }
    }
    failures.append("could not load fixture \(name).jsonl")
    return []
}

@MainActor func date(_ value: String) -> Date {
    guard let parsed = ISO8601DateFormatter().date(from: value) else {
        failures.append("could not parse test date \(value)")
        return .distantPast
    }
    return parsed
}

@MainActor func parseCodex(_ name: String, id: String = "c", now: Date = .now) -> AgentSession? {
    var folder = CodexTranscriptFolder()
    for line in lines(name) { folder.ingest(line: line) }
    return folder.finalize(sessionID: id, now: now)
}

@MainActor func parseClaude(_ name: String, id: String = "c", now: Date = .now) -> AgentSession? {
    var folder = ClaudeTranscriptFolder()
    for line in lines(name) { folder.ingest(line: line) }
    return folder.finalize(sessionID: id, now: now)
}

@MainActor func quotedDeadline(_ name: String) -> TimeInterval? {
    guard let s = parseClaude(name, now: date("2026-08-30T10:00:10Z")), let deadline = s.staleAfter else { return nil }
    return deadline.timeIntervalSince(s.lastActive)
}

@MainActor func relisted(_ session: AgentSession, _ work: [BackgroundWork], lastActive: Date? = nil) -> AgentSession {
    var copy = session
    copy.backgroundWork = work
    if let lastActive { copy.lastActive = lastActive }
    return copy
}

// MARK: Codex parser

let codex = parseCodex("codex", id: "codex-test", now: date("2026-08-30T10:07:00Z"))
expect(codex?.cwd == "/Users/test/work/acme", "Codex cwd")
expect(codex?.state == .working, "Codex working state")
expect(codex?.branch == "main", "Codex branch")
expect(codex?.source == .editor, "Codex extension session is an editor session")
expect(abs((codex?.gauges.first { $0.id == "context" }?.percentage ?? 0) - 23.22) < 0.02, "Codex current context")
expect(codex?.gauges.first { $0.id == "quota" }?.percentage == 42, "Codex payload-level quota")
expect(parseCodex("codex-cli")?.source == .terminal, "Codex CLI session is a terminal session")
expect(parseCodex("codex-exec")?.source == .unknown, "A headless codex exec run is not a terminal session")
expect(!ProviderSettings().sources.contains(.unknown), "Headless runs are off the card by default")
expect(parseCodex("codex-subagent") == nil, "Codex subagent exclusion")
let completedCodex = parseCodex("codex-complete", id: "completed", now: date("2026-08-30T10:05:00Z"))
expect(completedCodex?.state == .idle && completedCodex?.completionSignal == true, "Codex explicit completion signal")
if let codex {
    let usageWithoutOpenWindow = DashboardSnapshot(sessions: [], usageSource: [codex], scannedAt: date("2026-08-30T10:07:00Z"))
    expect(usageWithoutOpenWindow.activeSession(for: "codex") == nil, "No session without a live one")
    expect(usageWithoutOpenWindow.headlineGauge(for: "codex")?.percentage == 42, "Usage persists without a window match")
    var tracker = CompletionTracker()
    expect(tracker.ingest([codex]).isEmpty, "Completion tracker baseline")
    var finished = codex
    finished.lastActive = codex.lastActive.addingTimeInterval(1)
    finished.state = .idle
    finished.completionSignal = true
    expect(tracker.ingest([finished]).first?.session.id == codex.id, "Explicit completion notice")
    var staleTracker = CompletionTracker()
    _ = staleTracker.ingest([codex])
    var staleIdle = codex
    staleIdle.lastActive = codex.lastActive.addingTimeInterval(900)
    staleIdle.state = .idle
    staleIdle.completionSignal = false
    expect(staleTracker.ingest([staleIdle]).isEmpty, "Quiet session does not notify")
}

// MARK: Claude parser

let claude = parseClaude("claude", id: "claude-test", now: date("2026-08-30T10:02:00Z"))
expect(claude?.state == .idle, "Claude end-turn state")
expect(claude?.source == .editor, "Claude extension session is an editor session")
expect(abs((claude?.gauges.first?.percentage ?? 0) - 17) < 0.001, "Claude estimated context")
let workingClaude = parseClaude("claude-tool-use", now: date("2026-08-30T10:02:00Z"))
expect(workingClaude?.state == .working, "Claude tool-use state")
let cliClaude = parseClaude("claude-cli")
expect(cliClaude != nil && cliClaude?.source == .terminal, "Claude CLI session is a terminal session")

// Compaction can run for minutes. It must read as busy while it runs and clear
// the moment its boundary lands, not fifteen minutes later. Compaction writes
// nothing to the transcript while it runs; the queue log is the only live trace.
let compacting = parseClaude("claude-compacting", now: date("2026-08-30T10:02:00Z"))
expect(compacting?.state == .working, "Compaction in progress is working")
let stale = parseClaude("claude-compacting", now: date("2026-08-30T10:20:00Z"))
expect(stale?.state == .idle, "A queued prompt still times out")
let compacted = parseClaude("claude-compacted", now: date("2026-08-30T10:03:30Z"))
expect(compacted?.state == .idle, "Compaction boundary clears working")
expect(compacted?.completionSignal == true, "Compaction boundary is a completion")
let stdout = parseClaude("claude-command-stdout", now: date("2026-08-30T10:00:10Z"))
expect(stdout?.state == .idle, "Command stdout is not a new turn")
let handedOff = parseClaude("claude-background-agent", now: date("2026-08-30T10:05:00Z"))
expect(handedOff?.state == .idle && handedOff?.completionSignal == true, "Parser reports the main loop's own verdict")
expect(handedOff?.backgroundWork == [BackgroundWork(id: "a0c796495dbc5fc67", kind: .agent, outputPath: nil)], "A launched agent is listed as outstanding")
expect(quotedDeadline("claude-tool-use") == 15 * 60, "An ordinary turn keeps the short deadline")
let reported = parseClaude("claude-background-done", now: date("2026-08-30T10:05:00Z"))
expect(reported?.state == .idle, "A reported agent releases the session")
expect(reported?.completionSignal == true, "A reported agent is a completion")
expect(reported?.backgroundWork.isEmpty == true, "A reported agent is no longer outstanding")
let queued = parseClaude("claude-queued-notice", now: date("2026-08-30T10:05:00Z"))
expect(queued?.backgroundWork.isEmpty == true, "A notice consumed from the queue pairs the launch")
expect(queued?.state == .idle && queued?.completionSignal == true, "A queue-paired session is finished")
let command = parseClaude("claude-background-command", now: date("2026-08-30T10:00:30Z"))
expect(command?.backgroundWork == [BackgroundWork(id: "bdiltkug7", kind: .command, outputPath: "/tmp/agentnotch-test/tasks/bdiltkug7.output")], "A command launch keeps its output path")

// MARK: Claude work probe

let probeRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appending(path: "agentnotch-selftest-\(UUID().uuidString)", directoryHint: .isDirectory)
let transcript = probeRoot.appending(path: "-Users-test-work-acme", directoryHint: .isDirectory).appending(path: "c.jsonl")
let agentFile = ClaudeWorkProbe.agentTranscript(for: "a0c796495dbc5fc67", session: transcript)
expect(agentFile.path.hasSuffix("/-Users-test-work-acme/c/subagents/agent-a0c796495dbc5fc67.jsonl"), "Agent transcript path")
expect(ClaudeWorkProbe.commandOutput(for: "bdiltkug7", session: transcript, temporaryRoot: probeRoot).path.hasSuffix("/-Users-test-work-acme/c/tasks/bdiltkug7.output"), "Command output path")
@MainActor func stage(_ fixture: String?) {
    try? FileManager.default.removeItem(at: agentFile)
    guard let fixture else { return }
    try? FileManager.default.createDirectory(at: agentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
        try FileManager.default.copyItem(at: fixtures.appending(path: "claude").appending(path: "\(fixture).jsonl"), to: agentFile)
    } catch {
        failures.append("could not stage fixture \(fixture).jsonl: \(error)")
    }
}
if let handedOff {
    let settle = { (now: String) in ClaudeWorkProbe.settle(handedOff, transcript: transcript, now: date(now)) }
    stage(nil)
    let absent = settle("2026-08-30T10:05:00Z")
    expect(absent.state == .idle && absent.completionSignal && absent.backgroundWork.isEmpty, "No transcript on disk means no agent running")
    stage("agent-running")
    let running = settle("2026-08-30T10:05:00Z")
    expect(running.state == .working && !running.completionSignal, "A running agent keeps the session working")
    expect(running.lastActive == date("2026-08-30T10:02:01Z"), "A running agent's last record is the session's last activity")
    expect(running.staleAfter == date("2026-08-30T10:02:01Z").addingTimeInterval(thresholds.agentSilence), "A running agent's deadline follows its own record")
    expect(running.backgroundWork == handedOff.backgroundWork, "A running agent stays listed")
    expect(settle("2026-08-30T10:20:00Z").state == .working, "An agent quiet for a while is still running")
    expect(settle("2026-08-30T11:00:00Z").state == .idle, "An agent silent past the limit is gone")
    stage("agent-narrating")
    expect(settle("2026-08-30T10:05:00Z").state == .working, "A bare text record does not end an agent's turn")
    stage("agent-finished")
    expect(settle("2026-08-30T10:05:00Z").state == .working, "An ended agent the main loop has not read yet still holds the session")
    let answered = relisted(handedOff, handedOff.backgroundWork, lastActive: date("2026-08-30T10:04:00Z"))
    let consumed = ClaudeWorkProbe.settle(answered, transcript: transcript, now: date("2026-08-30T10:05:00Z"))
    expect(consumed.state == .idle && consumed.completionSignal && consumed.backgroundWork.isEmpty, "An ended agent the main loop has answered is finished")
    // A background agent blocked inside a call nothing answers is a person being
    // asked, the same as the main loop. Measured: a subagent's Bash call sat 30
    // minutes at a permission prompt while the session read as working.
    stage("agent-prompting")
    expect(settle("2026-08-30T10:02:30Z").state == .working, "A subagent's fresh open call is still work")
    let prompting = settle("2026-08-30T10:05:00Z")
    expect(prompting.state == .waiting && prompting.pendingCalls.map(\.id) == ["toolu_sub_b"], "A subagent's call open past a minute is waiting for you")
    expect(ClaudeWorkProbe.agentStatus(at: agentFile)?.openCall?.name == "Bash", "The open call is read from the agent transcript")
    stage("agent-delegating")
    expect(settle("2026-08-30T10:05:00Z").state == .working, "A subagent waiting on another agent is work, not a question")
}
if let command {
    let output = probeRoot.appending(path: "tasks", directoryHint: .isDirectory).appending(path: "bdiltkug7.output")
    try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    let open = relisted(command, [BackgroundWork(id: "bdiltkug7", kind: .command, outputPath: output.path)])
    let settle = { (now: String) in ClaudeWorkProbe.settle(open, transcript: transcript, now: date(now)) }
    expect(settle("2026-08-30T10:05:00Z").state == .idle, "No output file means no command running")
    try? "gates started\n".write(to: output, atomically: true, encoding: .utf8)
    let held = settle("2026-08-30T10:05:00Z")
    expect(held.state == .working && !held.completionSignal, "An open output file keeps the session working")
    expect(held.staleAfter == date("2026-08-30T11:00:20Z"), "A running command gets the long hold")
    expect(settle("2026-08-30T11:30:00Z").state == .idle, "The long hold still ends")
    try? "gates started\n\n[exited with code 0]\n".write(to: output, atomically: true, encoding: .utf8)
    let exited = settle("2026-08-30T10:05:00Z")
    expect(exited.state == .idle && exited.completionSignal && exited.backgroundWork.isEmpty, "An exit line ends the command")
    try? "gates started\n\n[killed]\n".write(to: output, atomically: true, encoding: .utf8)
    let killed = settle("2026-08-30T10:05:00Z")
    expect(killed.state == .idle && killed.backgroundWork.isEmpty, "A killed command ends the command")
    try? "gates started\n".write(to: output, atomically: true, encoding: .utf8)
    let abandonedSession = relisted(open, open.backgroundWork, lastActive: Date().addingTimeInterval(thresholds.commandAbandoned + 60))
    let abandoned = ClaudeWorkProbe.settle(abandonedSession, transcript: transcript, now: abandonedSession.lastActive)
    expect(abandoned.state == .idle && abandoned.backgroundWork.isEmpty, "An abandoned output file stops holding the session")
}
let blocked = parseClaude("claude-blocked-on-subagent", now: date("2026-08-30T10:00:30Z"))
expect(blocked?.pendingCalls.map(\.id) == ["toolu_sub01"], "An unanswered call is listed as open")
expect(blocked?.pendingCalls.first?.name == "Agent", "An open call keeps its tool name")
expect(blocked?.branch == "feature/x", "Claude sessions report their git branch")
let answeredCall = parseClaude("claude-blocked-answered", now: date("2026-08-30T10:00:30Z"))
expect(answeredCall?.pendingCalls.isEmpty == true, "An answered call is no longer open")
expect(answeredCall?.completionSignal == true, "An answered turn still completes")
if let blocked {
    let agentFile = probeRoot.appending(path: "-Users-test-work-acme", directoryHint: .isDirectory)
        .appending(path: "c", directoryHint: .isDirectory)
        .appending(path: "subagents", directoryHint: .isDirectory)
        .appending(path: "agent-sub01.jsonl")
    try? FileManager.default.createDirectory(at: agentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    let sidecar = agentFile.deletingLastPathComponent().appending(path: "agent-sub01.meta.json")
    try? Data(#"{"agentType":"general-purpose","description":"review","toolUseId":"toolu_sub01","spawnDepth":1}"#.utf8).write(to: sidecar)
    try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T10:00:05Z")], ofItemAtPath: sidecar.path)
    try? FileManager.default.copyItem(at: fixtures.appending(path: "claude").appending(path: "agent-running.jsonl"), to: agentFile)
    expect(ClaudeWorkProbe.subagent(forCall: "toolu_sub01", session: transcript, issuedAt: date("2026-08-30T10:00:05Z"))?.lastPathComponent == "agent-sub01.jsonl", "A pending call finds its agent through the sidecar")
    expect(ClaudeWorkProbe.subagent(forCall: "toolu_other", session: transcript, issuedAt: date("2026-08-30T10:00:05Z")) == nil, "A call with no agent behind it finds none")
    // The sidecar is rewritten when the agent ends. Measured: 7 of 93 agents that
    // ran past ten minutes had one dated hours after the call.
    try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T13:00:05Z")], ofItemAtPath: sidecar.path)
    expect(ClaudeWorkProbe.subagent(forCall: "toolu_sub01", session: transcript, issuedAt: date("2026-08-30T10:00:05Z")) != nil, "A sidecar rewritten hours after the call still matches")
    try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T09:00:05Z")], ofItemAtPath: sidecar.path)
    expect(ClaudeWorkProbe.subagent(forCall: "toolu_sub01", session: transcript, issuedAt: date("2026-08-30T10:00:05Z")) == nil, "A sidecar written an hour before the call is not it")
    try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T10:00:05Z")], ofItemAtPath: sidecar.path)
    let held = ClaudeWorkProbe.settle(blocked, transcript: transcript, now: date("2026-08-30T10:05:00Z"))
    expect(held.state == .working && !held.completionSignal, "A blocked call keeps the session working")
    let lost = ClaudeWorkProbe.settle(blocked, transcript: transcript, now: date("2026-08-30T12:00:00Z"))
    expect(lost.pendingCalls.isEmpty, "A call open past every measured run is dropped")
    // A call held open by work rather than by a person: waiting on a background
    // task, a workflow, or a tool server. Measured on real transcripts: TaskOutput
    // open past a minute 23 times, a tool server 15 times, none of them a question.
    var delegating = blocked
    let settleAt = { (now: String) in ClaudeWorkProbe.settle(delegating, transcript: transcript, now: date(now)) }
    delegating.pendingCalls = [PendingCall(id: "toolu_wait", name: "TaskOutput", issuedAt: date("2026-08-30T10:00:10Z"))]
    let waitedOn = settleAt("2026-08-30T10:05:00Z")
    expect(waitedOn.state == .working && waitedOn.pendingCalls.map(\.id) == ["toolu_wait"], "A call waiting on a background task is work, not a question")
    delegating.pendingCalls = [PendingCall(id: "toolu_mcp", name: "mcp__slack__slack_send_message", issuedAt: date("2026-08-30T10:00:10Z"))]
    expect(settleAt("2026-08-30T10:05:00Z").state == .working, "A tool server call open for minutes is work, not a question")
    delegating.pendingCalls = [PendingCall(id: "toolu_bash", name: "Bash", issuedAt: date("2026-08-30T10:00:10Z"))]
    expect(settleAt("2026-08-30T10:05:00Z").state == .waiting, "A shell call open for minutes with nothing behind it is a question")
    // A call the process table cannot watch has nothing to contradict it, so it is
    // given longer. Measured over a week: the longest such call that was not a
    // prompt took 136 seconds, and no editing call past three minutes was anything
    // but a prompt.
    expect(settleAt("2026-08-30T10:01:20Z").state == .waiting, "A shell call open past a minute is already a question")
    delegating.pendingCalls = [PendingCall(id: "toolu_read", name: "Read", issuedAt: date("2026-08-30T10:00:10Z"))]
    expect(settleAt("2026-08-30T10:01:20Z").state == .working, "A call the table cannot watch is still work after a minute")
    expect(settleAt("2026-08-30T10:04:00Z").state == .waiting, "The same call is a question once it passes three minutes")
    delegating.pendingCalls = [PendingCall(id: "toolu_ask", name: "AskUserQuestion", issuedAt: date("2026-08-30T10:00:10Z"))]
    expect(settleAt("2026-08-30T10:01:20Z").state == .waiting, "A call that is a question by name is not given the longer wait")
}

// A call with no agent behind it, open far longer than any tool takes to answer,
// is the loop stopped for a person.
let asking = parseClaude("claude-waiting-on-user", now: date("2026-08-30T10:00:30Z"))
if let asking {
    let settleAsk = { (now: String) in ClaudeWorkProbe.settle(asking, transcript: transcript, now: date(now)) }
    expect(settleAsk("2026-08-30T10:00:30Z").state == .working, "A fresh open call is still work")
    let waitingSession = settleAsk("2026-08-30T10:02:00Z")
    expect(waitingSession.state == .waiting && !waitingSession.completionSignal, "A call open past a minute is waiting for you")
    let lateAsk = parseClaude("claude-waiting-on-user", now: date("2026-08-30T11:00:00Z"))
    let lost = lateAsk.map { ClaudeWorkProbe.settle($0, transcript: transcript, now: date("2026-08-30T11:00:00Z")) }
    expect(lost?.state == .idle && lost?.pendingCalls.isEmpty == true, "A call open past every measured run is lost, not waiting")
    var attention = CompletionTracker()
    _ = attention.ingest([asking])
    // One scan is not enough. A command whose shell has exited but whose output has
    // not landed reads as waiting for exactly one scan, and a notice raised on that
    // scan is about work that never stopped.
    expect(attention.ingest([waitingSession]).isEmpty, "One scan in the waiting state raises no notice")
    expect(attention.ingest([waitingSession]).first?.kind == .waiting, "The same call still waiting on the next scan raises the notice")
    expect(attention.ingest([waitingSession]).isEmpty, "Staying in the waiting state raises no second notice")
    var moved = waitingSession
    moved.state = .working
    _ = attention.ingest([moved])
    expect(attention.ingest([waitingSession]).isEmpty, "A session that went back to work starts the count again")
    expect(attention.ingest([waitingSession]).first?.kind == .waiting, "A later wait on the same call notifies again")
    var answered = waitingSession
    answered.state = .idle
    answered.completionSignal = true
    answered.pendingCalls = []
    expect(attention.ingest([answered]).first?.kind == .finished, "Finishing after a wait is a completion")

    // MARK: Process table
    let blockedAsk = waitingSession
    func table(_ processes: [(cwd: String, executing: Bool)], providerID: String = "claude") -> ProcessTable {
        ProcessTable(processes: processes.enumerated().map { index, entry in
            AgentProcess(pid: pid_t(100 + index), parentPID: 1, providerID: providerID, executablePath: "/usr/local/bin/\(providerID)", workingDirectory: entry.cwd, tty: nil, accountHome: nil, isExecuting: entry.executing)
        })
    }
    let home = URL(fileURLWithPath: "/Users/test")
    expect(table([("/Users/test/work/acme", true)]).apply(to: blockedAsk, home: home).state == .working, "An open call with a shell child is a running command")
    expect(table([("/Users/test/work/acme", false)]).apply(to: blockedAsk, home: home).state == .waiting, "An open call with no shell child is waiting for you")
    expect(table([("/Users/test/work/acme", false)]).apply(to: blockedAsk, home: home).processIdentifier == 100, "The matching process is recorded on the session")
    expect(table([("/Users/test/work/acme", true)]).isExecuting(blockedAsk, home: home) == true, "A matched process running a shell reads as executing")
    expect(table([("/Users/test/work/acme", false)]).isExecuting(blockedAsk, home: home) == false, "A matched process with no shell reads as not executing")
    expect(table([("/Users/test/other", false)]).isExecuting(blockedAsk, home: home) == nil, "No matched process says nothing either way")
    let gone = table([("/Users/test/other", false)]).apply(to: blockedAsk, home: home)
    expect(gone.state == .idle && gone.pendingCalls.isEmpty && !gone.completionSignal, "A workspace with no agent process has nothing running")
    expect(table([]).apply(to: blockedAsk, home: home).state == .idle, "No agent process at all means nothing is running")
    // The Codex extension's server runs with `/` as its directory, so the table
    // cannot say which workspace it serves and must leave the session alone.
    expect(table([("/", false)]).apply(to: blockedAsk, home: home).state == .waiting, "An agent process with no workspace directory leaves the session as judged")
    expect(table([("/", false), ("/Users/test/other", false)]).apply(to: blockedAsk, home: home).state == .waiting, "One unlocated process is enough to withhold judgement")
    expect(table([("/Users/test/work/acme", false)], providerID: "codex").apply(to: blockedAsk, home: home).state == .idle, "Another provider's process does not keep this one alive")
}
expect(ProcessTable.isAlive("/Users/test/work/acme", in: ["/Users/test/work/acme/frontend"]), "A process below the workspace keeps it alive")
expect(ProcessTable.isAlive("/Users/test/work/acme/frontend", in: ["/Users/test/work/acme"]), "A process above the workspace keeps it alive")
expect(!ProcessTable.isAlive("/Users/test/work/acme", in: ["/Users/test/work/acme-two"]), "A sibling sharing a prefix does not")
// Live reads of this machine. Skipped under AGENTNOTCH_SELFTEST_NO_LIVE, for a
// sandboxed or scrubbed environment where they would say nothing useful.
if ProcessInfo.processInfo.environment["AGENTNOTCH_SELFTEST_NO_LIVE"] == nil {
    expect(ProcessTable.read(plugins: ProviderRegistry.builtIn) != nil, "The process table is readable")
    // The kernel keeps the environment a process was launched with, so a variable
    // present at launch is the one to check; `setenv` after launch is not visible.
    expect(ProcessInfoReader.environment(of: getpid())?["HOME"] == ProcessInfo.processInfo.environment["HOME"], "A process's launch environment is readable through sysctl")
    expect(ProcessInfoReader.arguments(of: getpid())?.first?.hasSuffix("agentnotch-selftest") == true, "A process's arguments are readable through sysctl")
    expect(ProcessInfoReader.ancestors(of: getpid()).first == getppid(), "Process ancestry starts at the parent")
}

let movedOn = parseClaude("claude-call-outside-window", now: date("2026-08-30T10:10:30Z"))
expect(movedOn?.pendingCalls.count == 1, "The parser still lists the unmatched call")
if let movedOn {
    let settledOn = ClaudeWorkProbe.settle(movedOn, transcript: transcript, now: date("2026-08-30T10:10:30Z"))
    expect(settledOn.state == .idle && settledOn.completionSignal && settledOn.pendingCalls.isEmpty, "A call the loop wrote past does not block it")
}
// Claude Code stamps every record with the directory it was written in, so a
// command that changes directory changes every record after it. The session is
// named after the directory it started in, which is also the one its process runs
// in; following the latest one renamed sessions after a subdirectory.
let movedDirectory = parseClaude("claude-changed-directory", now: date("2026-08-30T10:00:30Z"))
expect(movedDirectory?.workspaceName == "acme", "A session keeps the name of the directory it started in")
expect(movedDirectory?.standardizedCWD == "/Users/test/work/acme", "A command changing directory does not move the session")

let bigContext = parseClaude("claude-big-context", now: date("2026-08-30T10:00:30Z"))
expect(abs((bigContext?.contextGauge?.percentage ?? 0) - 25.01) < 0.05, "Usage past 200k corrects the window to 1M")
try? FileManager.default.removeItem(at: probeRoot)
let quoted = parseClaude("claude-quoted-launch", now: date("2026-08-30T10:00:30Z"))
expect(quoted?.state == .idle, "Quoted launch wording is not a launch")
expect(quoted?.completionSignal == true, "Quoted launch wording still completes")
let stopped = parseClaude("claude-stop-sequence", id: "s", now: date("2026-08-30T10:00:30Z"))
expect(stopped?.state == .idle, "stop_sequence ends the turn")

// MARK: Context window table

expect(ModelContextWindows.window(for: "claude-opus-5", table: ModelContextWindows.defaults) == 1_000_000, "Opus 5 has a 1M window")
expect(ModelContextWindows.window(for: "claude-opus-4-5", table: ModelContextWindows.defaults) == 200_000, "Opus 4.5 is not matched by opus-5")
expect(ModelContextWindows.window(for: "claude-haiku-4-5-20251001", table: ModelContextWindows.defaults) == 200_000, "Haiku stays at 200k")
expect(ModelContextWindows.window(for: "claude-sonnet-4[1m]", table: ModelContextWindows.defaults) == 1_000_000, "An explicit 1m tag wins")
expect(ModelContextWindows.window(for: "gpt-9", table: ["gpt-9": 400_000]) == 400_000, "A table override applies")

// MARK: Quota cache and live mapping

let quotaData = (try? Data(contentsOf: fixtures.appending(path: "claude").appending(path: "claude-quota-fresh.json"))) ?? Data()
expect(ClaudeQuotaCache.gauges(from: quotaData, now: date("2026-08-30T10:00:00Z")).first?.percentage == 31, "Claude fresh five-hour quota")
expect(ClaudeQuotaCache.gauges(from: quotaData, now: date("2026-08-30T12:00:01Z")).isEmpty, "Claude stale quota rejection")
let mismatch = Data(#"{"oauthAccount":{"accountUuid":"current"},"cachedUsageUtilization":{"fetchedAtMs":1788082200000,"accountUuid":"other","utilization":{"five_hour":{"utilization":50}}}}"#.utf8)
expect(ClaudeQuotaCache.gauges(from: mismatch, now: date("2026-08-30T10:00:00Z")).isEmpty, "Claude account mismatch rejection")
expect(ClaudeQuotaCache.gauges(from: Data("bad".utf8)).isEmpty, "Malformed Claude quota rejection")
let liveBody = try! JSONSerialization.jsonObject(with: Data(#"""
{"five_hour":{"utilization":42,"resets_at":"2030-01-01T00:00:00Z"},
 "seven_day":{"utilization":17,"resets_at":"2030-01-05T00:00:00Z"},
 "limits":[{"kind":"weekly_scoped","percent":8,"scope":{"model":{"display_name":"Fable"}}}]}
"""#.utf8)) as! [String: Any]
let liveGauges = ClaudeQuotaCache.gauges(fromUtilization: liveBody)
expect(liveGauges.count == 3, "Live Claude usage maps three windows")
expect(liveGauges.first?.percentage == 42, "Live five-hour percentage")
expect(liveGauges.last?.label == "Fable", "Model-scoped weekly limit label")
let collidingBody = try! JSONSerialization.jsonObject(with: Data(#"""
{"five_hour":{"utilization":12,"resets_at":"2030-01-01T00:00:00Z"},
 "seven_day":{"utilization":3,"resets_at":"2030-01-05T00:00:00Z"},
 "limits":[{"kind":"weekly_all","percent":3,"resets_at":"2030-01-05T00:00:00Z"},
           {"kind":"weekly_scoped","percent":3,"resets_at":"2030-01-05T00:00:00Z","scope":{"model":{"display_name":"Fable"}}}]}
"""#.utf8)) as! [String: Any]
let collidingGauges = ClaudeQuotaCache.gauges(fromUtilization: collidingBody)
expect(collidingGauges.count == 3, "A Fable meter equal to All Models is still shown")
expect(collidingGauges.contains { $0.label == "Fable" && $0.percentage == 3 }, "The equal-valued Fable meter keeps its own label")
expect(collidingGauges.filter { $0.label == "All Models" }.count == 1, "The all-models window is not duplicated")
let codexBody = Data(#"""
{"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000,"reset_after_seconds":3600},"secondary_window":null},
 "additional_rate_limits":[{"limit_name":"gpt_5_pro","rate_limit":{"primary_window":{"used_percent":0,"limit_window_seconds":604800}}}]}
"""#.utf8)
let codexGauges = CodexProvider.gauges(from: codexBody)
expect(codexGauges.count == 1 && codexGauges.first?.id == "quota", "A 5h window in the primary slot is the session window")
expect(!codexGauges.contains { $0.label.contains("gpt 5 pro") }, "An untouched model-scoped Codex limit is not shown")
let weeklyOnly = Data(#"{"rate_limit":{"primary_window":{"used_percent":9,"limit_window_seconds":604800}}}"#.utf8)
expect(CodexProvider.gauges(from: weeklyOnly).first?.id == "quota-weekly", "A weekly window in the primary slot is still weekly")

// MARK: Window matching

expect(WindowMatching.matchesWindowTitle("acme — Visual Studio Code", cwd: "/Users/test/work/acme"), "VS Code title match")
expect(!WindowMatching.matchesWindowTitle("different — Visual Studio Code", cwd: "/Users/test/work/acme"), "VS Code title mismatch")
let window = HostWindow(id: "test-window", applicationName: "Visual Studio Code", bundleIdentifier: "com.microsoft.VSCode", processIdentifier: 42, title: "unrelated file — Visual Studio Code", documentURL: "file:///Users/test/work/acme/Sources/main.swift")
expect(codex.map { WindowMatching.matches(window, session: $0) } ?? false, "Document-path window match")
expect(!WindowMatching.isWorkspacePath("/Users/test", home: URL(fileURLWithPath: "/Users/test")), "The home directory is not a workspace")
expect(WindowMatching.isWorkspacePath("/Users/test/work", home: URL(fileURLWithPath: "/Users/test")), "A project folder is a workspace")
expect(Date.parseAgentTimestamp("2026-08-29T17:37:18.333Z") != nil, "Fractional ISO timestamp")
expect(Date.parseAgentTimestamp("2026-08-29T17:37:18Z") != nil, "Plain ISO timestamp")
expect(Date.parseAgentTimestamp("2026-08-29T17:37:18.333222Z") != nil, "Microsecond timestamp")

// MARK: Known apps

let merged = KnownApps.merge(KnownApps.defaults, [KnownApp(bundleID: "com.apple.Terminal", name: "Terminal", kind: .terminal, strategy: .activateOnly), KnownApp(bundleID: "org.example.term", name: "Example", kind: .terminal, strategy: .tty)])
expect(merged.filter { $0.bundleID == "com.apple.Terminal" }.count == 1, "An override replaces the bundled entry")
expect(KnownApps.app(for: "com.apple.Terminal", in: merged)?.strategy == .activateOnly, "The override's strategy wins")
expect(KnownApps.app(for: "org.example.term", in: merged) != nil, "A new app is added")

// MARK: Credentials

let claudeCreds = Data(#"{"claudeAiOauth":{"accessToken":"tok","expiresAt":4102444800000}}"#.utf8)
expect(ClaudeProvider.parseCredentials(claudeCreds)?.value == "tok", "Claude credential parse")
expect(ClaudeProvider.parseCredentials(claudeCreds)?.isExpired == false, "Claude credential not expired")
let staleCreds = Data(#"{"claudeAiOauth":{"accessToken":"tok","expiresAt":1000}}"#.utf8)
expect(ClaudeProvider.parseCredentials(staleCreds)?.isExpired == true, "Claude credential expiry")
expect(ClaudeProvider.parseCredentials(Data(#"{"claudeAiOauth":{}}"#.utf8)) == nil, "Claude credential rejection")
let codexCreds = Data(#"{"tokens":{"access_token":"a.b.c","account_id":"acct"}}"#.utf8)
expect(CodexProvider.parseCredentials(codexCreds)?.accountID == "acct", "Codex credential parse")
expect(CodexProvider.parseCredentials(Data(#"{"OPENAI_API_KEY":"sk-x"}"#.utf8)) == nil, "Codex API-key-only rejection")
expect(ClaudeProvider.keychainService(for: URL(fileURLWithPath: "/Users/test/.claude")) == "Claude Code-credentials", "Default Claude home uses the bare keychain service")
expect(ClaudeProvider.keychainService(for: URL(fileURLWithPath: "/Users/test/.claude-personal")) == "Claude Code-credentials-b7eb89f8", "Named Claude home hashes its path into the keychain service")
expect(ClaudeProvider.keychainService(for: URL(fileURLWithPath: "/Users/test/.claude-work")) == "Claude Code-credentials-03abf0ee", "A second login resolves to its own keychain service")
let personalHome = URL(fileURLWithPath: "/Users/test/.claude-personal")
let workHome = URL(fileURLWithPath: "/Users/test/.claude-work")
expect(ClaudeProvider.cacheKeychainService(for: personalHome).hasPrefix("AgentNotch-credentials-"), "The app's token copy has its own service name")
expect(ClaudeProvider.cacheKeychainService(for: personalHome) != ClaudeProvider.cacheKeychainService(for: workHome), "Each login gets its own token copy")
expect(ClaudeProvider.cacheKeychainService(for: personalHome) != ClaudeProvider.keychainService(for: personalHome), "The copy never shares a service with Claude Code's own item")

// MARK: Claude accounts

let accountsRoot = FileManager.default.temporaryDirectory.appending(path: "agentnotch-accounts-\(UUID().uuidString)", directoryHint: .isDirectory)
let workDir = accountsRoot.appending(path: ".claude-work", directoryHint: .isDirectory)
let elsewhere = accountsRoot.appending(path: "elsewhere", directoryHint: .isDirectory).appending(path: "claude-alt", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
let nowMs = Int(Date().timeIntervalSince1970 * 1000)
try? Data("""
{"cachedUsageUtilization":{"fetchedAtMs":\(nowMs),"utilization":{"five_hour":{"utilization":2},"seven_day":{"utilization":12}}},
 "projects":{"/Users/test/work/acme":{}}}
""".utf8).write(to: workDir.appending(path: ".claude.json"))
try? Data(#"{"projects":{"/Users/test/alt":{}}}"#.utf8).write(to: elsewhere.appending(path: ".claude.json"))
let claudePlugin = ClaudeProvider()
let accounts = claudePlugin.accounts(context: ProviderContext(home: accountsRoot))
expect(accounts.count == 1, "Claude account discovery")
// The default home keeps its config beside itself, at ~/.claude.json, and a stub
// can sit inside it. The real file wins; a home with only transcripts still counts.
let defaultHome = accountsRoot.appending(path: ".claude", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: defaultHome.appending(path: "projects"), withIntermediateDirectories: true)
try? Data(#"{"firstStartTime":"x"}"#.utf8).write(to: defaultHome.appending(path: ".claude.json"))
try? Data(#"{"projects":{"/Users/test/real":{}}}"#.utf8).write(to: accountsRoot.appending(path: ".claude.json"))
expect(ClaudeProvider.configFile(for: defaultHome).path == accountsRoot.appending(path: ".claude.json").path, "The default home reads ~/.claude.json")
let withDefault = claudePlugin.accounts(context: ProviderContext(home: accountsRoot))
expect(withDefault.first { $0.name == "default" }?.projectPaths.contains("/Users/test/real") == true, "The default login's projects come from ~/.claude.json")
try? FileManager.default.removeItem(at: accountsRoot.appending(path: ".claude.json"))
try? FileManager.default.removeItem(at: defaultHome.appending(path: ".claude.json"))
expect(claudePlugin.accounts(context: ProviderContext(home: accountsRoot)).contains { $0.name == "default" }, "A home with transcripts but no config is still a login")
try? FileManager.default.removeItem(at: defaultHome)
expect(ClaudeProvider.configFile(for: workDir).path == workDir.appending(path: ".claude.json").path, "A named home reads its own .claude.json")
expect(accounts.first?.name == "work", "Claude account name from directory")
expect(accounts.first?.gauges.allSatisfy { $0.group == "work" } == true, "Account meters carry their login")
expect(accounts.first?.gauges.first?.id.hasSuffix("@work") == true, "Account meter ids are namespaced")
expect(accounts.first?.gauges.allSatisfy { $0.id.hasPrefix("quota") } == true, "Namespaced ids stay recognisable as quota")
expect(accounts.first?.projectPaths.contains("/Users/test/work/acme") == true, "Account project map")
var extraSettings = ProviderSettings()
extraSettings.extraHomes = [elsewhere.path]
extraSettings.accountNames = [workDir.standardizedFileURL.path: "Day job"]
let withExtra = claudePlugin.accounts(context: ProviderContext(settings: extraSettings, home: accountsRoot))
expect(withExtra.count == 2, "An extra home outside ~/.claude* is an account")
expect(withExtra.contains { $0.name == "claude-alt" }, "An extra home is named by its directory")
expect(withExtra.contains { $0.name == "Day job" }, "A settings name replaces the directory name")
extraSettings.hiddenAccounts = [workDir.standardizedFileURL.path]
expect(claudePlugin.accounts(context: ProviderContext(settings: extraSettings, home: accountsRoot)).count == 1, "A hidden account is left out")
if let claude, let owner = claudePlugin.attributeAccount(for: AgentSession(id: "x", providerID: "claude", cwd: "/Users/test/work/acme", lastActive: .now, state: .idle, model: nil, branch: nil, gauges: [], completionSignal: false), accounts: accounts) {
    expect(owner.name == "work", "A session is attributed through the account's project map")
    _ = claude
} else {
    failures.append("Project-map attribution found no owner")
}
try? FileManager.default.removeItem(at: accountsRoot)

// MARK: Settings

let decoded = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notch":{"placement":"right"},"providers":{"claude":{"sources":["terminal"]}}}"#.utf8))
expect(decoded?.notch.placement == .right, "A partial settings file decodes the keys it has")
expect(decoded?.notch.verticalPosition == 0.5, "Missing settings keys take their defaults")
expect(decoded?.provider("claude").sources == [.terminal], "Provider sources decode")
expect(decoded?.isEnabled(CodexProvider()) == true, "A provider absent from the file is enabled with defaults")
expect(decoded?.advanced.agentSilence == 45 * 60, "Thresholds default when absent")
expect(decoded?.advanced.openSessionHorizon == 8 * 60 * 60, "The open-session horizon defaults when absent")
let misspelt = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notch":{"placement":"ceiling","width":80},"providers":{"claude":{"sources":["editor","voice"]}}}"#.utf8))
expect(misspelt?.notch.placement == .left && misspelt?.notch.width == 80, "An unknown placement takes its default and keeps the keys beside it")
expect(misspelt?.provider("claude").sources == [.editor, .terminal], "An unknown source falls back to the default set, not to a rejected file")
let roundTrip = (try? JSONEncoder().encode(AppSettings())).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
expect(roundTrip == AppSettings(), "Default settings round-trip")
let storeDir = FileManager.default.temporaryDirectory.appending(path: "agentnotch-settings-\(UUID().uuidString)", directoryHint: .isDirectory)
let store = SettingsStore(directory: storeDir)
expect(store.load() == AppSettings(), "A missing settings file loads defaults")
var edited = AppSettings()
edited.notices.finishedSeconds = 9
try? store.save(edited)
expect(store.load().notices.finishedSeconds == 9, "Saved settings load back")
try? Data(#"{"gpt-9":400000}"#.utf8).write(to: store.modelWindowsURL)
expect(store.modelContextWindows(edited)["gpt-9"] == 400_000 && store.modelContextWindows(edited)["opus-5"] == 1_000_000, "The model override file merges over the defaults")
try? FileManager.default.removeItem(at: storeDir)

// MARK: Countdown formatting

expect(Date(timeIntervalSinceNow: 4 * 86_400 + 2 * 3_600).resetCountdown == "4d 2h", "Countdown days and hours")
expect(Date(timeIntervalSinceNow: 3 * 3_600 + 12 * 60).resetCountdown == "3h 12m", "Countdown hours and minutes")
expect(Date(timeIntervalSinceNow: 9 * 60).resetCountdown == "9m", "Countdown minutes")
expect(Date(timeIntervalSinceNow: -60).resetCountdown == "1m", "Countdown never goes negative")

// MARK: Incremental folding and readers

let claudeLines = lines("claude")
if claudeLines.count >= 2, let claude {
    var folded = ClaudeTranscriptFolder()
    for line in claudeLines.prefix(1) { folded.ingest(line: line) }
    for line in claudeLines.dropFirst(1) { folded.ingest(line: line) }
    expect(folded.finalize(sessionID: "claude-test", now: date("2026-08-30T10:02:00Z")) == claude, "Split Claude fold equals full parse")
}
if let command {
    var fold = ClaudeTranscriptFolder()
    for line in lines("claude-background-command") { fold.ingest(line: line) }
    expect(fold.finalize(sessionID: "c", now: date("2026-08-30T10:00:30Z")) == command, "Background-work fold equals full parse")
}
if let codex {
    let codexLines = lines("codex")
    var fold = CodexTranscriptFolder()
    for line in codexLines.prefix(1) { fold.ingest(line: line) }
    for line in codexLines.dropFirst(1) { fold.ingest(line: line) }
    expect(fold.finalize(sessionID: "codex-test", now: date("2026-08-30T10:07:00Z")) == codex, "Split Codex fold equals full parse")
}
let readerFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-reader-\(UUID().uuidString).jsonl")
let firstBatch = "{\"a\":1}\n{\"b\":2}\n"
try? firstBatch.write(to: readerFile, atomically: true, encoding: .utf8)
let windowRead = SessionScanner.readWindow(readerFile, size: UInt64(firstBatch.utf8.count))
expect(windowRead.lines == ["{\"a\":1}", "{\"b\":2}"], "Window read returns whole lines")
expect(windowRead.consumedThrough == UInt64(firstBatch.utf8.count), "A newline-terminated file is fully consumed")
let torn = firstBatch + "{\"c\":"
try? torn.write(to: readerFile, atomically: true, encoding: .utf8)
let tornRead = SessionScanner.readWindow(readerFile, size: UInt64(torn.utf8.count))
expect(tornRead.consumedThrough == UInt64(firstBatch.utf8.count), "A torn trailing line is left for the next read")
let grown = torn + "3}\n{\"d\":4}\n"
try? grown.write(to: readerFile, atomically: true, encoding: .utf8)
let appended = SessionScanner.readAppended(readerFile, from: tornRead.consumedThrough, size: UInt64(grown.utf8.count))
expect(appended.lines == ["{\"c\":3}", "{\"d\":4}"], "Appended read resumes at the torn line")
expect(appended.consumedThrough == UInt64(grown.utf8.count), "Appended read consumes to the end")
try? FileManager.default.removeItem(at: readerFile)

// MARK: Snapshot equivalence and rows

if let codex {
    let a = DashboardSnapshot(sessions: [codex], scannedAt: date("2026-08-30T10:07:00Z"))
    let b = DashboardSnapshot(sessions: [codex], scannedAt: date("2026-08-30T10:07:20Z"))
    expect(a.isEquivalent(to: b), "Equivalence ignores the scan clock")
    var moved = codex
    moved.state = .idle
    let c = DashboardSnapshot(sessions: [moved], scannedAt: date("2026-08-30T10:07:20Z"))
    expect(!a.isEquivalent(to: c), "A state change is a real change")
    var terminalTwin = codex
    terminalTwin.source = .terminal
    let twoRows = DashboardSnapshot(sessions: [codex, terminalTwin], scannedAt: .now)
    expect(twoRows.openSessions(for: "codex").count == 2, "An editor session and a terminal session in one folder are two rows")
    var editorTwin = codex
    editorTwin.lastActive = codex.lastActive.addingTimeInterval(-60)
    let oneRow = DashboardSnapshot(sessions: [codex, editorTwin], scannedAt: .now)
    expect(oneRow.openSessions(for: "codex").count == 1, "Two transcripts of one workspace and source are one row")
    var abandoned = codex
    abandoned.state = .idle
    abandoned.lastActive = codex.lastActive.addingTimeInterval(-9 * 60 * 60)
    let aged = DashboardSnapshot(sessions: [abandoned], scannedAt: codex.lastActive)
    expect(aged.openSessions(for: "codex", now: codex.lastActive).isEmpty, "An idle session silent past the horizon leaves the card")
    var asking = abandoned
    asking.state = .waiting
    let held = DashboardSnapshot(sessions: [asking], scannedAt: codex.lastActive)
    expect(held.openSessions(for: "codex", now: codex.lastActive).count == 1, "A session waiting for the user is listed however old it is")
    let recent = DashboardSnapshot(sessions: [abandoned], scannedAt: codex.lastActive, openSessionHorizon: 10 * 60 * 60)
    expect(recent.openSessions(for: "codex", now: codex.lastActive).count == 1, "A longer horizon keeps the same idle session")
}

// MARK: Registry

// The settings window talks to providers through the existential. A method that
// lived only in a protocol extension dispatched to the nil default there and hid
// the "New login" button, so this is checked through `any ProviderPlugin`.
let erased: any ProviderPlugin = ClaudeProvider()
expect(erased.newAccountHome(named: "Work Stuff", home: URL(fileURLWithPath: "/Users/test"))?.path == "/Users/test/.claude-work-stuff", "A new Claude login home is reachable through the protocol")
expect(erased.newAccountGuide(name: "work", accountHome: URL(fileURLWithPath: "/Users/test/.claude-work"))?.steps.isEmpty == false, "The Claude login guide is reachable through the protocol")
expect((CodexProvider() as any ProviderPlugin).newAccountHome(named: "x", home: URL(fileURLWithPath: "/Users/test")) == nil, "Codex has one account per machine")
if let codex {
    var first = codex
    first.gauges = [UsageGauge(id: "quota", label: "Quota", percentage: 20, detail: "").grouped(as: "a")]
    var second = codex
    second.gauges = [UsageGauge(id: "quota", label: "Quota", percentage: 70, detail: "").grouped(as: "b")]
    var third = codex
    third.gauges = [UsageGauge(id: "quota", label: "Quota", percentage: 90, detail: "").grouped(as: "c")]
    let two = DashboardSnapshot(sessions: [first, second], scannedAt: .now)
    expect(two.headlineSegments(for: "codex").count == 2, "Two logins split the ring")
    let three = DashboardSnapshot(sessions: [first, second, third], scannedAt: .now)
    expect(three.headlineSegments(for: "codex").isEmpty, "Three logins do not split the ring")
    expect(three.headlineGauge(for: "codex")?.percentage == 90, "Three logins show the busiest session window")
}

expect(ProviderRegistry.builtIn.map(\.id) == ["codex", "claude", "cursor"], "Built-in providers are registered in notch order")
var disabled = AppSettings()
disabled.update("codex") { $0.enabled = false }
expect(!ProviderRegistry.enabled(disabled).contains { $0.id == "codex" } && ProviderRegistry.enabled(disabled).contains { $0.id == "claude" }, "A disabled provider is left out")

// MARK: Tracking by default

// A provider nobody has installed must not put an empty ring on the notch; an
// explicit choice in Settings wins either way. Only asserted where Cursor is
// genuinely absent, so the check means the same on every machine.
let emptyHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-home-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
if !FileManager.default.fileExists(atPath: "/Applications/Cursor.app") {
    expect(!AppSettings().isEnabled(CursorProvider(), home: emptyHome), "A provider whose tool is not installed is off by default")
    expect(ProviderRegistry.enabled(AppSettings(), home: emptyHome).map(\.id) == ["codex", "claude"], "An uninstalled provider puts no ring on the notch")
}
var optedIn = AppSettings()
optedIn.update("cursor") { $0.enabled = true }
expect(ProviderRegistry.enabled(optedIn, home: emptyHome).map(\.id) == ["codex", "claude", "cursor"], "An explicit choice tracks a provider whatever is installed")
expect(AppSettings().isEnabled(ClaudeProvider(), home: emptyHome) && AppSettings().isEnabled(CodexProvider(), home: emptyHome), "Claude and Codex are tracked by default")
let optedOut = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"providers":{"claude":{"enabled":false}}}"#.utf8))
expect(optedOut?.isEnabled(ClaudeProvider(), home: emptyHome) == false, "An explicit off is honoured")
let undecided = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"providers":{"cursor":{"sources":["editor"]}}}"#.utf8))
expect(undecided?.provider("cursor").enabled == nil, "Other settings for a provider leave the tracking choice unmade")
expect(NotchPlacement.top.isEdge && NotchPlacement.top.isHorizontal && !NotchPlacement.left.isHorizontal && !NotchPlacement.menuBar.isEdge, "Placements know their axis")
expect((try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notch":{"placement":"top"}}"#.utf8)))?.notch.placement == .top, "The top edge decodes")
try? FileManager.default.removeItem(at: emptyHome)

// MARK: Session registry and process identity

// Claude Code's `<home>/sessions/<pid>.json` links a transcript to its process. The
// link is trusted only while the kernel's start time for that pid agrees with the
// record, because the file outlives the process and the pid is handed on.
let registryRecord = Data(#"{"pid":58771,"sessionId":"sess-1","cwd":"/Users/test/work/acme","startedAt":1788626844412,"procStart":"Sat Sep  5 16:47:23 2026","entrypoint":"claude-vscode","kind":"interactive","peerFeatures":["notify_idle"]}"#.utf8)
let registryLink = ClaudeProvider.sessionProcess(from: registryRecord)
expect(registryLink?.sessionID == "sess-1" && registryLink?.process.pid == 58771, "A registry record names its session and process")
expect(registryLink?.process.startedAt == Date(timeIntervalSince1970: 1788626844.412), "A registry record's start is read as epoch milliseconds")
expect(ClaudeProvider.sessionProcess(from: Data(#"{"peerToken":"x","pidDomain":"darwin","procStart":"Sat Sep  5 16:47:23 2026"}"#.utf8)) == nil, "A registry key file is not a session record")
@MainActor func agentProcess(pid: Int32, startedAt: Date?) -> AgentProcess {
    AgentProcess(pid: pid, parentPID: 1, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: "/Users/test/work/acme", tty: nil, accountHome: nil, isExecuting: false, startTime: startedAt)
}
let registered = SessionProcess(pid: 58771, startedAt: date("2026-09-05T16:47:24Z"))
expect(SessionScanner.isSameProcess(registered, agentProcess(pid: 58771, startedAt: date("2026-09-05T16:47:23Z"))), "A process started a second before its session registered is the session's")
expect(!SessionScanner.isSameProcess(registered, agentProcess(pid: 58771, startedAt: date("2026-09-05T18:00:00Z"))), "A process started long after the record inherited the pid and is not the session's")
expect(SessionScanner.isSameProcess(registered, agentProcess(pid: 58771, startedAt: nil)), "With no start time to compare the pid is trusted")
expect(SessionScanner.isSameProcess(SessionProcess(pid: 58771), agentProcess(pid: 58771, startedAt: date("2026-09-05T18:00:00Z"))), "A record with no start time trusts the pid")
if let codex {
    var first = codex
    first.processIdentifier = 100
    var second = codex
    second.processIdentifier = 200
    second.lastActive = codex.lastActive.addingTimeInterval(-30)
    expect(DashboardSnapshot(sessions: [first, second], scannedAt: .now).openSessions(for: "codex").count == 2, "Two processes in one folder are two rows")
    var exited = codex
    exited.lastActive = codex.lastActive.addingTimeInterval(-60)
    let rows = DashboardSnapshot(sessions: [first, exited], scannedAt: .now).openSessions(for: "codex")
    expect(rows.count == 1 && rows.first?.processIdentifier == 100, "A transcript with no process is not listed beside a live one in its folder")
}

// MARK: Codex thread index

// The index names the rollouts worth reading: a person's own threads, newest first,
// with archived threads and subagents left out before a byte of them is read. A
// thread the index has not recorded yet is still found in today's folder.
let codexHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-codex-\(UUID().uuidString)", directoryHint: .isDirectory)
let codexPlugin = CodexProvider()
let codexAccount = ProviderAccount(providerID: "codex", id: codexHome.path, name: "default", home: codexHome)
let codexDay = date("2026-09-05T12:00:00Z")
let codexDayParts = Calendar.current.dateComponents([.year, .month, .day], from: codexDay)
let codexDayFolder = codexHome.appending(path: String(format: "sessions/%04d/%02d/%02d", codexDayParts.year ?? 0, codexDayParts.month ?? 0, codexDayParts.day ?? 0), directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: codexDayFolder, withIntermediateDirectories: true)
expect(codexPlugin.transcriptCandidates(for: codexAccount, context: ProviderContext(now: codexDay)) == nil, "Without an index the scanner walks the tree")
@MainActor func rollout(_ name: String) -> URL {
    let url = codexDayFolder.appending(path: "\(name).jsonl")
    try? "{}\n".write(to: url, atomically: true, encoding: .utf8)
    return url.standardizedFileURL
}
let userRollout = rollout("rollout-user")
let archivedRollout = rollout("rollout-archived")
let agentRollout = rollout("rollout-subagent")
let freshRollout = rollout("rollout-fresh")
try? Data("stale".utf8).write(to: codexHome.appending(path: "state_4.sqlite"))
expect(CodexProvider.indexFile(in: codexHome)?.lastPathComponent == "state_4.sqlite", "The index file is found by name")
var indexDB: OpaquePointer?
if sqlite3_open(codexHome.appending(path: "state_5.sqlite").path, &indexDB) == SQLITE_OK {
    let schema = """
    create table threads (id text primary key, rollout_path text not null, updated_at_ms integer, archived integer not null default 0, thread_source text);
    insert into threads values ('a', '\(userRollout.path)', 3, 0, 'user');
    insert into threads values ('b', '\(archivedRollout.path)', 2, 1, 'user');
    insert into threads values ('c', '\(agentRollout.path)', 1, 0, 'subagent');
    """
    expect(sqlite3_exec(indexDB, schema, nil, nil, nil) == SQLITE_OK, "The test index is written")
}
sqlite3_close(indexDB)
expect(CodexProvider.indexFile(in: codexHome)?.lastPathComponent == "state_5.sqlite", "The newest schema version of the index wins")
expect(SQLiteReader.rows(in: codexHome.appending(path: "state_5.sqlite"), sql: "select count(*) as n from threads")?.first?["n"] == "3", "The reader answers a query against the index")
expect(SQLiteReader.rows(in: codexHome.appending(path: "state_5.sqlite"), sql: "select id from threads where thread_source = ?", parameters: ["subagent"])?.first?["id"] == "c", "The reader binds parameters")
expect(SQLiteReader.rows(in: codexHome.appending(path: "missing.sqlite"), sql: "select 1") == nil, "A missing database is nil, not empty")
let listed = codexPlugin.transcriptCandidates(for: codexAccount, context: ProviderContext(now: codexDay))
expect(listed?.contains(userRollout) == true, "A person's thread is listed from the index")
expect(listed?.contains(archivedRollout) == false, "An archived thread is left out, though its file was written today")
expect(listed?.contains(agentRollout) == false, "A subagent's thread is left out")
expect(listed?.contains(freshRollout) == true, "A rollout written today that the index has not recorded yet is still read")
expect(listed?.count == 2, "Nothing else is listed")
try? FileManager.default.removeItem(at: codexHome)

// MARK: Cursor

// Cursor keeps a row per composer in the editor's own store, with a flag while a run
// is in flight and another while it is blocked on the person. Fixtures carry the
// shapes recorded from a real store, paths replaced.
let cursorFixtures = fixtures.appending(path: "cursor")
@MainActor func composer(_ name: String) -> [String: Any] {
    guard let data = try? Data(contentsOf: cursorFixtures.appending(path: "\(name).json")),
          let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        failures.append("could not load fixture \(name).json")
        return [:]
    }
    return header
}
let cursorNow = date("2026-09-05T12:00:00Z")
let noFolder: (String) -> String? = { _ in nil }
let runningComposer = CursorProvider.session(composerID: "run1", header: composer("composer-running"), workspaceID: "ws1", createdAt: nil, lastUpdatedAt: nil, workspaceFolder: noFolder, thresholds: thresholds, now: cursorNow)
expect(runningComposer?.state == .working && runningComposer?.completionSignal == false, "A composer with a run in flight is working")
expect(runningComposer?.cwd == "/Users/test/work/acme", "A composer is named by its workspace's folder")
expect(runningComposer?.source == .editor && runningComposer?.id == "cursor:run1", "A composer is an editor session with a namespaced id")
expect(runningComposer?.lastActive == date("2026-09-05T11:58:00Z"), "A running composer's last activity is when its run started")
expect(runningComposer?.staleAfter == date("2026-09-05T11:58:00Z").addingTimeInterval(thresholds.agentSilence), "A run is trusted past the quiet turn and capped by the silence limit")
let blockedComposer = CursorProvider.session(composerID: "b", header: composer("composer-blocked"), workspaceID: "ws1", createdAt: nil, lastUpdatedAt: nil, workspaceFolder: noFolder, thresholds: thresholds, now: cursorNow)
expect(blockedComposer?.state == .waiting, "A composer with a blocking action is waiting for you")
let idleComposer = CursorProvider.session(composerID: "i", header: composer("composer-idle"), workspaceID: "ws1", createdAt: nil, lastUpdatedAt: date("2026-09-05T11:00:00Z"), workspaceFolder: noFolder, thresholds: thresholds, now: cursorNow)
expect(idleComposer?.state == .idle && idleComposer?.completionSignal == true, "A finished composer is idle with a completion")
expect(idleComposer?.lastActive == date("2026-09-05T11:00:00Z"), "An idle composer's last activity is the row's update time")
expect(CursorProvider.session(composerID: "d", header: composer("composer-draft"), workspaceID: "ws1", createdAt: nil, lastUpdatedAt: nil, workspaceFolder: noFolder, thresholds: thresholds, now: cursorNow) == nil, "A draft nobody sent is not a session")
expect(CursorProvider.session(composerID: "e", header: composer("composer-empty-window"), workspaceID: "empty-window", createdAt: nil, lastUpdatedAt: nil, workspaceFolder: noFolder, thresholds: thresholds, now: cursorNow) == nil, "A chat in a window with no folder is not a session")
let mappedComposer = CursorProvider.session(composerID: "r", header: composer("composer-empty-window"), workspaceID: "1011463e", createdAt: nil, lastUpdatedAt: nil, workspaceFolder: { $0 == "1011463e" ? "/Users/test/work/mapped" : nil }, thresholds: thresholds, now: cursorNow)
expect(mappedComposer?.cwd == "/Users/test/work/mapped", "A composer with no path in its header is named through its workspace's folder file")
let cursorStorage = FileManager.default.temporaryDirectory.appending(path: "agentnotch-cursor-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: cursorStorage.appending(path: "abc"), withIntermediateDirectories: true)
try? Data(#"{"folder":"file:///Users/test/work/acme"}"#.utf8).write(to: cursorStorage.appending(path: "abc/workspace.json"))
expect(CursorProvider.workspaceFolder(id: "abc", storage: cursorStorage) == "/Users/test/work/acme", "A workspace's folder file names its directory")
expect(CursorProvider.workspaceFolder(id: "missing", storage: cursorStorage) == nil, "A workspace with no folder file has no directory")
try? FileManager.default.removeItem(at: cursorStorage)
let cursorUsage = (try? Data(contentsOf: cursorFixtures.appending(path: "usage-summary.json"))) ?? Data()
let cursorGauges = CursorProvider.gauges(from: cursorUsage)
expect(cursorGauges.first?.id == "quota" && cursorGauges.first?.percentage == 9.5, "Cursor's included usage is the headline, read as the dashboard's own percentage")
expect(cursorGauges.contains { $0.id == "quota-api" && $0.percentage == 19 }, "A touched API share gets its own meter")
expect(!cursorGauges.contains { $0.id == "quota-on-demand" }, "On-demand spend with no limit is not a meter")
expect(cursorGauges.first?.resetsAt == Date.parseAgentTimestamp("2026-09-24T03:32:15.933Z"), "Cursor meters reset at the end of the billing cycle")
expect(CursorProvider.gauges(from: Data("bad".utf8)).isEmpty, "Malformed Cursor usage rejection")
let glyphTokens = CursorGlyph.pathData.split(separator: " ")
expect(CursorGlyph.pathData.hasPrefix("M") && glyphTokens.contains("Z"), "The Cursor glyph is path data the brand reader understands")
expect(glyphTokens.compactMap { Double($0.trimmingCharacters(in: .letters)) }.allSatisfy { (0...1).contains($0) }, "The Cursor glyph stays inside the unit box")

// MARK: Rate limiting

expect(RateLimitBackoff.delay(attempt: 1, retryAfter: nil) == 60, "The first 429 waits a minute")
expect(RateLimitBackoff.delay(attempt: 2, retryAfter: nil) == 120, "The second doubles")
expect(RateLimitBackoff.delay(attempt: 8, retryAfter: nil) == 15 * 60, "Doubling is capped")
expect(RateLimitBackoff.delay(attempt: 1, retryAfter: 0) == 60, "A zero hint does not shorten the wait")
expect(RateLimitBackoff.delay(attempt: 1, retryAfter: 300) == 300, "A longer hint raises the floor")
expect(RateLimitBackoff.delay(attempt: 1, retryAfter: 7_200) == 3_600, "A hint is followed for at most an hour")
var hold = RateLimitBackoff()
hold.noteRateLimited(retryAfter: nil, now: date("2026-09-05T12:00:00Z"))
expect(hold.attempts == 1 && hold.isHolding(at: date("2026-09-05T12:00:30Z")) && !hold.isHolding(at: date("2026-09-05T12:01:01Z")), "A hold lasts its delay and then lifts")
hold.noteRateLimited(retryAfter: nil, now: date("2026-09-05T12:01:01Z"))
expect(hold.retryAt == date("2026-09-05T12:03:01Z"), "A second 429 in a row waits twice as long")
expect(RetryAfter.seconds(fromHeader: "120") == 120, "Retry-After in seconds")
expect(RetryAfter.seconds(fromHeader: "Sat, 05 Sep 2026 12:05:00 GMT", now: date("2026-09-05T12:00:00Z")) == 300, "Retry-After as an HTTP date")
expect(RetryAfter.seconds(fromHeader: "soon") == nil, "An unreadable Retry-After is no hint")
let legacyStore = Data(#"{"claude":{"gauges":[],"fetchedAt":100}}"#.utf8)
expect(LiveUsageService.decodeStore(legacyStore)?.usage["claude"]?.fetchedAt == Date(timeIntervalSinceReferenceDate: 100), "The previous store shape still decodes")
let storeWithHold = LiveUsageService.Store(usage: [:], rateLimits: ["acct": hold])
let encodedStore = (try? JSONEncoder().encode(storeWithHold)) ?? Data()
expect(LiveUsageService.decodeStore(encodedStore) == storeWithHold, "A hold survives the store round trip")

// MARK: Credential reuse

// Claude Code's item is asked when it last changed, which needs no access to its
// data and raises no dialog; the copy this app keeps records the stamp it was taken
// at. The two together decide whether reading the item could return anything new.
let liveToken = CredentialToken(value: "t", accountID: nil, expiresAt: Date(timeIntervalSinceNow: 3_600))
let expiredToken = CredentialToken(value: "t", accountID: nil, expiresAt: Date(timeIntervalSinceNow: -60))
expect(ClaudeProvider.reuse(cached: nil, storedStamp: nil, sourceStamp: "1") == .readSource, "No copy means the item is read")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: "1") == .serveCached, "A live copy of an unchanged item is served")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: "2") == .readSource, "A live copy of an item that has changed is re-read")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: nil, sourceStamp: "2") == .serveCached, "A live copy with no stamp to compare is served")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: nil) == .serveCached, "A live copy is served when the item cannot be asked")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: "1", sourceStamp: "1") == .expiredUnchanged, "An expired copy of an unchanged item is expired without a read")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: "1", sourceStamp: "2") == .readSource, "An expired copy of a changed item is re-read")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: nil, sourceStamp: nil) == .readSource, "An expired copy with nothing to compare is re-read")

if failures.isEmpty {
    print("agentnotch self-test passed (\(checkCount) checks)")
    exit(0)
}
print("agentnotch self-test failed (\(failures.count)/\(checkCount) checks):")
failures.forEach { print("- \($0)") }
exit(1)
