import AgentNotchBridgeKit
import AgentNotchCore
import Darwin
import Foundation
import SQLite3
import Security

// Framework-free checks against the fixtures in Tests/Fixtures. Runs with the
// Command Line Tools alone: `./scripts/self-test.sh`, which builds the helper first.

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
    // Scanned as if ending lingering processes were on, so they are listed; this
    // only prints them.
    var settings = AppSettings()
    settings.apps.endLingeringProcesses = true
    // Top-level code runs on the main actor, so the scan runs detached and the main
    // thread waits in the dispatch loop instead of blocking the actor it needs.
    Task.detached { [settings] in
        let snapshot = await scanner.scan(.init(settings: settings, table: table))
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
        print("Running sessions: \(snapshot.running.count)")
        let background = Set(plugins.flatMap { snapshot.background(for: $0.id) }.map(\.id))
        for running in snapshot.running {
            let session = running.session
            print("  pid \(running.process.pid) \(session.workspaceName) \"\(running.title ?? "-")\" \(session.state.rawValue) active \(session.lastActive.relativeAgentDescription) prompt \(session.lastPrompt?.relativeAgentDescription ?? "-") reply \(session.lastReply?.relativeAgentDescription ?? "-")\(background.contains(running.id) ? " [background]" : "")")
        }
        print("Lingering processes the setting would end: \(snapshot.lingering.count)")
        for process in snapshot.lingering {
            print("  pid \(process.pid) session \(process.sessionID) in \(process.workspace), quiet since \(process.quietSince.relativeAgentDescription)")
        }
        exit(0)
    }
    dispatchMain()
}

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var failures: [String] = []
var checkCount = 0
/// Checks that cannot run in this build, by design, said in the summary.
var skipped: [String] = []
let thresholds = StateThresholds()

@MainActor func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    checkCount += 1
    if !condition() { failures.append(message) }
}

/// For the checks that run the helper when it is not there: a skip in a release
/// build, whose helper ignores the test socket and must not be run, and a failure in
/// a debug build, where it should have been built.
@MainActor func helperMissing(_ checks: String) {
    if Bridge.readsTestVariables {
        expect(false, "The agentnotch-bridge debug binary is built next to the self-test (run scripts/self-test.sh, which builds it), for \(checks)")
    } else {
        skipped.append(checks)
    }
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

// A session is named after the folder it started in, wherever it steps later.
var stepped = ClaudeTranscriptFolder()
for line in [
    #"{"type":"user","cwd":"/w/site","timestamp":"2026-10-28T09:00:00Z","message":{"content":"start"}}"#,
    #"{"type":"user","cwd":"/w/site/storefront","timestamp":"2026-10-28T09:01:00Z","message":{"content":"cd in"}}"#,
    #"{"type":"user","cwd":"/tmp","timestamp":"2026-10-28T09:02:00Z","message":{"content":"elsewhere"}}"#
] { stepped.ingest(line: line) }
expect(stepped.finalize(sessionID: "s", now: date("2026-10-28T09:03:00Z"))?.cwd == "/w/site", "Stepping into a subfolder or elsewhere does not rename a session")
var climbed = ClaudeTranscriptFolder()
for line in [
    #"{"type":"user","cwd":"/w/repo/packages/app","timestamp":"2026-10-28T09:00:00Z","message":{"content":"start"}}"#,
    #"{"type":"user","cwd":"/w/repo","timestamp":"2026-10-28T09:01:00Z","message":{"content":"cd up"}}"#
] { climbed.ingest(line: line) }
expect(climbed.finalize(sessionID: "c", now: date("2026-10-28T09:02:00Z"))?.cwd == "/w/repo/packages/app", "Stepping up from where a session started does not rename it")

// What tells two running sessions apart: when the person last typed, and when the
// model last wrote. Tool results, harness records and notices are neither.
var exchange = ClaudeTranscriptFolder()
for line in [
    #"{"type":"user","cwd":"/w","timestamp":"2026-08-30T10:00:00Z","message":{"content":"fix the build"}}"#,
    #"{"type":"assistant","timestamp":"2026-08-30T10:00:05Z","message":{"model":"claude-opus-5","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Bash"}]}}"#,
    #"{"type":"user","timestamp":"2026-08-30T10:00:09Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#,
    #"{"type":"assistant","timestamp":"2026-08-30T10:00:20Z","message":{"model":"claude-opus-5","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#,
    #"{"type":"user","isMeta":true,"timestamp":"2026-08-30T10:00:30Z","message":{"content":"caveat"}}"#,
    #"{"type":"user","timestamp":"2026-08-30T10:00:40Z","message":{"content":"<task-notification><task-id>x</task-id></task-notification>"}}"#,
    #"{"type":"assistant","timestamp":"2026-08-30T10:00:50Z","message":{"model":"<synthetic>","content":[{"type":"text","text":"API Error"}]}}"#
] { exchange.ingest(line: line) }
let exchanged = exchange.finalize(sessionID: "e", now: date("2026-08-30T10:01:00Z"))
expect(exchanged?.lastPrompt == date("2026-08-30T10:00:00Z"), "The last prompt is the last thing the person typed")
expect(exchanged?.lastReply == date("2026-08-30T10:00:20Z"), "The last reply is the model's, not the harness's")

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
    expect(table([("/Users/test/other", false)]).isClosed(blockedAsk, home: home), "A chat with no process in its folder is closed")
    expect(table([]).isClosed(blockedAsk, home: home), "A chat whose provider runs nothing is closed")
    expect(!table([("/Users/test/work/acme/frontend", false)]).isClosed(blockedAsk, home: home), "A process below the chat's folder keeps it open")
    expect(!table([("/", false), ("/Users/test/other", false)]).isClosed(blockedAsk, home: home), "A process with no folder could be the chat's, so it is not closed")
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
let untouchedFable = ClaudeQuotaCache.gauges(fromUtilization: try! JSONSerialization.jsonObject(with: Data(#"{"seven_day":{"utilization":3},"limits":[{"kind":"weekly_scoped","percent":0,"scope":{"model":{"display_name":"Fable"}}}]}"#.utf8)) as! [String: Any])
expect(!untouchedFable.contains { $0.label == "Fable" }, "An untouched model-scoped Claude limit is not shown")
// An Enterprise seat, as the endpoint answered on 2026-10-23: no windows, only spend.
let spendUsage = #""extra_usage":{"is_enabled":true,"monthly_limit":500000,"used_credits":40891.0,"utilization":8.1782,"currency":"USD","decimal_places":2}"#
let enterpriseGauges = ClaudeQuotaCache.gauges(fromUtilization: try! JSONSerialization.jsonObject(with: Data(#"{"five_hour":null,"seven_day":null,"limits":[],\#(spendUsage)}"#.utf8)) as! [String: Any])
expect(enterpriseGauges.map(\.label) == ["Monthly spend"] && abs((enterpriseGauges.first?.percentage ?? 0) - 8.1782) < 0.001, "An Enterprise seat's monthly spend is its meter")
// Formatted in the Mac's region, which decides the separators.
let spendDetail = enterpriseGauges.first?.detail ?? ""
expect(spendDetail.contains("408") && spendDetail.contains("91") && spendDetail.contains("5") && enterpriseGauges.first?.resetsAt == nil, "The spend meter shows the amounts")
// The pace spreads the month's spend so far over the whole UTC month.
let onTrack = Spend(used: 736.16, limit: 5_000, currency: "USD", asOf: date("2026-10-25T08:33:31Z"))
expect(abs((onTrack.pace?.projected ?? 0) - 937.0) < 1 && onTrack.pace?.capReachedAt == nil, "A month on track projects its end below the cap")
let overrun = Spend(used: 4_000, limit: 5_000, currency: "USD", asOf: date("2026-10-10T00:00:00Z"))
expect(overrun.pace?.capReachedAt == date("2026-10-12T06:00:00Z"), "A month heading over the cap says when it is reached")
expect(Spend(used: 5_000, limit: 5_000, currency: "USD", asOf: date("2026-10-20T00:00:00Z")).pace?.capReachedAt == date("2026-10-20T00:00:00Z"), "A cap already reached is reached now")
expect(Spend(used: 300, limit: 5_000, currency: "USD", asOf: date("2026-11-01T12:00:00Z")).pace == nil, "The month's first day is too early to project")
let pacedGauge = UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 80, detail: "", spend: overrun)
expect(pacedGauge.pressure(at: date("2026-10-12T00:00:00Z")) > 100 && pacedGauge.percentage == 80, "A spend meter's colour follows where the month is heading")
expect(pacedGauge.grouped(as: "work").spend == overrun, "Grouping keeps the spend")
let splitSnapshot = DashboardSnapshot(sessions: [], scannedAt: date("2026-10-12T00:00:00Z"), live: ["claude": LiveUsage(gauges: [
    UsageGauge(id: "quota", label: "Current Session", percentage: 41, detail: "").grouped(as: "personal"),
    UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 83, detail: "").grouped(as: "personal"),
    pacedGauge.grouped(as: "work")
])], accounts: [
    ProviderAccount(providerID: "claude", id: "/p", name: "personal", home: URL(fileURLWithPath: "/p")),
    ProviderAccount(providerID: "claude", id: "/w", name: "work", home: URL(fileURLWithPath: "/w"))
])
expect(splitSnapshot.headlineSegments(for: "claude").compactMap { $0?.percentage } == [83, 80], "The two halves show weekly usage and actual monthly spend")
// A login that kept its last numbers through a failed refresh arrives last; the
// card and the ring still list logins alphabetically.
let reordered = DashboardSnapshot(sessions: [], scannedAt: .now, live: ["claude": LiveUsage(gauges: [
    pacedGauge.grouped(as: "work"),
    UsageGauge(id: "quota", label: "Current Session", percentage: 41, detail: "").grouped(as: "personal"),
    UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 83, detail: "").grouped(as: "personal")
])])
expect(reordered.quotaGauges(for: "claude").map(\.id) == ["quota@personal", "quota-seven-day@personal", "quota-spend@work"], "Meters are grouped alphabetically by login, each login's in its own order")
let halfOrder: [String] = ["personal", "work"]
expect(reordered.headlineSegments(for: "claude").compactMap { $0?.group } == halfOrder, "The ring's halves follow the same order")
let mixedLogins = DashboardSnapshot(sessions: [], scannedAt: overrun.asOf, live: ["claude": LiveUsage(gauges: [
    pacedGauge.grouped(as: "work"),
    pacedGauge.grouped(as: "studio"),
    UsageGauge(id: "quota", label: "Current Session", percentage: 12, detail: "").grouped(as: "studio"),
    UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 99, detail: "").grouped(as: "personal"),
    UsageGauge(id: "quota", label: "Current Session", percentage: 41, detail: "").grouped(as: "personal")
])])
let mixedArcs = mixedLogins.headlineSegments(for: "claude").compactMap { $0 }
expect(mixedArcs.map(\.percentage) == [99, 12, 80] && mixedArcs.last?.spend == overrun,
       "Each login prefers its weekly limit, then a session window or spend when that is all it has")

do {
    let first = UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 99, detail: "").grouped(as: "panda-merge")
    let second = UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 62, detail: "").grouped(as: "personal")
    let scoped = UsageGauge(id: "quota-limit-fable", label: "Fable", percentage: 100, detail: "").grouped(as: "panda-merge")
    let otherScoped = UsageGauge(id: "quota-limit-fable", label: "Fable", percentage: 90, detail: "").grouped(as: "personal")
    let session = UsageGauge(id: "quota", label: "Current Session", percentage: 12, detail: "")
    let spend = Spend(used: 1973.20, limit: 5000, currency: "USD", asOf: overrun.asOf)
    let work = UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 39.464, detail: "", spend: spend).grouped(as: "work")
    let readings: [UsageGauge] = [work, otherScoped, second, scoped, first]
    func segments(_ gauges: [UsageGauge]) -> [UsageGauge?] {
        DashboardSnapshot(sessions: [], scannedAt: overrun.asOf, live: ["claude": LiveUsage(gauges: gauges)])
            .headlineSegments(for: "claude")
    }
    expect(segments([otherScoped, second, scoped, first]) == [first, second], "Both halves show All Models even when a model has hit its limit")
    expect(segments(readings) == [first, second, work], "The three thirds show All Models and actual spend in card order")
    expect(segments(readings).compactMap { $0.map { Int($0.percentage) } } == [99, 62, 39], "Three readings display as 99/62/39")
    expect(segments([session.grouped(as: "personal")] + readings) == [first, second, work], "A five-hour window cannot replace weekly usage")
    expect(segments(readings + [session.grouped(as: "fourth")]).isEmpty, "A weekly-only login counts towards the four-login fallback")
    let codexWeek = UsageGauge(id: "quota-weekly", label: "Weekly", percentage: 64, detail: "").grouped(as: "a")
    let codexReadings: [UsageGauge] = [session.grouped(as: "a"), codexWeek, session.grouped(as: "b")]
    let codexSnapshot = DashboardSnapshot(sessions: [], scannedAt: .now, live: ["codex": LiveUsage(gauges: codexReadings)])
    expect(codexSnapshot.headlineSegments(for: "codex").first == codexWeek, "A Codex weekly limit also wins over its session window")
}

do {
    func matches(_ range: ClosedRange<Double>, _ start: Double, _ end: Double) -> Bool {
        abs(range.lowerBound - start) < 1e-10 && abs(range.upperBound - end) < 1e-10
    }
    let layouts: [RingLayout] = [.notch, .menuBar]
    for layout in layouts {
        let left = layout.arc(index: 0, count: 2, percentage: 50)
        let right = layout.arc(index: 1, count: 2, percentage: 50)
        let gap = layout == .notch ? 0.03 : 0.045
        expect(matches(left.track, 0.5 + gap, 1 - gap) && matches(left.fill, 0.75, 1 - gap),
               "The left half fills down from twelve o'clock on the \(layout) ring")
        expect(matches(right.track, gap, 0.5 - gap) && matches(right.fill, gap, 0.25),
               "The right half mirrors the left on the \(layout) ring")

        let centres: [Double] = [5.0 / 6, 0.5, 1.0 / 6]
        for (index, centre) in centres.enumerated() {
            let arc = layout.arc(index: index, count: 3, percentage: 50)
            let halfWidth = 1.0 / 6 - gap
            expect(matches(arc.track, centre - halfWidth, centre + halfWidth) && matches(arc.fill, centre - halfWidth, centre),
                   "Third \(index) on the \(layout) ring fills clockwise in left, bottom, right order")
            let empty = layout.arc(index: index, count: 3, percentage: 0)
            let full = layout.arc(index: index, count: 3, percentage: 100)
            expect(matches(empty.fill, centre - halfWidth, centre - halfWidth) && matches(full.fill, centre - halfWidth, centre + halfWidth),
                   "Third \(index) on the \(layout) ring fills from empty to exactly its track")
        }
    }
    // The chord between adjacent endpoints loses one radius to each round cap.
    let full = (0..<3).map { RingLayout.menuBar.arc(index: $0, count: 3, percentage: 100).fill }
    for index in full.indices {
        let next = full[(index + 1) % full.count]
        let turns = full[index].lowerBound - next.upperBound + (index == 2 ? 1 : 0)
        expect(16 * sin(.pi * turns) - 1.8 > 1, "Full menu bar arc \(index) leaves a visible gap after the round caps")
    }
}
// Spend alerts: once per account, kind and month, the most severe first, and kept
// until dismissed.
@MainActor func spendMeter(_ used: Double, _ asOf: String) -> [UsageGauge] {
    [UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: used / 50, detail: "", spend: Spend(used: used, limit: 5_000, currency: "USD", asOf: date(asOf))).grouped(as: "work")]
}
var alerts = SpendAlertTracker()
expect(!alerts.ingest(spendMeter(736, "2026-10-25T08:00:00Z"), providerID: "claude") && alerts.pending.isEmpty, "A month on track raises nothing")
alerts.ingest(spendMeter(2_000, "2026-10-10T00:00:00Z"), providerID: "claude")
expect(alerts.pending.map(\.kind) == [.pace], "A month heading over the cap raises a pace alert")
var paceAlert = alerts.pending[0]
expect(!paceAlert.recovered, "A pace alert is not recovered while the month still heads over the cap")
paceAlert.spend = Spend(used: 2_000, limit: 5_000, currency: "USD", asOf: date("2026-10-25T00:00:00Z"))
expect(paceAlert.recovered, "It is once a quieter stretch brings the month back under the cap")
alerts.ingest(spendMeter(4_600, "2026-10-12T00:00:00Z"), providerID: "claude")
expect(alerts.pending.map(\.kind) == [.spent90], "A more severe alert replaces the pending one")
expect(alerts.pending.first?.spend.used == 4_600, "A pending alert keeps the newest amounts")
alerts.dismiss(alerts.pending[0].id)
alerts.ingest(spendMeter(4_700, "2026-10-13T00:00:00Z"), providerID: "claude")
expect(alerts.pending.isEmpty, "A dismissed alert is not raised again that month, nor anything milder")
alerts.ingest(spendMeter(5_000, "2026-10-14T00:00:00Z"), providerID: "claude")
expect(alerts.pending.map(\.kind) == [.capReached], "Reaching the cap is still raised after 90% was dismissed")
let reloaded = try? JSONDecoder().decode(SpendAlertTracker.self, from: JSONEncoder().encode(alerts))
expect(reloaded == alerts, "Pending and dismissed alerts survive a relaunch")
alerts.ingest(spendMeter(3_900, "2026-11-20T00:00:00Z"), providerID: "claude")
expect(alerts.pending.map(\.kind) == [.spent75], "A new month starts over, dropping last month's alert")
var stuck = SpendAlertTracker()
stuck.ingest(spendMeter(5_000, "2026-10-30T00:00:00Z"), providerID: "claude")
expect(!stuck.expire(at: date("2026-10-31T23:00:00Z")) && stuck.expire(at: date("2026-11-01T00:00:01Z")) && stuck.pending.isEmpty, "Last month's alert is dropped once the month ends, with no new reading")
var raised = SpendAlertTracker()
raised.ingest(spendMeter(5_000, "2026-10-14T00:00:00Z"), providerID: "claude")
raised.dismiss(raised.pending[0].id)
let doubled = [UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 76, detail: "", spend: Spend(used: 7_600, limit: 10_000, currency: "USD", asOf: date("2026-10-20T00:00:00Z"))).grouped(as: "work")]
raised.ingest(doubled, providerID: "claude")
expect(raised.pending.map(\.kind) == [.spent75], "A cap raised mid-month is alerted on afresh, past an earlier dismissal")
var carried = SpendAlertTracker()
carried.ingest(spendMeter(4_600, "2026-10-31T10:00:00Z"), providerID: "claude")
expect(carried.ingest(spendMeter(4_600, "2026-10-31T10:00:00Z").map { $0.rolledOver(at: date("2026-11-02T00:00:00Z")) }, providerID: "claude") && carried.pending.isEmpty, "Last month's reading, rolled over, clears its alert and raises none")
let lastDayOfMonth = DashboardSnapshot(sessions: [], scannedAt: date("2026-10-31T23:59:00Z"))
expect(!lastDayOfMonth.isEquivalent(to: DashboardSnapshot(sessions: [], scannedAt: date("2026-11-01T00:01:00Z"))) && lastDayOfMonth.isEquivalent(to: DashboardSnapshot(sessions: [], scannedAt: date("2026-10-31T23:59:30Z"))), "A scan in a new month is published, since spend caps reset with it")
// The cap resets on the 1st, so a reading from an earlier month shows as reset.
let october = UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 39.9, detail: "", spend: Spend(used: 1_993.97, limit: 5_000, currency: "USD", asOf: date("2026-10-31T10:31:15Z")))
let november = october.rolledOver(at: date("2026-11-01T11:45:00Z"))
expect(november.percentage == 0 && november.spend?.used == 0 && november.spend?.pace == nil, "Last month's spend shows as reset in a new month")
expect(october.rolledOver(at: date("2026-10-31T23:00:00Z")) == october, "Spend from this month is left as read")
let fromLocalCache = DashboardSnapshot(sessions: [AgentSession(id: "claude:x", providerID: "claude", cwd: "/w", lastActive: date("2026-10-31T22:00:00Z"), state: .idle, model: nil, branch: nil, gauges: [october], completionSignal: false)], scannedAt: date("2026-11-01T00:30:00Z"))
expect(fromLocalCache.quotaGauges(for: "claude").first?.percentage == 0, "Spend from the local cache resets with the month too")
let planWithCredits = ClaudeQuotaCache.gauges(fromUtilization: try! JSONSerialization.jsonObject(with: Data(#"{"five_hour":{"utilization":42,"resets_at":"2030-01-01T00:00:00Z"},\#(spendUsage)}"#.utf8)) as! [String: Any])
expect(planWithCredits.map(\.label) == ["Current Session"], "A plan with its own windows does not add a spend meter")
@MainActor func claudeLimits(_ json: String) -> [UsageGauge] {
    ClaudeQuotaCache.gauges(fromUtilization: (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:])
}
let limitsOnly = claudeLimits(#"{"limits":[{"kind":"session","percent":20},{"kind":"weekly_all","percent":35}]}"#)
expect(limitsOnly.map(\.id) == ["quota", "quota-seven-day"], "A Claude answer with only a limits list keeps its weekly meter")
expect(claudeLimits(#"{"five_hour":{"utilization":20},"limits":[{"kind":"session","percent":20}]}"#).count == 1, "A mirror of a window already read is still skipped")
let scopedA = #"{"kind":"weekly_scoped","percent":10,"scope":{"model":{"display_name":"Opus"}}}"#
let scopedB = #"{"kind":"weekly_scoped","percent":30,"scope":{"model":{"display_name":"Sonnet"}}}"#
let inOrder = claudeLimits(#"{"limits":[\#(scopedA),\#(scopedB)]}"#)
let reorderedLimits = claudeLimits(#"{"limits":[\#(scopedB),\#(scopedA)]}"#)
expect(inOrder.first { $0.label == "Opus" }?.id == reorderedLimits.first { $0.label == "Opus" }?.id && Set(inOrder.map(\.id)).count == 2, "A scoped Claude limit keeps its meter id when the list is reordered")
expect(claudeLimits(#"{"limits":[7,{"kind":"weekly_all","percent":35}]}"#).map(\.id) == ["quota-seven-day"], "One malformed limit does not lose the others")
let codexBody = Data(#"""
{"rate_limit":{"primary_window":{"used_percent":40,"limit_window_seconds":18000,"reset_after_seconds":3600},"secondary_window":null},
 "additional_rate_limits":[{"limit_name":"gpt_5_pro","rate_limit":{"primary_window":{"used_percent":0,"limit_window_seconds":604800}}}]}
"""#.utf8)
let codexGauges = CodexProvider.gauges(from: codexBody)
expect(codexGauges.count == 1 && codexGauges.first?.id == "quota", "A 5h window in the primary slot is the session window")
expect(!codexGauges.contains { $0.label.contains("gpt 5 pro") }, "An untouched model-scoped Codex limit is not shown")
let weeklyOnly = Data(#"{"rate_limit":{"primary_window":{"used_percent":9,"limit_window_seconds":604800}}}"#.utf8)
expect(CodexProvider.gauges(from: weeklyOnly).first?.id == "quota-weekly", "A weekly window in the primary slot is still weekly")
let monthOnly = Data(#"{"rate_limit":{"primary_window":{"used_percent":9,"limit_window_seconds":2592000}}}"#.utf8)
expect(CodexProvider.gauges(from: monthOnly).first.map { "\($0.id) \($0.label)" } == "quota-30d 30-day", "A 30-day Codex window is not called weekly")
expect(CodexProvider.windowKind(seconds: .infinity).id == "quota" && CodexProvider.windowKind(seconds: 1e300).id == "quota-10000d", "An absurd Codex window length does not crash")
@MainActor func codexRolloutQuota(_ records: [String]) -> UsageGauge? {
    var fold = CodexTranscriptFolder()
    fold.ingest(line: #"{"type":"session_meta","payload":{"cwd":"/w/q","source":"cli","thread_source":"user","timestamp":"2026-08-30T10:00:00Z"}}"#)
    for primary in records {
        fold.ingest(line: #"{"type":"event_msg","timestamp":"2026-08-30T10:01:00Z","payload":{"type":"token_count","rate_limits":{"primary":\#(primary)}}}"#)
    }
    return fold.finalize(sessionID: "q", now: date("2026-08-30T10:02:00Z"))?.gauges.first { $0.id.hasPrefix("quota") }
}
expect(codexRolloutQuota([#"{"used_percent":12,"window_minutes":43200}"#])?.isSessionWindow == false, "A 30-day window in a rollout is not the session ring")
expect(codexRolloutQuota([#"{"used_percent":12,"window_minutes":300,"resets_at":"2026-08-30T12:00:00Z"}"#, #"{"used_percent":3,"window_minutes":10080}"#])?.detail == "10080-minute window", "A rollout quota reading is taken whole, not mixed with an older one")
var modelFold = CodexTranscriptFolder()
for line in [
    #"{"type":"session_meta","payload":{"cwd":"/w/m","source":"cli","thread_source":"user","timestamp":"2026-08-30T10:00:00Z"}}"#,
    #"{"type":"token_usage_record","timestamp":"2026-08-30T10:01:00Z","payload":{"model":"gpt-test","usage":{"total_tokens":5}}}"#
] { modelFold.ingest(line: line) }
expect(modelFold.finalize(sessionID: "m", now: date("2026-08-30T10:02:00Z"))?.model == "gpt-test", "A Codex model is read from its token usage records")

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
expect(accounts.first.map { account in account.gauges.allSatisfy { $0.id.hasSuffix("@\(account.id)") && $0.account == account.id } } == true, "Account meter ids are namespaced by the login's own id")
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
expect(Date(timeIntervalSinceNow: -60).resetCountdown == "reset", "A passed reset reads as reset, not as one about to happen")
expect(Date(timeIntervalSinceNow: -3 * 3_600).resetDescription == "reset, waiting for new numbers" && Date(timeIntervalSinceNow: 9 * 60).resetDescription == "resets in 9m", "The meter's reset line says when a reset has passed")
expect(Date(timeIntervalSinceNow: 8 * 60 + 30).resetCountdown == "9m" && Date(timeIntervalSinceNow: 20).resetCountdown == "1m", "Countdown minutes round up")
expect(JSON.number("nan") == nil && JSON.number("inf") == nil && JSON.number("-infinity") == nil && JSON.number("12.5") == 12.5, "Non-finite vendor numbers are not numbers")
expect(Date.parseAgentTimestamp(Double.nan) == nil && Date.parseAgentTimestamp(1e300) == nil && Date.parseAgentTimestamp(1_700_000_000.0) != nil, "Junk timestamps are not dates")
expect(Date(timeIntervalSince1970: 1e300).relativeAgentDescription == "just now" && Date(timeIntervalSince1970: -1e300).relativeAgentFutureDescription.hasSuffix("ago") && Date(timeIntervalSince1970: 1e300).resetCountdown.hasSuffix("h") , "Far-off dates are formatted without crashing")
expect(JSON.formatTokens(-1e300) == "0" && JSON.formatTokens(.nan) == "?", "Junk token counts are formatted without crashing")
expect(Spend(used: 1e300, limit: 1e-300, currency: "USD", asOf: date("2026-10-15T00:00:00Z")).pace == nil && Spend(used: 1e300, limit: 1, currency: "USD", asOf: date("2026-10-15T00:00:00Z")).pace?.percentage == 999_999, "A junk spend reading does not reach the formatter")
let junkCursor = CursorProvider.gauges(from: Data(#"{"individualUsage":{"onDemand":{"enabled":true,"limit":1e300,"used":1e299}}}"#.utf8))
expect(junkCursor.first { $0.id == "quota-on-demand" }?.detail.hasPrefix("1") == true, "A huge Cursor spend amount does not crash")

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
expect(windowRead.skippedAt == nil, "A small file is read whole")
// A long file is read as its head and tail. The head's prompt is the first one, so
// it must not stand in for the last when the turns between were never read.
let filler = String(repeating: "x", count: 1_000)
let longTranscript = ([#"{"type":"user","cwd":"/w","timestamp":"2026-08-30T09:00:00Z","message":{"content":"first prompt"}}"#]
    + (0..<1_000).map { _ in #"{"type":"assistant","timestamp":"2026-08-30T09:30:00Z","message":{"model":"claude-opus-5","stop_reason":"tool_use","content":[{"type":"text","text":"\#(filler)"}]}}"# }
    + [#"{"type":"assistant","timestamp":"2026-08-30T10:00:00Z","message":{"model":"claude-opus-5","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#])
    .joined(separator: "\n") + "\n"
try? longTranscript.write(to: readerFile, atomically: true, encoding: .utf8)
let longRead = SessionScanner.readWindow(readerFile, size: UInt64(longTranscript.utf8.count))
expect(longRead.skippedAt != nil, "A long file's middle is skipped")
var longFold = ClaudeTranscriptFolder()
for (index, line) in longRead.lines.enumerated() {
    if index == longRead.skippedAt { longFold.skipped() }
    longFold.ingest(line: line)
}
let longSession = longFold.finalize(sessionID: "l", now: date("2026-08-30T10:01:00Z"))
expect(longSession?.lastPrompt == nil, "A prompt read before a skipped middle is not the last one")
expect(longSession?.lastReply == date("2026-08-30T10:00:00Z"), "The last reply still comes from the tail")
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
    var closed = abandoned
    closed.lastActive = codex.lastActive.addingTimeInterval(-2 * 60 * 60)
    expect(DashboardSnapshot(sessions: [closed], scannedAt: codex.lastActive).openSessions(for: "codex", now: codex.lastActive).count == 1, "An idle session inside the horizon is listed")
    closed.isClosed = true
    expect(DashboardSnapshot(sessions: [closed], scannedAt: codex.lastActive).openSessions(for: "codex", now: codex.lastActive).isEmpty, "A closed session leaves the card inside the horizon")
}

// Busy rows are alphabetical by folder, so an update does not move them; idle rows
// follow, newest first.
@MainActor func row(_ folder: String, _ pid: Int32, _ state: SessionState, minutesAgo: Double) -> AgentSession {
    AgentSession(id: "claude:\(pid)", providerID: "claude", cwd: "/w/\(folder)", lastActive: date("2026-11-09T12:00:00Z").addingTimeInterval(-minutesAgo * 60), state: state, model: nil, branch: nil, gauges: [], completionSignal: false, source: .editor, processIdentifier: pid)
}
let mixedRows = DashboardSnapshot(sessions: [
    row("storefront", 1, .working, minutesAgo: 0),
    row("archive", 2, .idle, minutesAgo: 30),
    row("Notes", 3, .waiting, minutesAgo: 5),
    row("agent-notch", 4, .idle, minutesAgo: 2),
    row("dashboard", 5, .working, minutesAgo: 1)
], scannedAt: date("2026-11-09T12:00:00Z"))
expect(mixedRows.openSessions(for: "claude", now: date("2026-11-09T12:00:00Z")).map(\.processIdentifier) == [5, 3, 1, 4, 2], "Busy rows sort by folder name, idle rows below them newest first")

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
    let three = DashboardSnapshot(sessions: [third, first, second], scannedAt: .now)
    let arcs = three.headlineSegments(for: "codex").compactMap { $0 }
    let cardOrder: [String] = ["a", "b", "c"]
    expect(arcs.compactMap(\.group) == cardOrder && arcs.map(\.percentage) == [20, 70, 90], "Three logins split the ring in card order")
    var fourth = codex
    fourth.gauges = [UsageGauge(id: "quota", label: "Quota", percentage: 10, detail: "").grouped(as: "d")]
    let four = DashboardSnapshot(sessions: [first, second, third, fourth], scannedAt: .now)
    expect(four.headlineSegments(for: "codex").isEmpty, "Four logins do not split the ring")
    expect(four.headlineGauge(for: "codex")?.percentage == 90, "Four logins show the busiest session window")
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
let desktopBundles = ["Grok Build.app", "Cursor.app"]
if !desktopBundles.contains(where: { FileManager.default.fileExists(atPath: "/Applications/" + $0) }) {
    expect(!AppSettings().isEnabled(CursorProvider(), home: emptyHome), "A provider whose tool is not installed is off by default")
    expect(ProviderRegistry.enabled(AppSettings(), home: emptyHome).map(\.id) == ["codex", "claude"], "An uninstalled provider puts no ring on the notch")
}
expect(CursorProvider().displayName == "Grok Build", "Cursor settings use the new desktop name")
for name in desktopBundles {
    let bundle = emptyHome.appending(path: "Applications").appending(path: name)
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    expect(CursorProvider().isAvailable(home: emptyHome), "Recognise the user install of \(name)")
    try FileManager.default.removeItem(at: bundle)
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

// Claude Code's editor extension starts a process for each conversation its panel
// opens and leaves the previous one running, so one window can hold several
// processes in one folder while it shows a single conversation.
@MainActor func hostedProcess(_ pid: Int32, startedAt: String, parent: Int32 = 26473, cwd: String = "/Users/test/work/acme") -> AgentProcess {
    AgentProcess(pid: pid, parentPID: parent, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: cwd, tty: nil, accountHome: nil, isExecuting: false, startTime: date(startedAt))
}
let panel = ProcessTable(processes: [hostedProcess(100, startedAt: "2026-09-25T02:16:01Z"), hostedProcess(200, startedAt: "2026-09-28T10:31:29Z")])
expect(panel.isSuperseded(100, since: date("2026-09-28T10:31:19Z")), "A session quiet since its window started another process in its folder is superseded")
expect(!panel.isSuperseded(100, since: date("2026-09-28T10:35:00Z")), "A session active after its sibling started is still open")
expect(!panel.isSuperseded(200, since: date("2026-09-24T12:00:00Z")), "An older sibling supersedes nothing, however long the session has been quiet")
expect(!ProcessTable(processes: [hostedProcess(100, startedAt: "2026-09-25T02:16:01Z"), hostedProcess(200, startedAt: "2026-09-28T10:31:29Z", parent: 999)]).isSuperseded(100, since: date("2026-09-28T10:31:19Z")), "Another window's process supersedes nothing")
expect(!ProcessTable(processes: [hostedProcess(100, startedAt: "2026-09-25T02:16:01Z"), hostedProcess(200, startedAt: "2026-09-28T10:31:29Z", cwd: "/Users/test/work/other")]).isSuperseded(100, since: date("2026-09-28T10:31:19Z")), "A process in another folder supersedes nothing")
expect(panel.hasSibling(100) && panel.hasSibling(200), "Two processes in one window and folder are siblings, whichever started first")
expect(!ProcessTable(processes: [hostedProcess(100, startedAt: "2026-09-25T02:16:01Z"), hostedProcess(200, startedAt: "2026-09-28T10:31:29Z", parent: 999)]).hasSibling(200), "Another window's process is no sibling")
let reopenedHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-registry-\(UUID().uuidString)", directoryHint: .isDirectory)
let reopenedRegistry = reopenedHome.appending(path: "sessions", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: reopenedRegistry, withIntermediateDirectories: true)
try? Data(#"{"pid":200,"sessionId":"sess-1","startedAt":1790591489317}"#.utf8).write(to: reopenedRegistry.appending(path: "200.json"))
try? Data(#"{"pid":900,"sessionId":"sess-1","startedAt":1790273762070}"#.utf8).write(to: reopenedRegistry.appending(path: "900.json"))
let reopenedLinks = ClaudeProvider().sessionProcesses(for: ProviderAccount(providerID: "claude", id: reopenedHome.path, name: "default", home: reopenedHome))
expect(reopenedLinks.filter { $0.sessionID == "sess-1" }.map(\.process.pid).sorted() == [200, 900], "Every record of a reopened conversation is returned, for the scanner to pick")
try? FileManager.default.removeItem(at: reopenedHome)
let idleRecord = ClaudeProvider.sessionProcess(from: Data(#"{"pid":50451,"sessionId":"s","startedAt":1790589792085,"status":"idle","statusUpdatedAt":1790589792276,"updatedAt":1790589796755}"#.utf8))
expect(idleRecord?.process.idleSince == Date(timeIntervalSince1970: 1790589796.755), "An idle record is idle since its later stamp, which a rename moves")
expect(ClaudeProvider.sessionProcess(from: Data(#"{"pid":1,"sessionId":"s","name":"main oct 12"}"#.utf8))?.process.title == "main oct 12", "A record's name is the conversation's title")
expect(ClaudeProvider.sessionProcess(from: Data(#"{"pid":1,"sessionId":"s","status":"busy","updatedAt":1790589796755}"#.utf8))?.process.idleSince == nil, "A busy record is not idle")
expect(registryLink?.process.idleSince == nil, "A record with no status says nothing about idleness")

// The editor saves which conversation each Claude view shows, and the extension
// records the ones open in editor tabs.
let panelRows: [SQLiteReader.Row] = [
    ["key": "memento/webviewView.claudeVSCodeSidebarSecondary", "value": #"{"webviewState":"{\"isFullEditor\":false,\"sessionID\":\"sess-shown\"}"}"#],
    ["key": "memento/webviewView.claudeVSCodeSessionsList", "value": #"{"webviewState":"{\"isFullEditor\":false}"}"#],
    ["key": "Anthropic.claude-code", "value": #"{"panelTabSessions":[{"sessionId":"sess-tab","title":"Plan"}],"pythonEnvNoneToActivate":true}"#]
]
expect(ClaudeProvider.sessionsOnScreen(in: panelRows) == ["sess-shown", "sess-tab"], "The sidebar's conversation and the tabs' are on screen")

// End to end: one window, two processes in one folder, and the older one's
// conversation replaced in the panel an hour and a half ago.
final class ScanResult: @unchecked Sendable { var snapshot = DashboardSnapshot.empty }
/// The scanner is an actor and the checks run on the main thread, so a scan runs
/// detached and is waited for.
@MainActor func scanned(_ scanner: SessionScanner, _ input: SessionScanner.Input) -> DashboardSnapshot {
    let done = DispatchSemaphore(value: 0)
    let result = ScanResult()
    Task.detached {
        result.snapshot = await scanner.scan(input)
        done.signal()
    }
    done.wait()
    return result.snapshot
}
let leftHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-lingering-\(UUID().uuidString)", directoryHint: .isDirectory)
let leftProjects = leftHome.appending(path: ".claude/projects/-Users-test-work-claude-app", directoryHint: .isDirectory)
let leftRegistry = leftHome.appending(path: ".claude/sessions", directoryHint: .isDirectory)
let leftStorage = leftHome.appending(path: "Library/Application Support/Code/User/workspaceStorage/w1", directoryHint: .isDirectory)
for directory in [leftProjects, leftRegistry, leftStorage] { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
@MainActor func writeTranscript(_ id: String, start: String, end: String) {
    let lines = [
        #"{"type":"user","cwd":"/Users/test/work/claude-app","sessionId":"\#(id)","timestamp":"\#(start)","entrypoint":"claude-vscode"}"#,
        #"{"type":"assistant","cwd":"/Users/test/work/claude-app","sessionId":"\#(id)","timestamp":"\#(end)","message":{"model":"claude-sonnet-4","stop_reason":"end_turn","usage":{"input_tokens":10}}}"#
    ]
    let file = leftProjects.appending(path: "\(id).jsonl")
    try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    try? FileManager.default.setAttributes([.modificationDate: date(end)], ofItemAtPath: file.path)
}
@MainActor func writeRecord(pid: Int32, session: String, started: String?, status: String, updated: String) {
    let ms = { (value: String) in Int(date(value).timeIntervalSince1970 * 1000) }
    let start = started.map { #""startedAt":\#(ms($0)),"# } ?? ""
    let record = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"/Users/test/work/claude-app",\#(start)"status":"\#(status)","updatedAt":\#(ms(updated)),"statusUpdatedAt":\#(ms(updated)),"entrypoint":"claude-vscode"}"#
    try? Data(record.utf8).write(to: leftRegistry.appending(path: "\(pid).json"))
}
@MainActor func writePanels(sidebar: String, tabs: [String] = []) {
    try? Data(#"{"folder":"file:///Users/test/work/claude-app"}"#.utf8).write(to: leftStorage.appending(path: "workspace.json"))
    let store = leftStorage.appending(path: "state.vscdb")
    try? FileManager.default.removeItem(at: store)
    var db: OpaquePointer?
    guard sqlite3_open(store.path, &db) == SQLITE_OK else { return }
    defer { sqlite3_close(db) }
    let tabList = tabs.map { #"{"sessionId":"\#($0)","title":"t"}"# }.joined(separator: ",")
    let sql = """
    create table ItemTable (key text unique on conflict replace, value blob);
    insert into ItemTable values ('memento/webviewView.claudeVSCodeSidebarSecondary', '{"webviewState":"{\\"sessionID\\":\\"\(sidebar)\\"}"}');
    insert into ItemTable values ('Anthropic.claude-code', '{"panelTabSessions":[\(tabList)]}');
    """
    expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "The test editor state is written")
}
@MainActor func windowProcess(_ pid: Int32, started: String, executing: Bool = false, tty: String? = nil) -> AgentProcess {
    AgentProcess(pid: pid, parentPID: 500, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: "/Users/test/work/claude-app", tty: tty, accountHome: nil, isExecuting: executing, startTime: date(started))
}
writeTranscript("sess-old", start: "2026-08-30T10:00:00Z", end: "2026-08-30T10:01:00Z")
writeTranscript("sess-new", start: "2026-08-30T10:31:00Z", end: "2026-08-30T11:20:00Z")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
writeRecord(pid: 200, session: "sess-new", started: "2026-08-30T10:30:01Z", status: "idle", updated: "2026-08-30T11:20:05Z")
writePanels(sidebar: "sess-new")
let leftNow = date("2026-08-30T11:30:00Z")
let leftTable = ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z")])
var endingOn = AppSettings()
endingOn.apps.endLingeringProcesses = true
let leftScanner = SessionScanner(home: leftHome, plugins: [ClaudeProvider()])
@MainActor func scanLeftovers(_ settings: AppSettings = endingOn, table: ProcessTable = leftTable) -> DashboardSnapshot {
    scanned(leftScanner, .init(settings: settings, table: table, now: leftNow))
}
let leftover = scanLeftovers()
expect(leftover.lingering.map(\.pid) == [100], "The process whose conversation the window replaced is due to be ended")
expect(leftover.lingering.first?.quietSince == date("2026-08-30T10:01:05Z"), "It is quiet since the latest of its transcript and the harness's own record")
expect(leftover.lingering.first.map { Set($0.evidence.keys.map { URL(fileURLWithPath: $0).lastPathComponent }) == ["sess-old.jsonl", "100.json", "state.vscdb", "state.vscdb-wal", "workspace.json", "workspaceStorage"] } == true
       && leftover.lingering.first?.evidence.keys.filter { $0.hasSuffix("/workspaceStorage") }.count == 5,
       "Its transcript, its registry record, the editor state, log included, every editor's storage folder and every entry's workspace file are kept as the evidence to check before the signal")
expect(leftover.lingering.first?.evidence.first { $0.key.hasSuffix("-wal") }?.value == .distantPast, "A log that was not there is kept as not there, so one appearing later counts as a change")
expect(leftover.openSessions(for: "claude", now: leftNow).map(\.processIdentifier) == [200], "Only the conversation on screen is a row")
expect(leftover.running.map(\.process.pid).sorted() == [100, 200], "Both live processes are listed as running, folded away or not")
expect(leftover.background(for: "claude", now: leftNow).map(\.process.pid) == [100], "The folded-away one is in the background")
let pidlessRow = AgentSession(id: "claude:only", providerID: "claude", cwd: "/Users/test/work/solo", lastActive: leftNow, state: .idle, model: nil, branch: nil, gauges: [], completionSignal: false, source: .editor)
let onlyRow = DashboardSnapshot(sessions: [pidlessRow], scannedAt: leftNow, running: [RunningSession(session: pidlessRow, process: windowProcess(700, started: "2026-08-30T09:00:00Z"), title: nil)])
expect(onlyRow.background(for: "claude", now: leftNow).isEmpty, "A folded-away session that is still its folder's row is on the card, not in the background")
expect(scanLeftovers(AppSettings()).lingering.isEmpty, "Nothing is ended unless the setting is on")
// Automatic ending abstains when the editor state it relies on is old or partial.
let leftState = leftStorage.appending(path: "state.vscdb")
try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T10:00:00Z")], ofItemAtPath: leftState.path)
expect(scanLeftovers().lingering.isEmpty, "Editor state saved before the session went quiet ends nothing")
try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: leftState.path)
let brokenEditor = leftHome.appending(path: "Library/Application Support/Cursor/User/workspaceStorage/w3", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: brokenEditor, withIntermediateDirectories: true)
try? Data(#"{"folder":"file:///Users/test/work/claude-app"}"#.utf8).write(to: brokenEditor.appending(path: "workspace.json"))
try? Data("not a database".utf8).write(to: brokenEditor.appending(path: "state.vscdb"))
expect(scanLeftovers().lingering.isEmpty, "A second editor whose state cannot be read ends nothing")
try? FileManager.default.removeItem(at: leftHome.appending(path: "Library/Application Support/Cursor", directoryHint: .isDirectory))
expect(scanLeftovers().lingering.map(\.pid) == [100], "With the editor state readable and fresh again, the process is due once more")
// Anything left unread that could name a conversation on screen ends nothing.
let otherEntry = leftHome.appending(path: "Library/Application Support/Code/User/workspaceStorage/w9", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: otherEntry, withIntermediateDirectories: true)
try? Data(#"{"workspace":"file:///Users/test/both.code-workspace"}"#.utf8).write(to: otherEntry.appending(path: "workspace.json"))
expect(scanLeftovers().lingering.isEmpty, "A multi-root workspace, which may hold the folder, ends nothing")
try? Data("{\"folder\": ".utf8).write(to: otherEntry.appending(path: "workspace.json"))
expect(scanLeftovers().lingering.isEmpty, "A workspace entry that cannot be read ends nothing")
try? FileManager.default.removeItem(at: otherEntry)
// An entry that cannot be looked into could name the folder.
try? FileManager.default.createDirectory(at: otherEntry, withIntermediateDirectories: true)
try? Data(#"{"folder":"file:///Users/test/work/claude-app"}"#.utf8).write(to: otherEntry.appending(path: "workspace.json"))
try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: otherEntry.path)
expect(scanLeftovers().lingering.isEmpty, "A workspace entry that cannot be looked into ends nothing")
try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: otherEntry.path)
try? FileManager.default.removeItem(at: otherEntry)
// A plain file among the entries, as Finder leaves, is not an entry at all.
try? Data().write(to: otherEntry.deletingLastPathComponent().appending(path: ".DS_Store"))
expect(scanLeftovers().lingering.map(\.pid) == [100], "A plain file among the workspace entries is not taken for one")
try? FileManager.default.removeItem(at: otherEntry.deletingLastPathComponent().appending(path: ".DS_Store"))
let lockedStorage = leftHome.appending(path: "Library/Application Support/Windsurf/User/workspaceStorage", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: lockedStorage, withIntermediateDirectories: true)
try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedStorage.path)
expect(scanLeftovers().lingering.isEmpty, "An editor's storage that cannot be listed ends nothing")
try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedStorage.path)
// Locked one level up, the storage folder cannot even be seen to exist: that is no
// reason to take it as absent.
let lockedUser = lockedStorage.deletingLastPathComponent()
try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedUser.path)
expect(!FileManager.default.fileExists(atPath: lockedStorage.path) && scanLeftovers().lingering.isEmpty, "An editor's storage behind a folder that cannot be looked into ends nothing")
try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedUser.path)
try? FileManager.default.removeItem(at: leftHome.appending(path: "Library/Application Support/Windsurf", directoryHint: .isDirectory))
expect(scanLeftovers().lingering.map(\.pid) == [100], "With no such editor at all, the process is due once more")
expect(!ClaudeProvider.panelRowsAreWhole([["key": "Anthropic.claude-code", "value": #"{"panelTabSessions":[{"title":"no id"}]}"#]])
       && !ClaudeProvider.panelRowsAreWhole([["key": "memento/webviewView.claudeVSCodeSidebar", "value": "not json"]])
       && ClaudeProvider.panelRowsAreWhole(panelRows), "A panel record that does not parse, or a tab with no conversation id, is not whole")
let badIDs = [#"{"sessionID":42}"#, #"{"sessionID":null}"#, #"{"sessionID":""}"#, #"{"sessionID":"../x"}"#]
expect(badIDs.allSatisfy { state in
    let value = String(decoding: try! JSONSerialization.data(withJSONObject: ["webviewState": state]), as: UTF8.self)
    return !ClaudeProvider.panelRowsAreWhole([["key": "memento/webviewView.claudeVSCodeSidebar", "value": value]])
} && !ClaudeProvider.panelRowsAreWhole([["key": "Anthropic.claude-code", "value": #"{"panelTabSessions":[{"sessionId":7}]}"#]])
  && !ClaudeProvider.panelRowsAreWhole([["key": "Anthropic.claude-code", "value": #"{"panelTabSessions":[{"sessionId":"sess-new"},{"sessionId":""}]}"#]])
  && ClaudeProvider.panelRowsAreWhole([["key": "memento/webviewView.claudeVSCodeSidebar", "value": #"{"webviewState":"{}"}"#]]),
       "A view whose conversation id is there but not a well-formed id is not whole; a view with none is")
let strayEntry = leftHome.appending(path: "Library/Application Support/Code/User/workspaceStorage/w1/state.vscdb")
var strayDB: OpaquePointer?
if sqlite3_open(strayEntry.path, &strayDB) == SQLITE_OK {
    sqlite3_exec(strayDB, "insert into ItemTable values ('Anthropic.claude-code', '{\"panelTabSessions\":[{\"title\":\"t\"}]}')", nil, nil, nil)
    sqlite3_close(strayDB)
}
try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: strayEntry.path)
expect(scanLeftovers().lingering.isEmpty, "A malformed panel record ends nothing")
// A second view in the same store naming a conversation whose id is not well formed,
// beside a readable one that still names a conversation: nothing is ended.
writePanels(sidebar: "sess-new")
var unparsedDB: OpaquePointer?
if sqlite3_open(strayEntry.path, &unparsedDB) == SQLITE_OK {
    sqlite3_exec(unparsedDB, #"insert into ItemTable values ('memento/webviewView.claudeVSCodeSidebar', '{"webviewState":"{\"sessionID\":12}"}')"#, nil, nil, nil)
    sqlite3_close(unparsedDB)
}
try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: strayEntry.path)
expect(scanLeftovers().lingering.isEmpty, "A view whose conversation id does not parse ends nothing, even beside one that does")
writePanels(sidebar: "sess-new")
let dueAgain = scanLeftovers().lingering.first
expect(dueAgain?.pid == 100, "With everything readable again, the process is due once more")
// The record's date is the one its contents were read at, so a later write marking
// the session busy never becomes the date the signal checks against.
let recordFile = leftRegistry.appending(path: "100.json")
expect(dueAgain?.evidence.first { $0.key.hasSuffix("/sessions/100.json") }?.value == LingeringProcess.modificationDate(of: recordFile.path) && ClaudeProvider.readRecord(recordFile)?.process.recordModified == LingeringProcess.modificationDate(of: recordFile.path),
       "The registry record's date is taken with its contents")
if let dueAgain {
    try? Data().write(to: leftStorage.appending(path: "state.vscdb-wal"))
    expect(!dueAgain.isUnchanged, "A log appearing beside the editor state after the scan counts as a change")
    try? FileManager.default.removeItem(at: leftStorage.appending(path: "state.vscdb-wal"))
    expect(dueAgain.isUnchanged, "With the log gone again, the evidence is as it was")
    // A window opened on the folder since the scan adds an entry to the editor's storage.
    let newWindow = leftStorage.deletingLastPathComponent().appending(path: "w-new", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: newWindow, withIntermediateDirectories: true)
    try? FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(7)], ofItemAtPath: leftStorage.deletingLastPathComponent().path)
    expect(!dueAgain.isUnchanged, "A new workspace entry after the scan counts as a change")
    try? FileManager.default.removeItem(at: newWindow)
    // The storage folder's new date taken as seen, so the record below is the only
    // change left: a date set back by hand loses precision and would never match.
    let storageFolder = leftStorage.deletingLastPathComponent().path
    var settled = dueAgain.evidence
    settled[storageFolder] = LingeringProcess.modificationDate(of: storageFolder) ?? .distantPast
    let undone = LingeringProcess(pid: dueAgain.pid, parentPID: dueAgain.parentPID, startTime: dueAgain.startTime, sessionID: dueAgain.sessionID, workspace: dueAgain.workspace, quietSince: dueAgain.quietSince, evidence: settled)
    expect(dueAgain.evidence[storageFolder] != nil && undone.isUnchanged, "With the new entry gone and its folder taken as it is now, nothing else has changed")
    writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "busy", updated: "2026-08-30T10:01:05Z")
    try? FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(5)], ofItemAtPath: recordFile.path)
    expect(!dueAgain.isUnchanged && !undone.isUnchanged, "A registry record rewritten after the scan counts as a change")
    writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
}
expect(scanLeftovers().lingering.map(\.pid) == [100], "And due once more after")
// Anything else that shows the session in use when the scan begins: a lifecycle
// event or status line for it, or a listing of it as a background session.
@MainActor func scanLeftovers(heard: [BridgeMessage], listed: [AgentSession] = []) -> DashboardSnapshot {
    var evidence = SessionEvidenceStore()
    for message in heard { evidence.ingest(message, receivedAt: leftNow.addingTimeInterval(-60)) }
    return scanned(leftScanner, .init(settings: endingOn, table: leftTable, now: leftNow, evidence: evidence, listed: listed))
}
@MainActor func leftHook(_ event: String, _ extra: [String: BridgeMessage.Field] = [:]) -> BridgeMessage {
    var fields: [String: BridgeMessage.Field] = ["hook_event_name": .text(event), "session_id": .text("sess-old")]
    fields.merge(extra) { _, new in new }
    return BridgeMessage(kind: .hook, home: leftHome.appending(path: ".claude").path, sentAt: leftNow.addingTimeInterval(-60), fields: fields)
}
let leftLine = BridgeMessage(kind: .statusline, home: leftHome.appending(path: ".claude").path, sentAt: leftNow.addingTimeInterval(-60), fields: ["session_id": .text("sess-old"), "model.display_name": .text("Opus")])
expect(scanLeftovers(heard: [leftHook("PermissionRequest")]).lingering.isEmpty, "A session with a permission prompt heard before the scan is not ended")
expect(scanLeftovers(heard: [leftHook("UserPromptSubmit")]).lingering.isEmpty, "A session heard to be working before the scan is not ended")
expect(scanLeftovers(heard: [leftHook("Stop", ["background_tasks": .number(1)])]).lingering.isEmpty, "A session that left background work running is not ended")
expect(scanLeftovers(heard: [leftLine]).lingering.isEmpty, "A session with a status line drawn recently is not ended")
let listedOld = AgentSession(id: "claude:sess-old", providerID: "claude", cwd: "/Users/test/work/claude-app", lastActive: leftNow, state: .working, model: nil, branch: nil, gauges: [], completionSignal: false)
expect(scanLeftovers(heard: [], listed: [listedOld]).lingering.isEmpty, "A session listed as a background session is not ended")
expect(scanLeftovers(heard: [leftHook("Stop")]).lingering.map(\.pid) == [100], "A session heard to have finished its turn is still due")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "waiting", updated: "2026-08-30T10:01:05Z")
expect(scanLeftovers().lingering.isEmpty, "A session its own record calls waiting is not ended")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
expect(scanLeftovers().lingering.map(\.pid) == [100], "Due again with the record idle")
// A record with no start time cannot tell its process from a later one given the
// same pid: it still links the session for the card, but never for ending.
writeRecord(pid: 100, session: "sess-old", started: nil, status: "idle", updated: "2026-08-30T10:01:05Z")
let startless = scanLeftovers()
expect(startless.lingering.isEmpty && startless.running.contains { $0.process.pid == 100 }, "A process whose record has no start time is listed as running but never due to be ended")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
expect(scanLeftovers().lingering.first.map { $0.record?.lastPathComponent == "100.json" && $0.recordedStart == date("2026-08-30T09:00:01Z") } == true,
       "A process due to be ended carries its record and the start time read from it, to check again before the signal")
var patient = endingOn
patient.advanced.lingeringQuiet = 2 * 3600
expect(scanLeftovers(patient).lingering.isEmpty, "A process quiet for less than the wait is left running")
let commandRunning = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z", executing: true), windowProcess(200, started: "2026-08-30T10:30:00Z")]))
expect(commandRunning.lingering.isEmpty, "A process running a command is left running")
expect(commandRunning.openSessions(for: "claude", now: leftNow).contains { $0.processIdentifier == 100 }, "A process running a command is never folded away")
// Inside a slow call it reads as waiting, which is not idle, so a newer sibling does
// not fold it away. A fresh scanner: the shared one would read the rewrite as appended.
try? Data(([
    #"{"type":"user","cwd":"/Users/test/work/claude-app","sessionId":"sess-old","timestamp":"2026-08-30T11:15:00Z","entrypoint":"claude-vscode","message":{"content":"fetch it"}}"#,
    #"{"type":"assistant","cwd":"/Users/test/work/claude-app","sessionId":"sess-old","timestamp":"2026-08-30T11:20:00Z","message":{"model":"claude-sonnet-4","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_slow","name":"WebFetch"}],"usage":{"input_tokens":10}}}"#
].joined(separator: "\n") + "\n").utf8).write(to: leftProjects.appending(path: "sess-old.jsonl"))
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "busy", updated: "2026-08-30T11:20:00Z")
let slowTable = ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z"), windowProcess(400, started: "2026-08-30T11:25:00Z")])
let slowCall = scanned(SessionScanner(home: leftHome, plugins: [ClaudeProvider()]), .init(settings: endingOn, table: slowTable, now: leftNow))
expect(slowCall.sessions.first { $0.id == "claude:sess-old" }.map { $0.state == .waiting && $0.processIdentifier == 100 } == true, "A session inside a slow call is not folded away as superseded")
writeTranscript("sess-old", start: "2026-08-30T10:00:00Z", end: "2026-08-30T10:01:00Z")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
let withTerminal = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z", tty: "/dev/ttys003"), windowProcess(200, started: "2026-08-30T10:30:00Z")]))
expect(withTerminal.lingering.isEmpty, "A process with a terminal is never ended")
expect(withTerminal.openSessions(for: "claude", now: leftNow).contains { $0.processIdentifier == 100 }, "A process with a terminal is never folded away")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "busy", updated: "2026-08-30T10:01:05Z")
expect(scanLeftovers().lingering.isEmpty, "A process the harness calls busy is left running")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
writePanels(sidebar: "sess-new", tabs: ["sess-old"])
let shownInTab = scanLeftovers()
expect(shownInTab.lingering.isEmpty && shownInTab.openSessions(for: "claude", now: leftNow).count == 2, "A conversation open in a tab is neither ended nor folded away")
writePanels(sidebar: "sess-old")
let switchedBack = scanLeftovers()
expect(switchedBack.openSessions(for: "claude", now: leftNow).map(\.processIdentifier) == [100], "The newer conversation a panel switched back from is folded away")
expect(switchedBack.lingering.isEmpty, "A conversation folded away by the editor's state alone is never ended")
try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T11:00:00Z")], ofItemAtPath: leftStorage.appending(path: "state.vscdb").path)
expect(scanLeftovers().openSessions(for: "claude", now: leftNow).count == 2, "Editor state saved before a conversation's last record does not fold it away")
writePanels(sidebar: "sess-old")
// Two editors on the folder: the older save stands, so one that has not saved since
// its panel moved is not outvoted.
let secondEditorStorage = leftHome.appending(path: "Library/Application Support/Cursor/User/workspaceStorage/w2", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: secondEditorStorage, withIntermediateDirectories: true)
try? FileManager.default.copyItem(at: leftStorage.appending(path: "workspace.json"), to: secondEditorStorage.appending(path: "workspace.json"))
try? FileManager.default.copyItem(at: leftStorage.appending(path: "state.vscdb"), to: secondEditorStorage.appending(path: "state.vscdb"))
try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T10:00:00Z")], ofItemAtPath: leftStorage.appending(path: "state.vscdb").path)
try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T11:00:00Z")], ofItemAtPath: secondEditorStorage.appending(path: "state.vscdb").path)
expect(ClaudeProvider().sessionsOnScreen(workspace: "/Users/test/work/claude-app", home: leftHome)?.savedAt == date("2026-08-30T10:00:00Z"), "Across editors, the oldest save of a folder's state stands")
try? FileManager.default.removeItem(at: leftHome.appending(path: "Library/Application Support/Cursor", directoryHint: .isDirectory))
writePanels(sidebar: "sess-old")
// Forked mid-turn: the chat left behind ends on a prompt, which reads as working,
// while the harness itself calls it idle.
try? Data((#"{"type":"user","cwd":"/Users/test/work/claude-app","sessionId":"sess-new","timestamp":"2026-08-30T11:25:00Z","entrypoint":"claude-vscode","message":{"content":"one more thing"}}"# + "\n").utf8).write(to: leftProjects.appending(path: "sess-new.jsonl"))
expect(scanLeftovers().openSessions(for: "claude", now: leftNow).map(\.processIdentifier) == [100], "A chat the harness calls idle is folded away off screen, though its transcript reads as working")
writeRecord(pid: 200, session: "sess-new", started: "2026-08-30T10:30:01Z", status: "busy", updated: "2026-08-30T11:25:00Z")
expect(scanLeftovers().openSessions(for: "claude", now: leftNow).count == 2, "One the harness calls busy stays")
// The harness may call a chat idle while an agent it launched still runs; that chat
// is still working and stays.
let launched = [
    #"{"type":"user","cwd":"/Users/test/work/claude-app","sessionId":"sess-new","timestamp":"2026-08-30T11:20:00Z","entrypoint":"claude-vscode","message":{"content":[{"type":"tool_result","content":"Async agent launched successfully. agentId: agentbg001"}]}}"#,
    #"{"type":"assistant","cwd":"/Users/test/work/claude-app","sessionId":"sess-new","timestamp":"2026-08-30T11:20:05Z","message":{"model":"claude-sonnet-4","stop_reason":"end_turn","usage":{"input_tokens":10}}}"#
].joined(separator: "\n") + "\n"
try? Data(launched.utf8).write(to: leftProjects.appending(path: "sess-new.jsonl"))
let backgroundAgents = leftProjects.appending(path: "sess-new/subagents", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: backgroundAgents, withIntermediateDirectories: true)
try? Data((#"{"type":"user","timestamp":"2026-08-30T11:28:00Z","message":{"content":[{"type":"tool_result","tool_use_id":"t9","content":"ok"}]}}"# + "\n").utf8).write(to: backgroundAgents.appending(path: "agent-agentbg001.jsonl"))
writeRecord(pid: 200, session: "sess-new", started: "2026-08-30T10:30:01Z", status: "idle", updated: "2026-08-30T11:20:05Z")
// A fresh scanner: the shared one would fold the rewritten transcript in as appended bytes.
let withAgent = scanned(SessionScanner(home: leftHome, plugins: [ClaudeProvider()]), .init(settings: endingOn, table: leftTable, now: leftNow))
expect(withAgent.openSessions(for: "claude", now: leftNow).contains { $0.processIdentifier == 200 }, "A chat with an agent still running is not folded away, whatever the harness says")
try? FileManager.default.removeItem(at: leftProjects.appending(path: "sess-new", directoryHint: .isDirectory))
writeTranscript("sess-new", start: "2026-08-30T10:31:00Z", end: "2026-08-30T11:20:00Z")
writeRecord(pid: 200, session: "sess-new", started: "2026-08-30T10:30:01Z", status: "idle", updated: "2026-08-30T11:20:05Z")
// A permission prompt writes nothing to the transcript; the harness's own record
// says so, and that is enough to show the session as waiting, on screen or not.
// Off screen and superseded, but asking: a prompt is the plainest sign it is open.
writePanels(sidebar: "sess-new")
let oldStarted = Int(date("2026-08-30T09:00:01Z").timeIntervalSince1970 * 1000)
try? Data(#"{"pid":100,"sessionId":"sess-old","startedAt":\#(oldStarted),"status":"waiting","waitingFor":"permission prompt"}"#.utf8).write(to: leftRegistry.appending(path: "100.json"))
let askingOffScreen = scanLeftovers()
expect(askingOffScreen.openSessions(for: "claude", now: leftNow).first { $0.processIdentifier == 100 }?.state == .waiting && askingOffScreen.lingering.isEmpty, "A superseded session with a prompt open is neither folded away nor ended")
writeRecord(pid: 100, session: "sess-old", started: "2026-08-30T09:00:01Z", status: "idle", updated: "2026-08-30T10:01:05Z")
writePanels(sidebar: "sess-old")
let promptStarted = Int(date("2026-08-30T10:30:01Z").timeIntervalSince1970 * 1000)
try? Data(#"{"pid":200,"sessionId":"sess-new","startedAt":\#(promptStarted),"status":"waiting","waitingFor":"permission prompt"}"#.utf8).write(to: leftRegistry.appending(path: "200.json"))
let prompted = scanLeftovers().openSessions(for: "claude", now: leftNow).first { $0.processIdentifier == 200 }
expect(prompted?.state == .waiting && prompted?.attention == "permission prompt", "A permission prompt the harness records shows the session as waiting at once")
var promptTracker = CompletionTracker()
if var calm = prompted {
    calm.state = .idle
    calm.attention = nil
    _ = promptTracker.ingest([calm])
    _ = promptTracker.ingest([calm])
    expect(promptTracker.ingest([prompted!]).first?.kind == .waiting, "It raises the waiting notice on the first scan that sees it")
    var shifted = prompted!
    shifted.pendingCalls.append(PendingCall(id: "toolu_sub", name: "Bash", issuedAt: leftNow))
    expect(promptTracker.ingest([shifted]).isEmpty, "The same prompt raises no second notice while its open calls change")
    // Approved, and the tool runs on inside the same call, still reading as waiting.
    var approved = shifted
    approved.attention = nil
    expect(promptTracker.ingest([approved]).isEmpty && promptTracker.ingest([approved]).isEmpty, "The call an answered prompt held open raises no second notice")
}
writeRecord(pid: 200, session: "sess-new", started: "2026-08-30T10:30:01Z", status: "idle", updated: "2026-08-30T11:20:05Z")
expect(ClaudeProvider.sessionProcess(from: Data(#"{"pid":1,"sessionId":"s","status":"waiting"}"#.utf8))?.process.waitingFor == "input needed", "A waiting record with no reason still waits")
// Reopened in a second process: the newest live record links the session, an older
// live one is listed as running, and a newer dead one is ignored.
writeRecord(pid: 300, session: "sess-old", started: "2026-08-30T11:00:01Z", status: "idle", updated: "2026-08-30T11:00:05Z")
let reopenedDead = scanLeftovers()
expect(reopenedDead.sessions.first { $0.id == "claude:sess-old" }?.processIdentifier == 100, "A newer record whose process has exited does not take the link")
let bothLive = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z"), windowProcess(300, started: "2026-08-30T11:00:00Z")]))
expect(bothLive.running.filter { $0.session.id == "claude:sess-old" }.map(\.process.pid).sorted() == [100, 300], "Both live processes of a reopened conversation are listed as running")
expect(bothLive.running.first { $0.process.pid == 100 }?.session.state == .idle, "The older process of a reopened conversation is shown as idle, not as the newer one's state")
let resumedInTerminal = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z", tty: "/dev/ttys004"), windowProcess(200, started: "2026-08-30T10:30:00Z"), windowProcess(300, started: "2026-08-30T11:00:00Z")]))
expect(!resumedInTerminal.running.contains { $0.process.pid == 100 }, "An older process with a terminal is not offered for ending as a duplicate")
// The reviewer's case: the older process is left off the running list, so the list
// shows one process for the session. The scan still says it had two, and the gate
// does not place it.
let resumedSession = resumedInTerminal.sessions.first { $0.id == "claude:sess-old" }
expect(resumedInTerminal.sharedSessions == ["claude:sess-old"] && bothLive.sharedSessions == ["claude:sess-old"] && reopenedDead.sharedSessions.isEmpty,
       "A session with two live processes is marked as such by the scan, before any is left off the running list; one with a single live process is not")
expect(resumedInTerminal.running.filter { $0.session.id == "claude:sess-old" }.count == 1
       && resumedSession.map { ApprovalGate.process(for: $0, running: resumedInTerminal.running, shared: resumedInTerminal.sharedSessions) } == .some(nil),
       "A resumed session whose older process is in a terminal is not placed by the one process the running list shows")
try? FileManager.default.removeItem(at: leftRegistry.appending(path: "300.json"))
// One login found twice, through a link to it among the extra homes: each record is
// read twice for one process, and one process is not two.
let aliasHome = leftHome.appending(path: "claude-alias")
try? FileManager.default.createSymbolicLink(at: aliasHome, withDestinationURL: leftHome.appending(path: ".claude"))
var aliased = endingOn
aliased.update("claude") { $0.extraHomes = [aliasHome.path] }
let throughAlias = scanned(SessionScanner(home: leftHome, plugins: [ClaudeProvider()]), .init(settings: aliased, table: leftTable, now: leftNow))
expect(throughAlias.accounts.filter { $0.providerID == "claude" }.count == 2 && throughAlias.sessions.contains { $0.processIdentifier == 100 } && throughAlias.sharedSessions.isEmpty,
       "A session found through two logins that are one folder, with one live process, is not taken as shared")
// The same, with the session reopened in a second process: the older one is listed
// once, not once per login it was found through.
writeRecord(pid: 300, session: "sess-old", started: "2026-08-30T11:00:01Z", status: "idle", updated: "2026-08-30T11:00:05Z")
let twoThroughAlias = scanned(SessionScanner(home: leftHome, plugins: [ClaudeProvider()]), .init(
    settings: aliased,
    table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z"), windowProcess(300, started: "2026-08-30T11:00:00Z")]),
    now: leftNow
))
expect(twoThroughAlias.running.filter { $0.session.id == "claude:sess-old" }.map(\.process.pid).sorted() == [100, 300] && twoThroughAlias.sharedSessions == ["claude:sess-old"],
       "A session with two live processes, found through two logins that are one folder, lists each process once")
try? FileManager.default.removeItem(at: leftRegistry.appending(path: "300.json"))
try? FileManager.default.removeItem(at: aliasHome)
// A fork's transcript opens on a compaction written in a subfolder; its process runs
// in the folder the session started in, which names it.
let forkProjects = leftHome.appending(path: ".claude/projects/-Users-test-work-claude-app", directoryHint: .isDirectory)
try? Data((#"{"type":"system","subtype":"compact_boundary","cwd":"/Users/test/work/claude-app/storefront","sessionId":"sess-fork","timestamp":"2026-08-30T11:29:00Z","entrypoint":"claude-vscode"}"# + "\n").utf8).write(to: forkProjects.appending(path: "sess-fork.jsonl"))
writeRecord(pid: 400, session: "sess-fork", started: "2026-08-30T11:00:01Z", status: "idle", updated: "2026-08-30T11:29:05Z")
let forkScan = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z"), windowProcess(400, started: "2026-08-30T11:00:00Z")]))
expect(forkScan.sessions.first { $0.id == "claude:sess-fork" }?.workspaceName == "claude-app", "A fork is named after the folder its process runs in, not the one its transcript opens in")
try? FileManager.default.removeItem(at: forkProjects.appending(path: "sess-fork.jsonl"))
try? FileManager.default.removeItem(at: leftRegistry.appending(path: "400.json"))
// A chat resumed after its project folder was moved opens on records that name the
// old folder. Its transcript is filed under the new one, where its process runs.
let movedProjects = leftHome.appending(path: ".claude/projects/-Users-test-work-new-home", directoryHint: .isDirectory)
let strayProjects = leftHome.appending(path: ".claude/projects/-Users-test-work-old-place", directoryHint: .isDirectory)
for directory in [movedProjects, strayProjects] { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
@MainActor func writeOldPlaceTranscript(_ id: String, in projects: URL) {
    let line = #"{"type":"user","cwd":"/Users/test/work/old place","sessionId":"\#(id)","timestamp":"2026-08-30T11:29:00Z","entrypoint":"claude-vscode"}"#
    try? Data((line + "\n").utf8).write(to: projects.appending(path: "\(id).jsonl"))
}
@MainActor func newHomeProcess(_ pid: Int32) -> AgentProcess {
    AgentProcess(pid: pid, parentPID: 500, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: "/Users/test/work/new-home", tty: nil, accountHome: nil, isExecuting: false, startTime: date("2026-08-30T11:00:00Z"))
}
writeOldPlaceTranscript("sess-moved", in: movedProjects)
writeOldPlaceTranscript("sess-stray", in: strayProjects)
writeRecord(pid: 600, session: "sess-moved", started: "2026-08-30T11:00:01Z", status: "idle", updated: "2026-08-30T11:29:05Z")
writeRecord(pid: 610, session: "sess-stray", started: "2026-08-30T11:00:01Z", status: "idle", updated: "2026-08-30T11:29:05Z")
let movedScan = scanLeftovers(table: ProcessTable(processes: [windowProcess(100, started: "2026-08-30T09:00:00Z"), windowProcess(200, started: "2026-08-30T10:30:00Z"), newHomeProcess(600), newHomeProcess(610)]))
expect(movedScan.sessions.first { $0.id == "claude:sess-moved" }?.cwd == "/Users/test/work/new-home", "A chat resumed after its folder was moved is listed under the folder its process runs in")
expect(movedScan.sessions.first { $0.id == "claude:sess-stray" }?.cwd == "/Users/test/work/old place", "A transcript filed under another folder than its process keeps the folder it names")
expect(ClaudeProvider().files(URL(fileURLWithPath: "/h/.claude/projects/-Users-test-Desktop-shared-drive-side-project/a.jsonl"), under: "/Users/test/Desktop/shared_drive/side-project"), "A project folder's name has every character but ASCII letters and digits as a hyphen")
expect(!ClaudeProvider().files(URL(fileURLWithPath: "/h/.claude/projects/-Users-test-Desktop-shared-drive-side-project/a.jsonl"), under: "/Users/test/Desktop/shared_drive/Work_folder/other place"), "A transcript is not filed under a folder with another name")
try? FileManager.default.removeItem(at: movedProjects.appending(path: "sess-moved.jsonl"))
try? FileManager.default.removeItem(at: strayProjects.appending(path: "sess-stray.jsonl"))
try? FileManager.default.removeItem(at: leftRegistry.appending(path: "600.json"))
try? FileManager.default.removeItem(at: leftRegistry.appending(path: "610.json"))
// A running session older than every transcript the walk keeps is still read.
let fillerProjects = leftHome.appending(path: ".claude/projects/-Users-test-work-filler", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: fillerProjects, withIntermediateDirectories: true)
for index in 0..<90 {
    let file = fillerProjects.appending(path: "filler-\(index).jsonl")
    try? Data((#"{"type":"user","cwd":"/Users/test/work/filler","timestamp":"2026-08-30T11:29:00Z","message":{"content":"x"}}"# + "\n").utf8).write(to: file)
}
expect(scanLeftovers().running.contains { $0.process.pid == 100 }, "A running session older than the newest transcripts is still listed")
// An old copy of that running session's transcript, under the same name in another
// folder, is kept by the walk too; it must not make a second session with the same id.
let copiedLog = fillerProjects.appending(path: "sess-old.jsonl")
try? FileManager.default.copyItem(at: leftProjects.appending(path: "sess-old.jsonl"), to: copiedLog)
try? FileManager.default.setAttributes([.modificationDate: date("2026-08-01T00:00:00Z")], ofItemAtPath: copiedLog.path)
let withCopy = scanLeftovers()
expect(withCopy.sessions.filter { $0.id == "claude:sess-old" }.count == 1, "A transcript name in two folders is one session, the newer")
var repeatTracker = CompletionTracker()
_ = repeatTracker.ingest(withCopy.sessions + withCopy.sessions)
expect(repeatTracker.ingest(withCopy.sessions + withCopy.sessions).isEmpty, "Notices survive a repeated session id")
try? FileManager.default.removeItem(at: fillerProjects)
// A record caught mid-rewrite is read again; one that stays torn, or is not a record, is skipped.
let tornRecord = leftRegistry.appending(path: "torn.json")
try? Data(#"{"pid":7,"sessionId":"#.utf8).write(to: tornRecord)
let tornStart = Date.now
expect(ClaudeProvider.readRecord(tornRecord) == nil && Date.now.timeIntervalSince(tornStart) >= 0.025, "A record that stays half-written is read again, then skipped")
try? Data(#"{"pid":7,"sessionId":"s7"}"#.utf8).write(to: tornRecord)
expect(ClaudeProvider.readRecord(tornRecord)?.sessionID == "s7", "A whole record is read at once")
try? Data(#"{"peerToken":"x"}"#.utf8).write(to: tornRecord)
expect(ClaudeProvider.readRecord(tornRecord) == nil, "A whole file that is not a record is skipped")
try? FileManager.default.removeItem(at: tornRecord)
expect(ClaudeProvider.sessionProcess(from: Data(#"{"pid":1,"sessionId":"s","status":"busy","waitingFor":"permission prompt"}"#.utf8))?.process.waitingFor == nil, "A reason left behind on a busy record is not a prompt")
try? FileManager.default.removeItem(at: leftStorage.appending(path: "state.vscdb"))
let unreadable = scanLeftovers()
expect(unreadable.lingering.isEmpty, "With no editor state to read, nothing is ended")
expect(unreadable.openSessions(for: "claude", now: leftNow).count == 1, "Without it the superseded process is still folded away")
let ours = ProcessInfoReader.parentPID(of: getpid()) ?? 0
expect(!LingeringProcess(pid: getpid(), parentPID: ours, startTime: .distantPast, sessionID: "s", workspace: "/", quietSince: .distantPast).end(), "A pid whose start time has moved is not signalled")
expect(!windowProcess(getpid(), started: "2026-08-30T09:00:00Z").end(force: true), "Ending a session's process checks it is still that process")
expect(!AgentProcess(pid: getpid(), parentPID: ours, providerID: "claude", executablePath: "", workingDirectory: "/", tty: nil, accountHome: nil, isExecuting: false).end(), "A process with no known start time is never signalled")
expect((ProcessInfoReader.memoryFootprint(of: getpid()) ?? 0) > 0, "A process's memory can be read")
// Claude Code's record for a test process, in a temp folder, and the process as the
// scan would judge it from that record.
let lingerRecords = FileManager.default.temporaryDirectory.appending(path: "agentnotch-records-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: lingerRecords, withIntermediateDirectories: true)
@Sendable @discardableResult nonisolated func testRecord(_ pid: Int32, started: Date?, status: String = "idle", in folder: URL) -> URL {
    let file = folder.appending(path: "\(pid).json")
    let start = started.map { #""startedAt":\#(Int(($0.timeIntervalSince1970 * 1000).rounded())),"# } ?? ""
    try? Data(#"{"pid":\#(pid),"sessionId":"s",\#(start)"status":"\#(status)","updatedAt":1000}"#.utf8).write(to: file)
    return file
}
@MainActor func judgedProcess(_ pid: Int32, started: Date, evidence: [String: Date]) -> LingeringProcess {
    let record = testRecord(pid, started: started, in: lingerRecords)
    return LingeringProcess(pid: pid, parentPID: getpid(), startTime: started, sessionID: "s", workspace: "/", quietSince: .distantPast, evidence: evidence, record: record, recordedStart: ClaudeProvider.readRecord(record)?.process.startedAt)
}
// Ending a process signals that one process and nothing beside it.
@MainActor func sleeper() -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try? process.run()
    return process
}
let target = sleeper(), bystander = sleeper()
if let started = ProcessInfoReader.startTime(of: target.processIdentifier) {
    let process = AgentProcess(pid: target.processIdentifier, parentPID: getpid(), providerID: "claude", executablePath: "/bin/sleep", workingDirectory: "/", tty: nil, accountHome: nil, isExecuting: false, startTime: started)
    expect(process.end(), "A live process is signalled")
    target.waitUntilExit()
    expect(target.terminationReason == .uncaughtSignal && target.terminationStatus == SIGTERM, "It exits on SIGTERM")
    expect(bystander.isRunning, "A process beside it is left running")
} else {
    expect(false, "The test processes start")
}
bystander.terminate()
// Automatic ending checks, right before the signal, that the files the session was
// judged idle on are as the scan saw them.
let evidenceFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-evidence-\(UUID().uuidString).jsonl")
try? Data("{}\n".utf8).write(to: evidenceFile)
let waking = sleeper()
if let started = ProcessInfoReader.startTime(of: waking.processIdentifier), let seen = LingeringProcess.modificationDate(of: evidenceFile.path) {
    let judged = judgedProcess(waking.processIdentifier, started: started, evidence: [evidenceFile.path: seen])
    try? FileManager.default.setAttributes([.modificationDate: seen.addingTimeInterval(5)], ofItemAtPath: evidenceFile.path)
    expect(!judged.end() && waking.isRunning, "A lingering process whose transcript moved after the scan is not signalled")
    let rejudged = judgedProcess(waking.processIdentifier, started: started, evidence: [evidenceFile.path: LingeringProcess.modificationDate(of: evidenceFile.path) ?? .distantPast])
    expect(rejudged.end(), "One whose files are as the scan saw them is")
    waking.waitUntilExit()
} else {
    expect(false, "The evidence test process starts")
}
if waking.isRunning { waking.terminate() }
// Whether the app now hears the session in use, asked off the main thread as the
// app does, and only then the record, file and shell checks. `meanwhile` runs inside
// that wait, as a session waking up while the app is asked would.
final class EndOutcome: @unchecked Sendable { var ended = false, asked = false }
@MainActor func endUnless(_ process: LingeringProcess, inUse: Bool, meanwhile: @escaping @Sendable () -> Void = {}) -> (ended: Bool, asked: Bool) {
    let done = DispatchSemaphore(value: 0)
    let outcome = EndOutcome()
    Task.detached {
        outcome.ended = await process.end(unlessInUse: {
            outcome.asked = true
            meanwhile()
            return inUse
        })
        done.signal()
    }
    done.wait()
    return (outcome.ended, outcome.asked)
}
let askedFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-evidence-\(UUID().uuidString).jsonl")
try? Data("{}\n".utf8).write(to: askedFile)
let inUseTarget = sleeper()
if let started = ProcessInfoReader.startTime(of: inUseTarget.processIdentifier), let seen = LingeringProcess.modificationDate(of: askedFile.path) {
    let judged = judgedProcess(inUseTarget.processIdentifier, started: started, evidence: [askedFile.path: seen])
    let kept = endUnless(judged, inUse: true)
    expect(!kept.ended && kept.asked && inUseTarget.isRunning, "A process whose session is heard in use right before the signal is not signalled")
    let touched = askedFile.path
    let woke = endUnless(judged, inUse: false, meanwhile: { try? FileManager.default.setAttributes([.modificationDate: seen.addingTimeInterval(5)], ofItemAtPath: touched) })
    expect(!woke.ended && woke.asked && inUseTarget.isRunning, "A file that moves while the app is asked ends nothing: the files are checked after the wait")
    let settledEvidence = [askedFile.path: LingeringProcess.modificationDate(of: askedFile.path) ?? .distantPast]
    // The record left out of the evidence here, so its own check is the one tested.
    let pid = inUseTarget.processIdentifier
    for (status, start, why) in [("busy", started as Date?, "rewritten busy"), ("idle", nil, "rewritten without its start time"), ("idle", started.addingTimeInterval(2), "rewritten with another start time")] {
        let rejudged = judgedProcess(pid, started: started, evidence: settledEvidence)
        let folder = lingerRecords
        let outcome = endUnless(rejudged, inUse: false, meanwhile: { testRecord(pid, started: start, status: status, in: folder) })
        expect(!outcome.ended && outcome.asked && inUseTarget.isRunning, "A record \(why) while the app is asked ends nothing")
    }
    testRecord(pid, started: nil, in: lingerRecords)
    let noStart = LingeringProcess(pid: pid, parentPID: getpid(), startTime: started, sessionID: "s", workspace: "/", quietSince: .distantPast, evidence: settledEvidence, record: lingerRecords.appending(path: "\(pid).json"), recordedStart: nil)
    expect(!noStart.end() && inUseTarget.isRunning, "A process whose record never had a start time is never signalled")
    let noRecord = LingeringProcess(pid: pid, parentPID: getpid(), startTime: started, sessionID: "s", workspace: "/", quietSince: .distantPast, evidence: settledEvidence)
    expect(!noRecord.end() && inUseTarget.isRunning, "Nor one with no record at all")
    let settled = judgedProcess(pid, started: started, evidence: settledEvidence)
    let ended = endUnless(settled, inUse: false)
    expect(ended.ended && ended.asked, "One heard idle, with its files as the scan saw them, is signalled")
    inUseTarget.waitUntilExit()
    // The check the app makes there.
    var heardBefore = SessionEvidenceStore()
    heardBefore.ingest(BridgeMessage(kind: .hook, home: "/h", sentAt: leftNow, fields: ["hook_event_name": .text("PermissionRequest"), "session_id": .text("s")]), receivedAt: leftNow)
    var heardStop = SessionEvidenceStore()
    heardStop.ingest(BridgeMessage(kind: .hook, home: "/h", sentAt: leftNow, fields: ["hook_event_name": .text("Stop"), "session_id": .text("s")]), receivedAt: leftNow)
    var heardAfter = heardStop
    heardAfter.ingest(BridgeMessage(kind: .hook, home: "/h", sentAt: leftNow.addingTimeInterval(1), fields: ["hook_event_name": .text("SessionStart"), "session_id": .text("s")]), receivedAt: leftNow)
    let listedS = AgentSession(id: "claude:s", providerID: "claude", cwd: "/", lastActive: leftNow, state: .idle, model: nil, branch: nil, gauges: [], completionSignal: false)
    expect(judged.isInUse(evidence: heardBefore, scanned: heardBefore, listed: [], now: leftNow)
           && judged.isInUse(evidence: heardAfter, scanned: heardStop, listed: [], now: leftNow)
           && judged.isInUse(evidence: heardStop, scanned: heardStop, listed: [listedS], now: leftNow)
           && !judged.isInUse(evidence: heardStop, scanned: heardStop, listed: [], now: leftNow),
           "Right before the signal, a prompt open since before the scan, anything new since it, or a background listing counts as in use")
} else {
    expect(false, "The in-use test process starts")
}
if inUseTarget.isRunning { inUseTarget.terminate() }
try? FileManager.default.removeItem(at: askedFile)
// Nor one with a shell under it right now: a command started since the scan.
let commandFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-evidence-\(UUID().uuidString).jsonl")
try? Data("{}\n".utf8).write(to: commandFile)
let busyParent = Process()
busyParent.executableURL = URL(fileURLWithPath: "/bin/sh")
busyParent.arguments = ["-c", "/bin/sh -c 'sleep 30; exit 0'; exit 0"]
try? busyParent.run()
usleep(300_000)
if let started = ProcessInfoReader.startTime(of: busyParent.processIdentifier), let seen = LingeringProcess.modificationDate(of: commandFile.path) {
    let judged = judgedProcess(busyParent.processIdentifier, started: started, evidence: [commandFile.path: seen])
    expect(ProcessInfoReader.runsShell(under: busyParent.processIdentifier) == true && !judged.end() && busyParent.isRunning, "A lingering process with a shell under it right before the signal is not signalled")
    expect(ProcessInfoReader.runsShell(under: busyParent.processIdentifier, commandOf: { _ in nil }) == nil
           && ProcessInfoReader.runsShell(under: busyParent.processIdentifier, commandOf: { _ in "sleep" }) == false,
           "A child whose details cannot be read makes the shell check unsure, never \"no shell\"")
} else {
    expect(false, "The command test process starts")
}
// Our own test child only; its sleep ends on its own.
if busyParent.isRunning { busyParent.terminate() }
try? FileManager.default.removeItem(at: commandFile)
try? FileManager.default.removeItem(at: lingerRecords)
// A live database is never read through `immutable=1` for this: here a writer holds
// it in exclusive mode with an update still in its log, which `immutable=1` misses.
let liveDB = FileManager.default.temporaryDirectory.appending(path: "agentnotch-live-\(UUID().uuidString).vscdb")
var writer: OpaquePointer?
if sqlite3_open(liveDB.path, &writer) == SQLITE_OK {
    sqlite3_exec(writer, "create table ItemTable (key text, value text); insert into ItemTable values ('k', 'old');", nil, nil, nil)
    sqlite3_exec(writer, "pragma locking_mode=exclusive; pragma journal_mode=wal; update ItemTable set value = 'new';", nil, nil, nil)
    let loose = SQLiteReader.rows(in: liveDB, sql: "select value from ItemTable")
    let strict = SQLiteReader.rows(in: liveDB, sql: "select value from ItemTable", allowImmutable: false)
    expect(strict == nil && loose?.first?["value"] != "new", "A database held by its writer reads as unreadable, never as its last checkpoint, when the answer is acted on")
    sqlite3_close(writer)
}
for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: liveDB.path + suffix) }
try? FileManager.default.removeItem(at: evidenceFile)
try? FileManager.default.removeItem(at: leftHome)

// MARK: Scans told what changed

// The watcher names the files that changed, and a scan told so checks those alone
// instead of walking every transcript folder. Paths are the file system's own
// spelling, `/private/var` and not `/var`, because that is how the watcher reports
// them and how a walk names what it finds.
let toldTemporary = realpath(NSTemporaryDirectory(), nil)
let toldHome = URL(fileURLWithPath: String(cString: toldTemporary!), isDirectory: true).appending(path: "agentnotch-told-\(UUID().uuidString)", directoryHint: .isDirectory)
free(toldTemporary)
let toldProjects = toldHome.appending(path: ".claude/projects", directoryHint: .isDirectory)
let toldFolder = toldProjects.appending(path: "-Users-test-work-told", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: toldFolder, withIntermediateDirectories: true)
@MainActor func writeTold(_ id: String, in folder: URL = toldFolder, minute: Int) -> URL {
    let file = folder.appending(path: "\(id).jsonl")
    let stamp = String(format: "2026-08-30T10:%02d:00Z", minute)
    let lines = [
        #"{"type":"user","cwd":"/Users/test/work/told","sessionId":"\#(id)","timestamp":"\#(stamp)","entrypoint":"claude-vscode"}"#,
        #"{"type":"assistant","cwd":"/Users/test/work/told","sessionId":"\#(id)","timestamp":"\#(stamp)","message":{"model":"claude-sonnet-4","stop_reason":"end_turn","usage":{"input_tokens":10}}}"#
    ]
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    try? FileManager.default.setAttributes([.modificationDate: date(stamp)], ofItemAtPath: file.path)
    return file
}
let toldScanner = SessionScanner(home: toldHome, plugins: [ClaudeProvider()])
@MainActor func toldScan(_ changed: [URL]?) -> [String] {
    scanned(toldScanner, .init(now: date("2026-08-30T11:00:00Z"), changedPaths: changed.map { Set($0.map(\.path)) })).sessions.map(\.id).sorted()
}
let toldFirst = writeTold("told-a", minute: 1)
expect(toldScan(nil) == ["claude:told-a"], "A scan told nothing walks the folder")
let toldSecond = writeTold("told-b", minute: 2)
expect(toldScan([]) == ["claude:told-a"], "A scan told that nothing changed does not walk it again")
expect(toldScan([toldSecond]) == ["claude:told-a", "claude:told-b"], "A new transcript the watcher names is found without a walk")
try? FileManager.default.removeItem(at: toldFirst)
expect(toldScan([toldFirst]) == ["claude:told-b"], "A transcript that is gone is dropped")
let toldAgent = writeTold("agent-1", in: toldFolder.appending(path: "told-b/subagents", directoryHint: .isDirectory), minute: 3)
expect(toldScan([toldAgent]) == ["claude:told-b"], "A subagent's transcript is no session, named or not")
let toldArriving = toldHome.appending(path: "elsewhere", directoryHint: .isDirectory)
_ = writeTold("told-c", in: toldArriving, minute: 4)
let toldArrived = toldProjects.appending(path: "-Users-test-work-arrived", directoryHint: .isDirectory)
try? FileManager.default.moveItem(at: toldArriving, to: toldArrived)
expect(toldScan([toldArrived]) == ["claude:told-b", "claude:told-c"], "A folder that arrives whole is walked, since only the folder is named")
_ = writeTold("told-d", minute: 5)
expect(toldScan([toldProjects]) == ["claude:told-b", "claude:told-c", "claude:told-d"], "The root named on its own means the watcher lost track, and the folder is walked")
_ = writeTold("told-e", minute: 6)
expect(toldScan(nil) == ["claude:told-b", "claude:told-c", "claude:told-d", "claude:told-e"], "The fallback scan finds what no one named")
try? FileManager.default.removeItem(at: toldHome)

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
for provider in [CodexProvider() as any ProviderPlugin, CursorProvider()] {
    let glyph = provider.glyphPathData
    let tokens = glyph.split(separator: " ")
    expect(glyph.hasPrefix("M") && tokens.contains("Z"), "\(provider.displayName) has a closed path")
    let numbers = tokens.compactMap { Double($0.trimmingCharacters(in: .letters)) }
    expect(!numbers.isEmpty && numbers.allSatisfy { (0...1).contains($0) }, "\(provider.displayName) glyph fits its ring")
}

for (id, label) in [("gpt-6.3-astra", "GPT-6.3 Astra"), ("claude-fable-5-2", "Fable 5.2"), ("claude-opus-5", "opus 5")] {
    let row = AgentSession(id: "sample", providerID: id.hasPrefix("gpt") ? "codex" : "claude",
        cwd: "/sample", lastActive: .now, state: .working, model: id, branch: nil, gauges: [], completionSignal: false)
    expect(row.shortModelName == label, "Show \(label) in the session list")
}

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

// A login whose refresh gets nothing keeps its last meters, marked as old.
struct StubUsagePlugin: ProviderPlugin {
    let expired: Set<String>
    var rejected: Set<String> = []
    var id: String { "stub" }
    var displayName: String { "Stub" }
    var glyphPathData: String { "" }
    var accent: RGBA { RGBA(0, 0, 0) }
    var processNames: Set<String> { [] }
    func accounts(context: ProviderContext) -> [ProviderAccount] { [] }
    func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] { [] }
    func makeFolder(context: ProviderContext) -> any TranscriptFolder { EmptyTranscriptFolder() }
    func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        expired.contains(account.name) ? .failure(.expired) : .success(CredentialToken(value: "t", accountID: nil, expiresAt: nil))
    }
    func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        if rejected.contains(account.name) { return .failed("sign in again", unauthorized: true) }
        return UsageOutcome(gauges: [UsageGauge(id: "quota", label: "Current session", percentage: 10, detail: "")])
    }
}
final class UsageBox: @unchecked Sendable { var value: [String: LiveUsage] = [:] }
/// One refresh by a fresh service, as after a relaunch: it restores the store first.
@MainActor func refreshedUsage(_ plugin: StubUsagePlugin, accounts: [ProviderAccount], store: URL, now: Date) -> [String: LiveUsage] {
    let done = DispatchSemaphore(value: 0)
    let result = UsageBox()
    Task.detached {
        let service = LiveUsageService(plugins: [plugin], storeDirectory: store)
        await service.restore(now: now)
        result.value = await service.refreshIfNeeded(accounts: accounts, now: now)
        done.signal()
    }
    done.wait()
    return result.value
}
let usageStore = FileManager.default.temporaryDirectory.appending(path: "agentnotch-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
let stubAccounts = ["a", "b"].map { ProviderAccount(providerID: "stub", id: "/\($0)", name: $0, home: URL(fileURLWithPath: "/\($0)")) }
let firstRound = Date.now
let answered = refreshedUsage(StubUsagePlugin(expired: []), accounts: stubAccounts, store: usageStore, now: firstRound)["stub"]
expect(answered?.gauges.count == 2 && answered?.stale == nil, "Logins that answer are not marked old")
let missed = refreshedUsage(StubUsagePlugin(expired: ["b"]), accounts: stubAccounts, store: usageStore, now: firstRound.addingTimeInterval(600))["stub"]
expect(missed?.gauges.compactMap(\.group).sorted() == ["a", "b"], "A login with an expired token keeps its last meters")
expect(missed?.stale?["/b"]?.since == firstRound && missed?.stale?["/b"]?.reason.contains("expired") == true && missed?.stale?["/a"] == nil, "They are marked old, with why and since when")
let onlyLogin = [stubAccounts[0]]
let soloStore = usageStore.appending(path: "solo", directoryHint: .isDirectory)
_ = refreshedUsage(StubUsagePlugin(expired: []), accounts: onlyLogin, store: soloStore, now: firstRound)
let revoked = refreshedUsage(StubUsagePlugin(expired: [], rejected: ["a"]), accounts: onlyLogin, store: soloStore, now: firstRound.addingTimeInterval(600))["stub"]
expect(revoked?.gauges.count == 1 && revoked?.stale?["/a"]?.reason == "sign in again", "A sole login whose token is rejected keeps its last meters, marked old")
try? FileManager.default.removeItem(at: usageStore)

// MARK: Credential reuse

// Claude Code's item is asked when it last changed, which needs no access to its
// data and raises no dialog; the copy this app keeps records the stamp it was taken
// at. The two together decide whether reading the item could return anything new.
let liveToken = CredentialToken(value: "t", accountID: nil, expiresAt: Date(timeIntervalSinceNow: 3_600))
let expiredToken = CredentialToken(value: "t", accountID: nil, expiresAt: Date(timeIntervalSinceNow: -60))
expect(ClaudeProvider.reuse(cached: nil, storedStamp: nil, sourceStamp: "1") == .readSource, "No copy means the item is read")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: "1") == .serveCached, "A live copy of an unchanged item is served")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: "2") == .readSource, "A live copy of an item that has changed is re-read")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: nil, sourceStamp: "2") == .readSource, "A live copy with no stamp of its own is not served: the item is read again")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: nil) == .readSource, "A live copy is not served when the item will not say when it changed")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: nil, sourceStamp: nil) == .readSource && ClaudeProvider.reuse(cached: expiredToken, storedStamp: nil, sourceStamp: "1") == .readSource,
       "Two unknown stamps are not taken as equal, and an expired copy with no stamp is not called unchanged")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: "1", sourceStamp: "1") == .expiredUnchanged, "An expired copy of an unchanged item is expired without a read")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: "1", sourceStamp: "2") == .readSource, "An expired copy of a changed item is re-read")
expect(ClaudeProvider.reuse(cached: expiredToken, storedStamp: nil, sourceStamp: nil) == .readSource, "An expired copy with nothing to compare is re-read")

// MARK: Usage service, one instance across rounds

/// What the stub logins below answer, changed between rounds by the checks.
final class StubLogins: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [String: CredentialFailure] = [:]
    private var rejected: Set<String> = []
    private var revisions: [String: String] = [:]
    private var reads: [String: Int] = [:]
    private var fetches: [String: Int] = [:]
    private var discards: [String: Int] = [:]
    private var revisionReads = 0
    private var readsWhileOff = 0
    private let requestStarted = DispatchSemaphore(value: 0)
    private var watched: UsageRequestsOff?
    private var turnsOffOnRead: [String: Set<String>] = [:]
    private var tokens: [String] = []
    private var active = 0
    private(set) var mostAtOnce = 0
    var delay: TimeInterval = 0

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func fail(_ id: String, _ failure: CredentialFailure?) { locked { failures[id] = failure } }
    func reject(_ id: String, _ on: Bool) { locked { if on { rejected.insert(id) } else { rejected.remove(id) } } }
    func setRevision(_ id: String, _ value: String?) { locked { revisions[id] = value } }
    func revision(_ id: String) -> String? {
        locked {
            revisionReads += 1
            return revisions[id]
        }
    }
    func revisionReadCount() -> Int { locked { revisionReads } }
    /// Counts credential reads made for a provider while `off` lists it, and, when a
    /// credential of the provider or login `trigger` is read, turns `then` off. A
    /// trigger of "fetch " and a login is that login's request going out.
    func watch(_ off: UsageRequestsOff, onReadOf trigger: String? = nil, turnOff then: Set<String> = []) {
        locked {
            watched = off
            if let trigger { turnsOffOnRead[trigger] = then }
        }
    }
    func readsWhileOffCount() -> Int { locked { readsWhileOff } }
    private var copies: [String: Int] = [:]
    func copyMade(_ id: String) { locked { copies[id, default: 0] += 1 } }
    func copiesMade(_ id: String) -> Int { locked { copies[id] ?? 0 } }
    /// When a credential of `trigger` is read, turns `off` off and on again.
    func flipOnRead(of trigger: String, _ off: UsageRequestsOff, provider: String) {
        locked { flips[trigger] = (off, provider) }
    }
    private var flips: [String: (UsageRequestsOff, String)] = [:]
    /// Returns once a request has gone out. Each request lets one wait through.
    func waitForRequest() { requestStarted.wait() }
    func credentialReads(_ id: String) -> Int { locked { reads[id] ?? 0 } }
    func fetchCount(_ id: String) -> Int { locked { fetches[id] ?? 0 } }
    func discard(_ id: String) { locked { discards[id, default: 0] += 1 } }
    func discardCount(_ id: String) -> Int { locked { discards[id] ?? 0 } }
    func tokensSeen() -> [String] { locked { tokens } }

    func credential(provider: String, account: String) -> Result<CredentialToken, CredentialFailure> {
        locked {
            reads[account, default: 0] += 1
            if watched?.current.contains(provider) == true { readsWhileOff += 1 }
            if let watched, let then = turnsOffOnRead[provider] ?? turnsOffOnRead[account] { watched.current = watched.current.union(then) }
            if let (off, flipped) = flips[account] {
                off.current = off.current.union([flipped])
                off.current = off.current.subtracting([flipped])
            }
            if let failure = failures[account] { return .failure(failure) }
            return .success(CredentialToken(value: "\(provider)|\(account)|\(revisions[account] ?? "")", accountID: nil, expiresAt: nil))
        }
    }

    func begin(_ account: String, token: String) -> (delay: TimeInterval, rejected: Bool) {
        requestStarted.signal()
        return locked {
            fetches[account, default: 0] += 1
            if let watched, let then = turnsOffOnRead["fetch \(account)"] { watched.current = watched.current.union(then) }
            tokens.append(token)
            active += 1
            mostAtOnce = max(mostAtOnce, active)
            return (delay, rejected.contains(account))
        }
    }

    func end() { locked { active -= 1 } }
}

struct LoginStub: ProviderPlugin {
    let id: String
    let logins: StubLogins
    var displayName: String { "Stub" }
    var glyphPathData: String { "" }
    var accent: RGBA { RGBA(0, 0, 0) }
    var processNames: Set<String> { [] }
    var usageRequestOffText: String { "usage request off" }
    func accounts(context: ProviderContext) -> [ProviderAccount] { [] }
    func transcriptRoots(for account: ProviderAccount, context: ProviderContext) -> [URL] { [] }
    func makeFolder(context: ProviderContext) -> any TranscriptFolder { EmptyTranscriptFolder() }
    func credentialRevision(for account: ProviderAccount) -> String? { logins.revision(account.id) }
    func discardAllCachedCredentials() { logins.discard(id) }
    func credential(for account: ProviderAccount) -> Result<CredentialToken, CredentialFailure> {
        logins.credential(provider: id, account: account.id)
    }
    func credential(for account: ProviderAccount, gate: UsageRequestGate) -> Result<CredentialToken, CredentialFailure> {
        let result = logins.credential(provider: id, account: account.id)
        gate.ifWanted { logins.copyMade(account.id) }
        return result
    }
    func fetchUsage(token: CredentialToken, account: ProviderAccount, session: URLSession) async -> UsageOutcome {
        let call = logins.begin(account.id, token: token.value)
        if call.delay > 0 { try? await Task.sleep(for: .seconds(call.delay)) }
        logins.end()
        if call.rejected { return .failed("sign in again", unauthorized: true) }
        return UsageOutcome(gauges: [UsageGauge(id: "quota", label: "Current session", percentage: 10, detail: "")])
    }
}

@MainActor func usageRound(_ service: LiveUsageService, _ accounts: [ProviderAccount], now: Date, minimumInterval: TimeInterval? = nil) -> [String: LiveUsage] {
    let done = DispatchSemaphore(value: 0)
    let result = UsageBox()
    Task.detached {
        result.value = await service.refreshIfNeeded(accounts: accounts, interval: 300, minimumInterval: minimumInterval, now: now)
        done.signal()
    }
    done.wait()
    return result.value
}

@MainActor func stubLogin(_ id: String, name: String? = nil, provider: String = "stub") -> ProviderAccount {
    ProviderAccount(providerID: provider, id: id, name: name ?? String(id.dropFirst()), home: URL(fileURLWithPath: id))
}

let usageStart = date("2026-12-01T09:00:00Z")
let loginA = stubLogin("/a"), loginB = stubLogin("/b")

// A login whose token is refused, beside one that answers, keeps its last meters.
let refusedLogins = StubLogins()
let refusedService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: refusedLogins)], storeDirectory: nil)
_ = usageRound(refusedService, [loginA, loginB], now: usageStart)
refusedLogins.reject("/b", true)
let refused = usageRound(refusedService, [loginA, loginB], now: usageStart.addingTimeInterval(600))["stub"]
expect(refused?.gauges.count == 2 && refused?.stale?["/b"]?.reason == "sign in again" && refused?.stale?["/a"] == nil, "A refused login beside one that answers keeps its last meters, marked old")
expect(refused?.gauges.first { $0.account == "/a" }?.readAt == usageStart.addingTimeInterval(600), "A meter that answered is stamped with the round it was read in")
expect(refused?.gauges.first { $0.account == "/b" }?.readAt == usageStart, "A kept meter keeps the time it was really read, so it is not forecast from as new")

// One that is not signed in keeps them too, and says so for as long as it lasts.
let signedOutLogins = StubLogins()
let signedOutService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: signedOutLogins)], storeDirectory: nil)
_ = usageRound(signedOutService, [loginA, loginB], now: usageStart)
// Signing out removes the stored credential, which moves its stamp.
signedOutLogins.fail("/b", .notSignedIn)
signedOutLogins.setRevision("/b", "missing")
let signedOut = usageRound(signedOutService, [loginA, loginB], now: usageStart.addingTimeInterval(600))["stub"]
expect(signedOut?.gauges.count == 2 && signedOut?.stale?["/b"]?.reason == "not signed in", "A login that is not signed in keeps its last meters, marked old")
let stillOut = usageRound(signedOutService, [loginA, loginB], now: usageStart.addingTimeInterval(1_200))["stub"]
expect(stillOut?.stale?["/b"]?.reason == "not signed in", "While its read is held back the reason is still that it is not signed in")

// A token held in memory is reused only on two known, equal revisions. With none to
// compare, the source is read again, and if that gives nothing the login keeps its
// last meters, marked old with why.
let unstampedLogins = StubLogins()
let unstampedService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: unstampedLogins)], storeDirectory: nil)
_ = usageRound(unstampedService, [loginA], now: usageStart)
_ = usageRound(unstampedService, [loginA], now: usageStart.addingTimeInterval(600))
expect(unstampedLogins.credentialReads("/a") == 2, "With no revision to compare, a held token is not reused: the credential is read again")
unstampedLogins.fail("/a", .denied)
let unstampedKept = usageRound(unstampedService, [loginA], now: usageStart.addingTimeInterval(1_200))["stub"]
expect(unstampedKept?.gauges.count == 1 && unstampedKept?.stale?["/a"]?.reason == "keychain access refused" && unstampedLogins.fetchCount("/a") == 2,
       "When that read gives nothing, the old meters stay, marked old with why, and no request goes out with the held token")
let halfLogins = StubLogins()
halfLogins.setRevision("/a", "1")
let halfService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: halfLogins)], storeDirectory: nil)
_ = usageRound(halfService, [loginA], now: usageStart)
halfLogins.setRevision("/a", nil)
_ = usageRound(halfService, [loginA], now: usageStart.addingTimeInterval(600))
expect(halfLogins.credentialReads("/a") == 2, "A revision that was known and is now not is not taken as unchanged")
_ = usageRound(halfService, [loginA], now: usageStart.addingTimeInterval(1_200))
expect(halfLogins.credentialReads("/a") == 3, "Nor is a second unknown revision after it, though it equals the first")
// Claude's revision is unknown whenever its keychain item will not say when it
// changed, whatever the file says; an earlier build kept the file's half.
let someDate = date("2026-08-30T10:00:00Z")
expect(ClaudeProvider.credentialRevision(file: someDate, item: .unknown) == nil && ClaudeProvider.credentialRevision(file: nil, item: .unknown) == nil,
       "A keychain item that will not say when it changed makes the whole revision unknown")
expect(ClaudeProvider.credentialRevision(file: someDate, item: .missing) != ClaudeProvider.credentialRevision(file: nil, item: .missing)
       && ClaudeProvider.credentialRevision(file: nil, item: .missing) != nil
       && ClaudeProvider.credentialRevision(file: nil, item: .modified(someDate)) != ClaudeProvider.credentialRevision(file: nil, item: .modified(someDate.addingTimeInterval(1))),
       "A known revision moves with either half")

// A token the CLI rotated is picked up from the stamp, before any refused request.
let rotatingLogins = StubLogins()
rotatingLogins.setRevision("/a", "1")
let rotatingService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: rotatingLogins)], storeDirectory: nil)
_ = usageRound(rotatingService, [loginA], now: usageStart)
_ = usageRound(rotatingService, [loginA], now: usageStart.addingTimeInterval(600))
expect(rotatingLogins.credentialReads("/a") == 1, "An unchanged credential is served from memory")
rotatingLogins.setRevision("/a", "2")
_ = usageRound(rotatingService, [loginA], now: usageStart.addingTimeInterval(1_200))
expect(rotatingLogins.credentialReads("/a") == 2 && rotatingLogins.tokensSeen().last == "stub|/a|2", "A credential whose stamp moved is read again before the request")
let manual = DispatchSemaphore(value: 0)
Task.detached {
    await rotatingService.resetCredentialBackoff()
    manual.signal()
}
manual.wait()
_ = usageRound(rotatingService, [loginA], now: usageStart.addingTimeInterval(1_260))
expect(rotatingLogins.credentialReads("/a") == 3, "Refresh usage now drops the credential held in memory")

// Each login has its own clock.
let clockLogins = StubLogins()
let clockService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: clockLogins)], storeDirectory: nil)
_ = usageRound(clockService, [loginA], now: usageStart)
let joined = usageRound(clockService, [loginA, loginB], now: usageStart.addingTimeInterval(60))["stub"]
expect(joined?.gauges.contains { $0.id.hasSuffix("@/b") } == true && clockLogins.fetchCount("/a") == 1, "A login found later is asked at once, and one asked a minute ago is not asked again")

// Two rounds never run for one login at once.
let overlapLogins = StubLogins()
overlapLogins.delay = 0.3
let overlapService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: overlapLogins)], storeDirectory: nil)
let overlapDone = DispatchSemaphore(value: 0)
Task.detached {
    async let first = overlapService.refreshIfNeeded(accounts: [loginA], now: usageStart)
    async let second = overlapService.refreshIfNeeded(accounts: [loginA], minimumInterval: 0, now: usageStart)
    _ = await (first, second)
    overlapDone.signal()
}
overlapDone.wait()
expect(overlapLogins.fetchCount("/a") == 1 && overlapLogins.mostAtOnce == 1, "A refresh asked for while one is running for that login does not start a second")

// Tokens are held per provider and home, never per home alone.
let sharedLogins = StubLogins()
let sharedService = LiveUsageService(plugins: [LoginStub(id: "one", logins: sharedLogins), LoginStub(id: "two", logins: sharedLogins)], storeDirectory: nil)
_ = usageRound(sharedService, [stubLogin("/shared", provider: "one"), stubLogin("/shared", provider: "two")], now: usageStart)
expect(Set(sharedLogins.tokensSeen()) == ["one|/shared|", "two|/shared|"], "Two providers with one home each send their own credential")

// Meters belong to the login, not to its name.
let twinLogins = StubLogins()
let twinService = LiveUsageService(plugins: [LoginStub(id: "stub", logins: twinLogins)], storeDirectory: nil)
let twins = [stubLogin("/x", name: "Work"), stubLogin("/y", name: "Work")]
let twinUsage = usageRound(twinService, twins, now: usageStart)["stub"]
expect(Set(twinUsage?.gauges.map(\.id) ?? []).count == 2, "Two logins with one name keep two sets of meters")
twinLogins.reject("/y", true)
let renamed = usageRound(twinService, [stubLogin("/x", name: "Work"), stubLogin("/y", name: "Home")], now: usageStart.addingTimeInterval(600))["stub"]
expect(renamed?.gauges.count == 2 && renamed?.stale?["/y"] != nil, "A renamed login keeps its meters through a failed round")
expect(renamed?.gauges.first { $0.account == "/y" }?.group == "Home", "Meters kept through a failed round show the login's new name")
if let twinUsage {
    let twinCard = DashboardSnapshot(sessions: [], scannedAt: usageStart, live: ["stub": twinUsage], accounts: [stubLogin("/x", name: "Work"), stubLogin("/y", name: "Personal")])
    expect(twinCard.quotaGauges(for: "stub").map(\.group) == ["Personal", "Work"], "A rename shows on the card at once, and the card sorts by the new name")
    expect(Set(DashboardSnapshot(sessions: [], scannedAt: usageStart, live: ["stub": twinUsage], accounts: twins).quotaGauges(for: "stub").compactMap(\.groupKey)).count == 2, "Two logins with one name are two groups on the card")
    // Restored, kept or late meters of a login that is hidden or untracked are not shown.
    let onlyX = DashboardSnapshot.visible(["stub": twinUsage, "gone": twinUsage], accounts: [stubLogin("/x", name: "Work")])
    expect(onlyX["stub"]?.gauges.map(\.account) == ["/x"] && onlyX["gone"] == nil, "Only the meters of logins that are tracked and not hidden are shown")
    let legacyMeter = UsageGauge(id: "quota", label: "Current session", percentage: 5, detail: "").grouped(as: "Work")
    expect(DashboardSnapshot.visible(["stub": LiveUsage(gauges: [legacyMeter])], accounts: [stubLogin("/x", name: "Work")])["stub"]?.gauges.count == 1, "A meter stored before meters carried their login is matched by name")
}
var hiddenAlerts = SpendAlertTracker()
hiddenAlerts.ingest([UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 100, detail: "", spend: Spend(used: 5_000, limit: 5_000, currency: "USD", asOf: date("2026-12-10T00:00:00Z"))).grouped(as: "Work", account: "/w")], providerID: "claude")
expect(hiddenAlerts.pending.first?.isAbout(oneOf: [ProviderAccount(providerID: "claude", id: "/w", name: "Renamed", home: URL(fileURLWithPath: "/w"))]) == true, "A spend alert belongs to its login whatever it is called now")
expect(hiddenAlerts.pending.first?.isAbout(oneOf: [ProviderAccount(providerID: "claude", id: "/other", name: "Work", home: URL(fileURLWithPath: "/other"))]) == false, "A spend alert is not shown for another login with the same name, or once its own is hidden")
// An alert stored before alerts carried a login id is shown only once tied to the
// one login of its name, and never while a hidden login could be that namesake.
var legacyAlerts = SpendAlertTracker()
legacyAlerts.ingest([UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 100, detail: "", spend: Spend(used: 5_000, limit: 5_000, currency: "USD", asOf: date("2026-12-10T00:00:00Z"))).grouped(as: "Work")], providerID: "claude")
let visibleWork = ProviderAccount(providerID: "claude", id: "/visible", name: "Work", home: URL(fileURLWithPath: "/visible"))
expect(legacyAlerts.pending.first?.accountID == nil && legacyAlerts.pending.first?.isAbout(oneOf: [visibleWork]) == false, "An alert with no login id is not shown by name")
var withHiddenLogin = legacyAlerts
expect(!withHiddenLogin.adoptLegacy(accounts: [visibleWork], providersWithHidden: ["claude"]) && withHiddenLogin.pending.first?.isAbout(oneOf: [visibleWork]) == false, "While the provider has a hidden login, it is not tied to a visible namesake")
var twoNamesakes = legacyAlerts
expect(!twoNamesakes.adoptLegacy(accounts: [visibleWork, ProviderAccount(providerID: "claude", id: "/twin", name: "Work", home: URL(fileURLWithPath: "/twin"))], providersWithHidden: []), "With two logins of that name it is tied to neither")
expect(legacyAlerts.adoptLegacy(accounts: [visibleWork], providersWithHidden: []) && legacyAlerts.pending.first?.isAbout(oneOf: [visibleWork]) == true, "With one login of that name and none hidden, it is that login's")
var namesakeSpend = SpendAlertTracker()
namesakeSpend.ingest([UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 100, detail: "", spend: Spend(used: 5_000, limit: 5_000, currency: "USD", asOf: date("2026-12-10T00:00:00Z"))).grouped(as: "Work")], providerID: "claude")
namesakeSpend.ingest([UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 80, detail: "", spend: Spend(used: 4_000, limit: 5_000, currency: "USD", asOf: date("2026-12-11T00:00:00Z"))).grouped(as: "Work", account: "/visible")], providerID: "claude")
expect(namesakeSpend.pending.count == 2 && namesakeSpend.pending.first { $0.accountID == nil }?.spend.used == 5_000, "A login's readings never update an old alert that only shares its name")
// Stored meters and pauses from before meters carried their login are tied to the
// one login of that name, or that home, once the scan has found the logins.
let legacyUsageDir = FileManager.default.temporaryDirectory.appending(path: "agentnotch-legacy-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: legacyUsageDir, withIntermediateDirectories: true)
let legacyStoreValue = LiveUsageService.Store(
    usage: ["stub": LiveUsage(gauges: [UsageGauge(id: "quota", label: "Current session", percentage: 5, detail: "").grouped(as: "a"), UsageGauge(id: "quota", label: "Current session", percentage: 6, detail: "").grouped(as: "b", account: "/b")], fetchedAt: usageStart)],
    rateLimits: ["/a": RateLimitBackoff(attempts: 1, retryAt: usageStart.addingTimeInterval(600)), "stub:/b": RateLimitBackoff(attempts: 1, retryAt: usageStart.addingTimeInterval(600))]
)
try? JSONEncoder().encode(legacyStoreValue).write(to: legacyUsageDir.appending(path: "live-usage.json"))
let legacyLogins = StubLogins()
let legacyRestored = DispatchSemaphore(value: 0)
final class RestoredBox: @unchecked Sendable { var usage: [String: LiveUsage] = [:]; var refreshed: [String: LiveUsage] = [:]; var holdA: RateLimitBackoff?; var holdB: RateLimitBackoff? }
let restoredBox = RestoredBox()
let legacyA = stubLogin("/a"), legacyB = stubLogin("/b")
Task.detached {
    let service = LiveUsageService(plugins: [LoginStub(id: "stub", logins: legacyLogins)], storeDirectory: legacyUsageDir)
    await service.restore(now: usageStart.addingTimeInterval(60))
    restoredBox.usage = await service.current()
    restoredBox.refreshed = await service.refreshIfNeeded(accounts: [legacyA, legacyB], now: usageStart.addingTimeInterval(60))
    restoredBox.holdA = await service.rateLimit(for: legacyA)
    restoredBox.holdB = await service.rateLimit(for: legacyB)
    legacyRestored.signal()
}
legacyRestored.wait()
expect(restoredBox.usage["stub"]?.gauges.count == 2, "Stored meters with no login id are restored, to be shown by name until the logins are known")
expect(restoredBox.refreshed["stub"]?.gauges.compactMap(\.account).sorted() == ["/a", "/b"] && legacyLogins.credentialReads("/a") == 0 && legacyLogins.credentialReads("/b") == 0,
       "Once the logins are known they are tied to the one login of their name, and nothing is read from the keychain")
expect(restoredBox.holdA != nil && restoredBox.holdB != nil, "A stored pause keyed by home alone goes to the one login with that home, as one keyed by provider and home does")
try? FileManager.default.removeItem(at: legacyUsageDir)

// The owner's own live-usage.json, as the build before this one wrote it: the first
// launch shows its meters, with no network and no keychain read.
final class LegacyFixtureBox: @unchecked Sendable { var restored: [String: LiveUsage] = [:]; var refreshed: [String: LiveUsage] = [:]; var hold: RateLimitBackoff?; var twins: [String: LiveUsage] = [:] }
let fixtureBox = LegacyFixtureBox()
let fixtureDir = FileManager.default.temporaryDirectory.appending(path: "agentnotch-legacy-fixture-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
try? FileManager.default.copyItem(at: fixtures.appending(path: "usage/live-usage-legacy.json"), to: fixtureDir.appending(path: "live-usage.json"))
let fixtureLogins = StubLogins()
let fixtureWork = stubLogin("/Users/test/.claude", name: "Work", provider: "claude")
let fixtureSide = stubLogin("/Users/test/.claude-side", name: "Side", provider: "claude")
let fixtureRead = date("2026-12-01T08:58:00Z")
let fixtureNow = date("2026-12-01T09:00:00Z")
let fixtureOther = stubLogin("/Users/test/.claude-other", name: "Work", provider: "claude")
let fixtureDone = DispatchSemaphore(value: 0)
Task.detached {
    let service = LiveUsageService(plugins: [LoginStub(id: "claude", logins: fixtureLogins)], storeDirectory: fixtureDir)
    await service.restore(now: fixtureNow)
    fixtureBox.restored = await service.current()
    fixtureBox.refreshed = await service.refreshIfNeeded(accounts: [fixtureWork, fixtureSide], now: fixtureNow)
    fixtureBox.hold = await service.rateLimit(for: fixtureSide)
    // Two logins with the name the meters were stored under: which one they were
    // for cannot be told, so they are not shown for either.
    let twinService = LiveUsageService(plugins: [LoginStub(id: "claude", logins: StubLogins())], storeDirectory: fixtureDir)
    await twinService.restore(now: fixtureNow)
    fixtureBox.twins = await twinService.refreshIfNeeded(accounts: [fixtureWork, fixtureOther], interval: 3_600, now: fixtureNow)
    fixtureDone.signal()
}
fixtureDone.wait()
let firstLaunch = DashboardSnapshot.visible(fixtureBox.restored, accounts: [fixtureWork, fixtureSide])["claude"]
expect(firstLaunch?.gauges.count == 3 && firstLaunch?.gauges.first { $0.group == "Work" && $0.baseID == "quota" }?.percentage == 42, "The previous build's stored meters show on the first launch")
let adopted = DashboardSnapshot.visible(fixtureBox.refreshed, accounts: [fixtureWork, fixtureSide])["claude"]
expect(adopted?.gauges.count == 3 && adopted?.gauges.allSatisfy { $0.account != nil && $0.readAt == fixtureRead } == true, "They are tied to their logins with the time they were read")
expect(fixtureLogins.credentialReads(fixtureWork.id) == 0 && fixtureLogins.fetchCount(fixtureWork.id) == 0 && fixtureLogins.credentialReads(fixtureSide.id) == 0,
       "A first launch within the refresh window reads no credential and asks no endpoint")
expect(fixtureBox.hold?.retryAt == date("2026-12-01T09:10:00Z"), "The pause stored by home alone is kept for that login")
expect(DashboardSnapshot.visible(fixtureBox.twins, accounts: [fixtureWork, fixtureOther])["claude"]?.gauges.contains { $0.percentage == 42 || $0.percentage == 12 } == false,
       "Stored meters whose name two logins share are shown for neither")
try? FileManager.default.removeItem(at: fixtureDir)

// The previous build marked kept meters old by name, with when they were read. Those
// marks come across with their own times, and a hidden login, which could have been
// the owner of any name, keeps stored meters from being tied to a visible namesake.
final class LegacyStaleBox: @unchecked Sendable { var restored: [String: LiveUsage] = [:]; var refreshed: [String: LiveUsage] = [:]; var hidden: [String: LiveUsage] = [:] }
let staleBox = LegacyStaleBox()
let staleDir = FileManager.default.temporaryDirectory.appending(path: "agentnotch-legacy-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
try? FileManager.default.copyItem(at: fixtures.appending(path: "usage/live-usage-legacy-stale.json"), to: staleDir.appending(path: "live-usage.json"))
let staleSince = date("2026-12-01T06:40:00Z")
let staleDone = DispatchSemaphore(value: 0)
Task.detached {
    let service = LiveUsageService(plugins: [LoginStub(id: "claude", logins: StubLogins())], storeDirectory: staleDir)
    await service.restore(now: fixtureNow)
    staleBox.restored = await service.current()
    staleBox.refreshed = await service.refreshIfNeeded(accounts: [fixtureWork, fixtureSide], interval: 3_600, now: fixtureNow)
    let hiddenService = LiveUsageService(plugins: [LoginStub(id: "claude", logins: StubLogins())], storeDirectory: staleDir)
    await hiddenService.restore(now: fixtureNow)
    staleBox.hidden = await hiddenService.refreshIfNeeded(accounts: [fixtureWork, fixtureSide], interval: 3_600, providersWithHidden: ["claude"], now: fixtureNow)
    staleDone.signal()
}
staleDone.wait()
let staleFirst = DashboardSnapshot.visible(staleBox.restored, accounts: [fixtureWork, fixtureSide])["claude"]
expect(staleFirst?.stale?["Side"]?.since == staleSince && staleFirst?.gauges.first { $0.group == "Side" }?.readAt == staleSince,
       "A meter the previous build marked old shows marked old on the first launch, read when that build said")
let staleAdopted = DashboardSnapshot.visible(staleBox.refreshed, accounts: [fixtureWork, fixtureSide])["claude"]
expect(staleAdopted?.stale?[fixtureSide.id] == StaleAccount(reason: "token expired; use the CLI once to refresh it", since: staleSince) && staleAdopted?.stale?["Side"] == nil && staleAdopted?.stale?[fixtureWork.id] == nil,
       "Tied to its login, the old mark keeps its reason and its original time")
expect(staleAdopted?.gauges.first { $0.account == fixtureSide.id }?.readAt == staleSince, "The meter itself keeps the time it was really read")
expect(staleBox.hidden["claude"]?.gauges.contains { $0.account == nil || $0.percentage == 42 || $0.percentage == 7 } == false && staleBox.hidden["claude"]?.stale == nil,
       "With a hidden login that could have owned them, stored meters are tied to no visible namesake, and dropped")
expect(DashboardSnapshot.visible(staleBox.restored, accounts: [fixtureWork, fixtureSide], providersWithHidden: ["claude"])["claude"]?.gauges.isEmpty == true,
       "Nor are they shown by name before that")
try? FileManager.default.removeItem(at: staleDir)

// MARK: Keychain housekeeping

let identity = Keychain.ownItemIdentity(service: "AgentNotch-credentials-test")
expect(identity[kSecReturnData as String] == nil && identity[kSecMatchLimit as String] == nil && identity[kSecAttrService as String] as? String == "AgentNotch-credentials-test", "The delete query names the item and asks for nothing back")
expect(ClaudeProvider.reuse(cached: liveToken, storedStamp: "1", sourceStamp: nil, sourceMissing: true) == .readSource, "A live copy whose source item is gone is not served")

// MARK: Transcript reader at the join

// A file small enough to read whole is read as one piece, so a record crossing
// the 64 KiB mark, or a character cut in two there, is not lost.
let joinFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-join-\(UUID().uuidString).jsonl")
let joinLines = [
    #"{"t":""# + String(repeating: "a", count: 100) + #""}"#,
    #"{"t":""# + String(repeating: "é", count: 40_000) + #""}"#,
    #"{"t":"last"}"#
]
try? Data((joinLines.joined(separator: "\n") + "\n").utf8).write(to: joinFile)
let joinSize = UInt64((try? FileManager.default.attributesOfItem(atPath: joinFile.path)[.size] as? Int) ?? 0)
let joined64 = SessionScanner.readWindow(joinFile, size: joinSize)
expect(joined64.lines == joinLines && joined64.skippedAt == nil, "A record and a character crossing 64 KiB are read whole")
try? FileManager.default.removeItem(at: joinFile)

// A transcript rewritten at the same size, cut short, or replaced is read again
// from the start by the same scanner.
let rewriteHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-rewrite-\(UUID().uuidString)", directoryHint: .isDirectory)
let rewriteFolder = rewriteHome.appending(path: ".claude/projects/-w-rw", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: rewriteFolder, withIntermediateDirectories: true)
let rewriteFile = rewriteFolder.appending(path: "rw.jsonl")
@MainActor func writeRewrite(_ folders: [String], minute: Int) {
    let lines = folders.map { #"{"type":"user","cwd":"/w/\#($0)","sessionId":"rw","timestamp":"2026-08-30T10:00:00Z","entrypoint":"cli","message":{"content":"go"}}"# }
    try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: rewriteFile)
    try? FileManager.default.setAttributes([.modificationDate: date(String(format: "2026-08-30T10:%02d:00Z", minute))], ofItemAtPath: rewriteFile.path)
}
let rewriteScanner = SessionScanner(home: rewriteHome, plugins: [ClaudeProvider()])
@MainActor func rewriteFolderName() -> String? {
    scanned(rewriteScanner, .init(now: date("2026-08-30T10:30:00Z"))).sessions.first { $0.id == "claude:rw" }?.cwd
}
writeRewrite(["one"], minute: 1)
expect(rewriteFolderName() == "/w/one", "The transcript is read")
writeRewrite(["two"], minute: 2)
expect(rewriteFolderName() == "/w/two", "A transcript rewritten at the same size is read again")
writeRewrite(["three", "three", "three"], minute: 3)
expect(rewriteFolderName() == "/w/three", "A transcript replaced by a longer one is read again from the start")
writeRewrite(["six"], minute: 4)
expect(rewriteFolderName() == "/w/six", "A transcript cut short is read again")
writeRewrite(["six", "seven"], minute: 5)
expect(rewriteFolderName() == "/w/six", "A transcript that only grew is still folded from where it was")
try? FileManager.default.removeItem(at: rewriteHome)

// The resume check itself: a file appended to in place is read from where it
// stopped; the same path replaced by a longer file, or rewritten in place and then
// grown, is not.
let growFile = FileManager.default.temporaryDirectory.appending(path: "agentnotch-grow-\(UUID().uuidString).jsonl")
try? Data("{\"n\":1}\n{\"n\":2}\n".utf8).write(to: growFile)
let growFirst = SessionScanner.window(growFile, size: 16)
@MainActor func appendInPlace(_ text: String) {
    guard let handle = try? FileHandle(forWritingTo: growFile) else { return }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data(text.utf8))
    try? handle.close()
}
appendInPlace("{\"n\":3}\n")
let grownRead = SessionScanner.readGrown(growFile, from: growFirst.consumedThrough, boundary: growFirst.boundary, fileNumber: growFirst.fileNumber)
expect(growFirst.lines.count == 2 && grownRead?.lines == [#"{"n":3}"#] && grownRead?.consumedThrough == 24, "A transcript appended to in place is read from where it stopped")
if let grownRead {
    try? Data("{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n{\"n\":4}\n".utf8).write(to: growFile, options: .atomic)
    expect(SessionScanner.readGrown(growFile, from: grownRead.consumedThrough, boundary: grownRead.boundary, fileNumber: grownRead.fileNumber) == nil, "A transcript replaced by another file is not resumed")
}
let inPlaceFirst = SessionScanner.window(growFile, size: 32)
if let handle = try? FileHandle(forWritingTo: growFile) {
    try? handle.write(contentsOf: Data("{\"n\":9}\n{\"n\":8}\n{\"n\":7}\n{\"n\":6}\n{\"n\":5}\n".utf8))
    try? handle.close()
}
expect(SessionScanner.readGrown(growFile, from: inPlaceFirst.consumedThrough, boundary: inPlaceFirst.boundary, fileNumber: inPlaceFirst.fileNumber) == nil, "A transcript rewritten in place and grown is not resumed")
// A file that grows between being measured and being read is read only up to the
// size measured, so a later scan never resumes past the end of a shorter file.
try? Data("{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n".utf8).write(to: growFile)
let measuredRead = SessionScanner.window(growFile, size: 16)
expect(measuredRead.consumedThrough == 16 && measuredRead.lines == [#"{"n":1}"#, #"{"n":2}"#], "A transcript that grew after it was measured is read only to the size measured")
let boundedGrown = SessionScanner.readGrown(growFile, from: 8, boundary: Data("{\"n\":1}\n".utf8), fileNumber: measuredRead.fileNumber, size: 16)
expect(boundedGrown?.consumedThrough == 16 && boundedGrown?.lines == [#"{"n":2}"#], "A resumed read stops at the size measured too")
try? FileManager.default.removeItem(at: growFile)
// A transcript replaced by another file of the same size and date is read again.
let swapHome = FileManager.default.temporaryDirectory.appending(path: "agentnotch-swap-\(UUID().uuidString)", directoryHint: .isDirectory)
let swapFolder = swapHome.appending(path: ".claude/projects/-w-sw", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: swapFolder, withIntermediateDirectories: true)
let swapFile = swapFolder.appending(path: "sw.jsonl")
@MainActor func writeSwap(_ folder: String) {
    let line = #"{"type":"user","cwd":"/w/\#(folder)","sessionId":"sw","timestamp":"2026-08-30T10:00:00Z","entrypoint":"cli","message":{"content":"go"}}"#
    try? Data((line + "\n").utf8).write(to: swapFile, options: .atomic)
    try? FileManager.default.setAttributes([.modificationDate: date("2026-08-30T10:01:00Z")], ofItemAtPath: swapFile.path)
}
let swapScanner = SessionScanner(home: swapHome, plugins: [ClaudeProvider()])
writeSwap("aaa")
_ = scanned(swapScanner, .init(now: date("2026-08-30T10:30:00Z")))
writeSwap("bbb")
expect(scanned(swapScanner, .init(now: date("2026-08-30T10:30:00Z"))).sessions.first { $0.id == "claude:sw" }?.cwd == "/w/bbb", "A transcript replaced by another file of the same size and date is read again")
try? FileManager.default.removeItem(at: swapHome)

// MARK: SQLite reader

let sqliteRoot = FileManager.default.temporaryDirectory.appending(path: "agentnotch-sqlite-\(UUID().uuidString)", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: sqliteRoot, withIntermediateDirectories: true)
@MainActor func makeDatabase(_ url: URL, _ sql: String) {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK else { return }
    defer { sqlite3_close(db) }
    expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "The test database \(url.lastPathComponent) is written")
}
let partialDB = sqliteRoot.appending(path: "partial.sqlite")
makeDatabase(partialDB, "create table t (x integer); insert into t values (1); insert into t values (-9223372036854775808);")
expect(SQLiteReader.rows(in: partialDB, sql: "select abs(x) as v from t order by rowid") == nil, "A query that fails after its first row is a failure, not a short answer")
let oddDB = sqliteRoot.appending(path: "a #b?c%d.sqlite")
makeDatabase(oddDB, "create table t (x integer); insert into t values (7);")
expect(SQLiteReader.rows(in: oddDB, sql: "select x from t")?.first?["x"] == "7", "A database whose path has #, ? and % in it is read")
let lockedFolder = sqliteRoot.appending(path: "locked", directoryHint: .isDirectory)
try? FileManager.default.createDirectory(at: lockedFolder, withIntermediateDirectories: true)
let walDB = lockedFolder.appending(path: "wal.sqlite")
makeDatabase(walDB, "pragma journal_mode=wal; create table t (x integer); insert into t values (9);")
try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedFolder.path)
expect(SQLiteReader.rows(in: walDB, sql: "select x from t")?.first?["x"] == "9", "A checkpointed database whose sidecar cannot be made is read through the fallback")
try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedFolder.path)
try? FileManager.default.removeItem(at: sqliteRoot)

// MARK: Codex outcomes

var aliasFold = CodexTranscriptFolder()
for line in [
    #"{"type":"session_meta","payload":{"cwd":"/w/alias","source":"cli","thread_source":"user","timestamp":"2026-08-30T10:00:00Z"}}"#,
    #"{"type":"event_msg","timestamp":"2026-08-30T10:01:00Z","payload":{"type":"turn_started"}}"#
] { aliasFold.ingest(line: line) }
expect(aliasFold.finalize(sessionID: "al", now: date("2026-08-30T10:02:00Z"))?.state == .working, "turn_started starts a run")
aliasFold.ingest(line: #"{"type":"event_msg","timestamp":"2026-08-30T10:03:00Z","payload":{"type":"turn_complete"}}"#)
expect(aliasFold.finalize(sessionID: "al", now: date("2026-08-30T10:04:00Z"))?.completionSignal == true, "turn_complete ends it")

// A completed turn with an error is a failed run, and its notice says so; an
// explicit null error is a normal finish.
@MainActor func codexOutcome(_ ending: String) -> AgentSession? {
    var fold = CodexTranscriptFolder()
    for line in [
        #"{"type":"session_meta","payload":{"cwd":"/w/outcome","source":"cli","thread_source":"user","timestamp":"2026-08-30T10:00:00Z"}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-30T10:01:00Z","payload":{"type":"task_started"}}"#,
        ending
    ] { fold.ingest(line: line) }
    return fold.finalize(sessionID: "oc", now: date("2026-08-30T10:04:00Z"))
}
let failedRun = codexOutcome(#"{"type":"event_msg","timestamp":"2026-08-30T10:03:00Z","payload":{"type":"task_complete","error":{"message":"stream disconnected","codex_error_info":"other"}}}"#)
let nullErrorRun = codexOutcome(#"{"type":"event_msg","timestamp":"2026-08-30T10:03:00Z","payload":{"type":"task_complete","error":null}}"#)
expect(failedRun?.completionSignal == true && failedRun?.runFailed == true, "A Codex turn that completed with an error is a failed run")
expect(nullErrorRun?.completionSignal == true && nullErrorRun?.runFailed == false, "A Codex turn with a null error finished normally")
var outcomeTracker = CompletionTracker()
if let failedRun {
    var working = failedRun
    working.state = .working
    working.lastActive = failedRun.lastActive.addingTimeInterval(-60)
    _ = outcomeTracker.ingest([working])
    _ = outcomeTracker.ingest([working])
    let outcomeNotices = outcomeTracker.ingest([failedRun])
    expect(outcomeNotices.map(\.kind) == [.failed], "A failed run raises a failed notice, not a finished one")
}

// A session first seen after launch that is already on a recorded prompt raises
// its notice at once; a wait read only from the transcript still needs two scans.
var newcomerTracker = CompletionTracker()
_ = newcomerTracker.ingest([])
var promptedNewcomer = AgentSession(id: "claude:new", providerID: "claude", cwd: "/w/new", lastActive: date("2026-08-30T10:00:00Z"), state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false)
promptedNewcomer.attention = "permission prompt"
let quietNewcomer = AgentSession(id: "claude:new2", providerID: "claude", cwd: "/w/new2", lastActive: date("2026-08-30T10:00:00Z"), state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false)
expect(newcomerTracker.ingest([promptedNewcomer, quietNewcomer]).map(\.session.id) == ["claude:new"], "A new session already on a recorded prompt raises its notice at once")

// MARK: Settings safety

let unsafeDir = FileManager.default.temporaryDirectory.appending(path: "agentnotch-unsafe-\(UUID().uuidString)", directoryHint: .isDirectory)
let unsafeStore = SettingsStore(directory: unsafeDir)
try? FileManager.default.createDirectory(at: unsafeDir, withIntermediateDirectories: true)
try? Data("{\"notch\": {".utf8).write(to: unsafeStore.settingsURL)
expect(unsafeStore.loadIfValid() == nil, "A settings file that does not parse is not taken for defaults")
try? unsafeStore.save(AppSettings())
expect((try? String(contentsOf: unsafeStore.settingsURL, encoding: .utf8)) == "{\"notch\": {", "A settings file that does not parse is never written over")
try? Data("{}".utf8).write(to: unsafeStore.settingsURL)
try? FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unsafeStore.settingsURL.path)
expect(unsafeStore.loadIfValid() == nil, "A settings file that cannot be read is not taken for defaults")
try? unsafeStore.save(AppSettings())
try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unsafeStore.settingsURL.path)
expect((try? String(contentsOf: unsafeStore.settingsURL, encoding: .utf8)) == "{}", "A settings file that cannot be read is never written over")

// Launched during a half-done hand edit, the app runs on defaults. The person then
// finishes the edit; a change in Settings before the app reloads must not save those
// defaults over the repaired file.
try? Data("{\"notch\": {".utf8).write(to: unsafeStore.settingsURL)
let brokenRead = unsafeStore.read()
expect(brokenRead.settings == nil, "A half-done edit reads as no settings, with the file as it was")
let repaired = Data("{ }\n".utf8)
try? repaired.write(to: unsafeStore.settingsURL)
var overwritten = false
do { try unsafeStore.save(AppSettings(), over: brokenRead.revision); overwritten = true } catch {}
expect(!overwritten && (try? Data(contentsOf: unsafeStore.settingsURL)) == repaired, "A file repaired after the app read it is never saved over with what the app had")
let goodRead = unsafeStore.read()
var savedOver = false
do { try unsafeStore.save(AppSettings(), over: goodRead.revision); savedOver = true } catch {}
expect(goodRead.settings != nil && savedOver, "A save over the very file the app last read goes through")
try? FileManager.default.removeItem(at: unsafeDir)

// MARK: Run-out forecast

// A five-hour window that opened at midnight and resets at 05:00.
@MainActor func fiveHour(_ used: Double, read: String, reset: String = "2030-01-01T05:00:00Z", length: TimeInterval? = 18_000, account: String = "/a") -> UsageGauge {
    UsageGauge(id: "quota", label: "Current Session", percentage: used, detail: "", resetsAt: date(reset), windowLength: length, readAt: date(read)).grouped(as: "work", account: account)
}
let hot = fiveHour(60, read: "2030-01-01T02:00:00Z")
expect(hot.forecast(at: date("2030-01-01T02:05:00Z")) == .runsOut(at: date("2030-01-01T03:20:00Z")), "60% used two hours into five runs out 1h 20m after the reading")
expect(fiveHour(30, read: "2030-01-01T02:00:00Z").forecast(at: date("2030-01-01T02:05:00Z")) == .lastsUntilReset, "30% used two hours into five lasts until the reset")
expect(hot.pressure(at: date("2030-01-01T02:05:00Z")) == 150 && hot.percentage == 60, "A window's colour follows where it is heading at reset")
expect(fiveHour(10, read: "2030-01-01T00:20:00Z").forecast(at: date("2030-01-01T00:21:00Z")) == nil, "Too little of the window gone says nothing")
expect(fiveHour(10, read: "2030-01-01T00:31:00Z").forecast(at: date("2030-01-01T00:32:00Z")) != nil, "A tenth of the window gone is enough to tell")
expect(fiveHour(1, read: "2030-01-01T00:01:00Z").forecast(at: date("2030-01-01T00:02:00Z")) == nil, "A window that has just reset says nothing")
expect(fiveHour(10, read: "2030-01-01T00:20:00Z").pressure(at: date("2030-01-01T00:21:00Z")) == 10, "With nothing to forecast the colour follows the reading")
expect(hot.forecast(at: date("2030-01-01T02:31:00Z")) == nil && hot.forecast(at: date("2030-01-01T02:29:00Z")) != nil, "A reading over half an hour old says nothing for a five-hour window")
expect(hot.pressure(at: date("2030-01-01T02:31:00Z")) == 60, "A stale reading colours by the reading")
let weeklyHot = UsageGauge(id: "quota-seven-day", label: "All Models", percentage: 20, detail: "", resetsAt: date("2030-01-08T00:00:00Z"), windowLength: 604_800, readAt: date("2030-01-03T00:00:00Z"))
expect(weeklyHot.forecast(at: date("2030-01-03T10:00:00Z")) == .lastsUntilReset && weeklyHot.forecast(at: date("2030-01-04T00:00:00Z")) == nil, "A weekly reading stays fresh for a tenth of the week, not half an hour")
expect(fiveHour(100, read: "2030-01-01T00:10:00Z").forecast(at: date("2030-01-01T00:11:00Z")) == .limitReached, "A window already at its limit says so, however early")
expect(fiveHour(100, read: "2030-01-01T00:10:00Z").forecast(at: date("2030-01-01T01:00:00Z")) == nil, "A used-up reading that has gone stale says nothing")
expect(fiveHour(60, read: "2030-01-01T02:00:00Z", length: nil).forecast(at: date("2030-01-01T02:05:00Z")) == nil, "An unknown window length says nothing")
expect(([0, -18_000, .nan, .infinity, 400 * 86_400] as [Double]).allSatisfy { fiveHour(60, read: "2030-01-01T02:00:00Z", length: $0).windowLength == nil }, "A junk window length is taken as unknown")
expect(fiveHour(60, read: "2030-01-01T04:50:00Z").forecast(at: date("2030-01-01T04:59:00Z")) != nil && fiveHour(60, read: "2030-01-01T04:50:00Z").forecast(at: date("2030-01-01T05:01:00Z")) == nil, "A reset time in the past says nothing, even for a fresh reading")
expect(Pace.project(used: 60, limit: 100, window: DateInterval(start: date("2030-01-01T00:00:00Z"), duration: 18_000), asOf: date("2030-01-01T06:00:00Z"), minimumElapsed: 0) == nil, "A reading taken after its window reset gives no pace")
expect(fiveHour(60, read: "2030-01-01T02:00:00Z", reset: "2030-01-01T09:00:00Z").forecast(at: date("2030-01-01T02:05:00Z")) == nil, "A reading from before its window opened says nothing")
expect(hot.forecast(at: date("2030-01-01T01:50:00Z")) == nil && hot.forecast(at: date("2030-01-01T01:59:00Z")) != nil, "A reading stamped well in the future says nothing; a minute ahead is a scan taken before the round")
expect(UsageGauge(id: "quota", label: "Q", percentage: 60, detail: "", resetsAt: date("2030-01-01T05:00:00Z"), windowLength: 18_000).forecast(at: date("2030-01-01T02:05:00Z")) == nil, "A meter with no reading time says nothing")
expect(UsageGauge(id: "quota", label: "Q", percentage: 60, detail: "", windowLength: 18_000, readAt: date("2030-01-01T02:00:00Z")).forecast(at: date("2030-01-01T02:05:00Z")) == nil, "A meter with no reset time says nothing")
expect(UsageGauge(id: "quota-spend", label: "Monthly spend", percentage: 80, detail: "", resetsAt: date("2030-01-01T05:00:00Z"), spend: overrun, windowLength: 18_000, readAt: date("2030-01-01T02:00:00Z")).forecast(at: date("2030-01-01T02:05:00Z")) == nil, "A spend cap keeps its own pace and has no window forecast")
expect(hot.named("renamed").forecast(at: date("2030-01-01T02:05:00Z")) == hot.forecast(at: date("2030-01-01T02:05:00Z")) && hot.windowLength == 18_000, "Grouping and renaming keep the window length and reading time")
let storedGauge = try? JSONDecoder().decode(UsageGauge.self, from: JSONEncoder().encode(hot))
expect(storedGauge == hot, "The window length and reading time survive the store")
let olderGauge = try? JSONDecoder().decode(UsageGauge.self, from: Data(#"{"id":"quota","label":"Q","percentage":5,"detail":"","isEstimated":false}"#.utf8))
expect(olderGauge?.percentage == 5 && olderGauge?.windowLength == nil && olderGauge?.readAt == nil, "A meter stored before forecasts still loads, with nothing to forecast")
expect(hot.read(at: date("2031-01-01T00:00:00Z")).readAt == date("2030-01-01T02:00:00Z"), "A reading time already known is not overwritten")
// The vendors' window lengths, as each states them.
let claudeAsOf = date("2030-01-01T02:00:00Z")
let claudeWindows = ClaudeQuotaCache.gauges(fromUtilization: try! JSONSerialization.jsonObject(with: Data(#"{"five_hour":{"utilization":20,"resets_at":"2030-01-01T05:00:00Z"},"seven_day":{"utilization":5},"limits":[{"kind":"weekly_scoped","percent":8,"scope":{"model":{"display_name":"Fable"}}},{"kind":"monthly_thing","percent":3}]}"#.utf8)) as! [String: Any], asOf: claudeAsOf)
expect(claudeWindows.map(\.windowLength) == [18_000, 604_800, 604_800, nil], "Claude's windows take their length from the vendor's own names, and an unnamed one has none")
expect(claudeWindows.allSatisfy { $0.readAt == claudeAsOf }, "Claude meters carry the time they were read")
expect(ClaudeQuotaCache.gauges(fromUtilization: try! JSONSerialization.jsonObject(with: Data(#"{"limits":[{"kind":"session","percent":20},{"kind":"weekly_all","percent":35}]}"#.utf8)) as! [String: Any]).map(\.windowLength) == [18_000, 604_800], "Claude's mirrored limits carry their window length too")
expect(CodexProvider.gauges(from: monthOnly).first?.windowLength == 2_592_000 && CodexProvider.gauges(from: Data(#"{"rate_limit":{"primary_window":{"used_percent":9}}}"#.utf8)).first?.windowLength == nil, "Codex windows take the length the vendor sent, and none when it sent none")
let rolloutWindow = codexRolloutQuota([#"{"used_percent":12,"window_minutes":300,"resets_at":"2026-08-30T12:00:00Z"}"#])
expect(rolloutWindow?.windowLength == 18_000 && rolloutWindow?.readAt == date("2026-08-30T10:01:00Z"), "A Codex rollout reading carries its window length and the time it was written")
expect(codexRolloutQuota([#"{"used_percent":12}"#])?.windowLength == nil, "A Codex rollout reading with no window length has none")
expect(cursorGauges.allSatisfy { $0.windowLength == 31 * 86_400 }, "Cursor's billing cycle length comes from its two ends")
// Run-out notices: once a window, kept across a relaunch.
var runOut = RunOutTracker()
let firstAlerts = runOut.ingest([hot, fiveHour(30, read: "2030-01-01T02:00:00Z", account: "/b")], providerID: "claude", now: date("2030-01-01T02:05:00Z"))
expect(firstAlerts.map(\.account) == ["work"] && firstAlerts.first?.runsOutAt == date("2030-01-01T03:20:00Z"), "A window heading to run out raises a notice; one that lasts does not")
expect(runOut.ingest([fiveHour(70, read: "2030-01-01T02:20:00Z")], providerID: "claude", now: date("2030-01-01T02:21:00Z")).isEmpty, "The same window does not notify twice")
expect(runOut.ingest([fiveHour(40, read: "2030-01-01T02:25:00Z")], providerID: "claude", now: date("2030-01-01T02:26:00Z")).isEmpty && runOut.ingest([fiveHour(80, read: "2030-01-01T02:30:00Z")], providerID: "claude", now: date("2030-01-01T02:31:00Z")).isEmpty, "A forecast that dips and climbs again does not notify again")
let reloadedRunOut = try? JSONDecoder().decode(RunOutTracker.self, from: JSONEncoder().encode(runOut))
expect(reloadedRunOut == runOut, "Which windows have had their notice survives a relaunch")
var afterRelaunch = reloadedRunOut ?? RunOutTracker()
expect(afterRelaunch.ingest([hot], providerID: "claude", now: date("2030-01-01T02:05:00Z")).isEmpty, "A relaunch does not notify again for the same window")
expect(runOut.ingest([fiveHour(60, read: "2030-01-01T07:00:00Z", reset: "2030-01-01T10:00:00Z")], providerID: "claude", now: date("2030-01-01T07:05:00Z")).count == 1, "The next window notifies again")
var quietRunOut = RunOutTracker()
expect(quietRunOut.ingest([hot], providerID: "claude", now: date("2030-01-01T02:40:00Z")).isEmpty, "A stale reading raises no notice")
expect(quietRunOut.ingest([fiveHour(100, read: "2030-01-01T02:00:00Z")], providerID: "claude", now: date("2030-01-01T02:05:00Z")).isEmpty, "A window already used up raises no run-out notice")
expect(AppSettings().notices.runOut && (try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notices":{"spend":false}}"#.utf8)))?.notices.runOut == true, "Run-out notices are on by default, also in an older settings file")
expect((try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notices":{"runOut":false}}"#.utf8)))?.notices.runOut == false, "Run-out notices can be turned off")
do {
    let older = (try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notices":{"sound":true}}"#.utf8)))?.notices
    expect(older?.finishedSound == "Glass" && older?.waitingSound == "Tink" && older?.alertSound == "Sosumi" && older == { var n = NoticeSettings(); n.sound = true; return n }(),
           "An older settings file keeps the sounds the app always played")
    let chosen = (try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"notices":{"finishedSound":"Hero","waitingSound":"Pop","alertSound":"Funk"}}"#.utf8)))
    expect(chosen?.notices.finishedSound == "Hero" && chosen?.notices.waitingSound == "Pop" && chosen?.notices.alertSound == "Funk", "Each notice sound is read from the file")
    let saved = chosen.flatMap { try? JSONEncoder().encode($0) }.flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
    expect(saved != nil && saved?.notices == chosen?.notices, "The chosen sounds are written back to the file")

    let sounds = FileManager.default.temporaryDirectory.appendingPathComponent("agentnotch-sounds-\(UUID().uuidString)")
    let mine = sounds.appendingPathComponent("mine"), system = sounds.appendingPathComponent("system")
    for folder in [mine, system] { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    for file in [mine.appendingPathComponent("Zap.WAV"), mine.appendingPathComponent("Glass.aiff"), mine.appendingPathComponent("notes.txt"), mine.appendingPathComponent(".Hidden.aiff"),
                 system.appendingPathComponent("Glass.aiff"), system.appendingPathComponent("Tink.aiff")] {
        try? Data().write(to: file)
    }
    expect(NoticeSettings.soundNames(in: [mine, system, sounds.appendingPathComponent("missing")]) == ["Glass", "Tink", "Zap"],
           "Installed sounds are listed by name, each once, in order, and a missing folder, a hidden file or another kind of file adds nothing")
    try? FileManager.default.removeItem(at: sounds)
}

runBridgeChecks()
runIntegrationChecks()
runApprovalChecks()
runExtrasChecks()
runClearedChecks()
runAgentRunChecks()
runUsageOffChecks()

try? FileManager.default.removeItem(at: testLoginRoot)

if failures.isEmpty {
    print("agentnotch self-test passed (\(checkCount) checks)")
    if !skipped.isEmpty { print("skipped in a release build, which never runs the helper: \(skipped.joined(separator: ", "))") }
    exit(0)
}
print("agentnotch self-test failed (\(failures.count)/\(checkCount) checks):")
failures.forEach { print("- \($0)") }
exit(1)
