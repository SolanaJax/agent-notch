import AgentNotchCore
import Foundation

/// An agent that runs `claude -p` from inside an editor session starts a process that
/// carries the editor's own tag, so its transcript reads as an editor chat. Nobody
/// opened it: it is never a row, never announced, and its process is matched to nothing.
@MainActor func runAgentRunChecks() {
    let fm = FileManager.default
    let work = "/Users/test/work/agentrun"
    let elsewhere = "/Users/test/work/scratch"
    let now = "2026-08-30T10:21:00Z"
    let ms = { (value: String) in Int(date(value).timeIntervalSince1970 * 1000) }

    // MARK: Which processes an agent started

    /// A process tree by pid: its parent, what it is, and its terminal if it has one.
    /// `shell` runs one command; `prompt` is a shell waiting for a person.
    enum Kind { case agent, editor, shell, prompt, other }
    typealias Tree = [pid_t: (parent: pid_t, kind: Kind, tty: String?)]
    func started(in tree: Tree) -> Set<pid_t> {
        ProcessTable.startedByAgent(
            among: tree.filter { $0.value.kind == .agent || $0.value.kind == .editor }.map(\.key),
            parentOf: { tree[$0]?.parent },
            shell: { pid in
                switch tree[pid]?.kind {
                case .shell: .command
                case .prompt: .other
                default: nil
                }
            },
            runsCommands: { pid in
                switch tree[pid]?.kind {
                case .agent: true
                case .editor: false
                default: nil
                }
            },
            ownTerminal: { pid, above in tree[pid]?.tty != nil && tree[pid]?.tty != tree[above]?.tty }
        )
    }

    expect(ProcessTable.ShellUse(arguments: ["/bin/zsh", "-c", "source snapshot.sh && eval 'claude -p hi'"]) == .command
           && ProcessTable.ShellUse(arguments: ["bash", "-lc", "codex exec review"]) == .command
           && ProcessTable.ShellUse(arguments: ["/bin/zsh", "-l", "-c", "ls"]) == .command, "A shell given -c runs one command")
    expect(ProcessTable.ShellUse(arguments: ["-zsh"]) == .other && ProcessTable.ShellUse(arguments: ["zsh", "-il"]) == .other
           && ProcessTable.ShellUse(arguments: ["/bin/bash", "--login"]) == .other && ProcessTable.ShellUse(arguments: nil) == .other,
           "A shell with other options only, or one whose arguments cannot be read, is not a command shell")
    expect(ProcessTable.ShellUse(arguments: ["bash", "--rcfile", "/dev/null", "-i"]) == .other && ProcessTable.ShellUse(arguments: ["sh", "build.sh"]) == .other
           && ProcessTable.ShellUse(arguments: ["zsh", "script.zsh", "-c"]) == .other && ProcessTable.ShellUse(arguments: ["bash", "--init-file", "x", "--noprofile"]) == .other,
           "Nor is one with a long option that takes a value, a script to run, or a -c after its script")
    expect(ProcessTable.ShellUse(arguments: ["pwsh", "-NoExit", "-c", "Get-Date"]) == .other && ProcessTable.ShellUse(arguments: ["pwsh", "-noe", "-Command", "Get-Date"]) == .other
           && ProcessTable.ShellUse(arguments: ["pwsh", "-NoProfile", "-c", "Get-Date"]) == .command, "Nor is a PowerShell told to stay open after its command")

    // An editor extension's agent (no terminal), and what its command tool starts.
    var tree: Tree = [50: (1, .other, nil), 60: (50, .other, nil), 100: (60, .agent, nil), 150: (100, .shell, nil), 200: (150, .agent, nil)]
    expect(started(in: tree) == [200], "An agent under a command shell under another agent was started by that agent, and the one an editor started is nobody's run")

    tree[155] = (150, .shell, nil)
    tree[205] = (155, .agent, nil)
    expect(started(in: tree) == [200, 205], "Two command shells between them are still only command shells")

    tree[160] = (150, .other, nil)
    tree[210] = (160, .agent, nil)
    expect(!started(in: tree).contains(210), "With a script or any other program between, nothing is concluded")

    tree[220] = (100, .agent, nil)
    expect(!started(in: tree).contains(220), "An agent directly under another, with no shell between, is not taken for its run")

    // An npm launcher the agent's command started, and the native program under it.
    tree[230] = (200, .agent, nil)
    tree[240] = (230, .agent, nil)
    expect(started(in: tree).isSuperset(of: [230, 240]), "An agent directly under a run is part of it")

    // An agent in a terminal, whose command tool starts one on the same terminal.
    let inTerminal: Tree = [70: (1, .other, nil), 80: (70, .prompt, "/dev/ttys001"), 300: (80, .agent, "/dev/ttys001"), 350: (300, .shell, "/dev/ttys001"), 360: (350, .agent, "/dev/ttys001"), 370: (350, .agent, nil)]
    expect(started(in: inTerminal) == [360, 370], "An agent a person typed into a terminal is nobody's run; what its commands start is, on its terminal or on none")

    // The agent opens an editor for the person, who starts an agent from it: in a
    // terminal of the editor's, in the editor's own shell, or with a one-off command.
    let editorTerminal: Tree = [70: (1, .other, nil), 80: (70, .prompt, "/dev/ttys001"), 300: (80, .agent, "/dev/ttys001"), 320: (300, .other, "/dev/ttys001"), 330: (320, .prompt, "/dev/ttys007"), 340: (330, .agent, "/dev/ttys007")]
    expect(started(in: editorTerminal).isEmpty, "An agent in a terminal of an editor the agent opened was started by a person")
    var editorShell = editorTerminal
    editorShell[330] = (320, .prompt, "/dev/ttys001")
    editorShell[340] = (330, .agent, "/dev/ttys001")
    expect(started(in: editorShell).isEmpty, "So was one in that editor's own shell, on the agent's terminal")
    editorShell[330] = (320, .shell, "/dev/ttys001")
    expect(started(in: editorShell).isEmpty, "And one a person ran from the editor as a single command")
    editorShell[310] = (300, .shell, "/dev/ttys001")
    editorShell[320] = (310, .other, "/dev/ttys001")
    expect(started(in: editorShell).isEmpty, "A command shell above the editor changes nothing")

    let editorApp: Tree = [90: (1, .editor, nil), 95: (90, .prompt, "/dev/ttys002"), 310: (95, .agent, "/dev/ttys002"), 96: (90, .shell, nil), 311: (96, .agent, nil)]
    expect(started(in: editorApp).isEmpty, "An agent under an editor app was started by a person, though the app counts as a provider's process")

    // An agent's command opens an editor app; a person then works in it. The app is
    // tracked in the first tree, and in the second it is a program like any other.
    let openedApp: Tree = [60: (1, .other, nil), 100: (60, .agent, nil), 150: (100, .shell, nil), 190: (150, .editor, nil), 195: (190, .prompt, "/dev/ttys003"), 196: (195, .agent, "/dev/ttys003"), 197: (190, .agent, nil)]
    expect(started(in: openedApp).isEmpty, "An editor app an agent's command opened is not a run, and nothing under it is")
    var untracked = openedApp
    untracked[190] = (150, .other, nil)
    expect(started(in: untracked).isEmpty, "The same holds when the app is not a provider that is tracked")

    // Under a run: on a terminal of its own, or under a prompt.
    var underRun = tree
    underRun[250] = (200, .agent, "/dev/ttys009")
    expect(!started(in: underRun).contains(250), "Under a run, an agent on a terminal of its own is not part of it")
    underRun[260] = (200, .prompt, nil)
    underRun[270] = (260, .agent, nil)
    expect(!started(in: underRun).contains(270), "Nor is one under a prompt beneath the run")

    var cut = tree
    cut[150] = nil
    expect(!started(in: cut).contains(200), "With a parent that cannot be read, nothing is concluded")

    let loop: Tree = [400: (401, .shell, nil), 401: (400, .shell, nil), 402: (400, .agent, nil)]
    expect(started(in: loop).isEmpty, "A chain that never reaches an agent ends without one")

    expect(ClaudeProvider().runsCommands && CodexProvider().runsCommands && !CursorProvider().runsCommands, "Claude Code and Codex run commands; Cursor is the editor a person types in")

    // MARK: What the scan lists

    var homes: [URL] = []
    func makeHome() -> (home: URL, registry: URL) {
        let home = fm.temporaryDirectory.appending(path: "agentnotch-agentrun-\(UUID().uuidString)", directoryHint: .isDirectory)
        let registry = home.appending(path: ".claude/sessions", directoryHint: .isDirectory)
        try? fm.createDirectory(at: registry, withIntermediateDirectories: true)
        homes.append(home)
        return (home, registry)
    }

    func writeChat(_ id: String, home: URL, folder: String, start: String, end: String, midTurn: Bool = false) {
        let projects = home.appending(path: ".claude/projects/\(folder.replacingOccurrences(of: "/", with: "-"))", directoryHint: .isDirectory)
        try? fm.createDirectory(at: projects, withIntermediateDirectories: true)
        let first = #"{"type":"user","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(start)","entrypoint":"claude-vscode","message":{"content":"go"}}"#
        let last = midTurn
            ? #"{"type":"assistant","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(end)","message":{"model":"claude-sonnet-4","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_\#(id)","name":"WebFetch"}],"usage":{"input_tokens":10}}}"#
            : #"{"type":"assistant","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(end)","message":{"model":"claude-sonnet-4","stop_reason":"end_turn","usage":{"input_tokens":10}}}"#
        let file = projects.appending(path: "\(id).jsonl")
        try? Data(([first, last].joined(separator: "\n") + "\n").utf8).write(to: file)
        try? fm.setAttributes([.modificationDate: date(end)], ofItemAtPath: file.path)
    }

    func writeRecord(_ pid: Int32, in registry: URL, session: String, started: String, folder: String) {
        let record = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"\#(folder)","startedAt":\#(ms(started)),"status":"busy","entrypoint":"claude-vscode"}"#
        try? Data(record.utf8).write(to: registry.appending(path: "\(pid).json"))
    }

    func process(_ pid: Int32, started: String, folder: String) -> AgentProcess {
        AgentProcess(pid: pid, parentPID: 500, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: folder, tty: nil, accountHome: nil, isExecuting: false, startTime: date(started))
    }

    func scan(_ scanner: SessionScanner, _ processes: [AgentProcess], startedByAgent: [AgentProcess] = []) -> DashboardSnapshot {
        scanned(scanner, .init(table: ProcessTable(processes: processes, startedByAgent: startedByAgent), now: date(now)))
    }

    func session(_ snapshot: DashboardSnapshot, _ id: String) -> AgentSession? {
        snapshot.sessions.first { $0.id == "claude:\(id)" }
    }

    func rows(_ snapshot: DashboardSnapshot) -> [String] {
        snapshot.openSessions(for: "claude", now: date(now)).map(\.id).sorted()
    }

    // A chat someone has open, and a run its agent started in a folder of its own,
    // where an older chat was left.
    let one = makeHome()
    writeChat("parent", home: one.home, folder: work, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:00Z", midTurn: true)
    writeRecord(100, in: one.registry, session: "parent", started: "2026-08-30T10:00:00Z", folder: work)
    writeChat("old", home: one.home, folder: elsewhere, start: "2026-08-30T09:00:10Z", end: "2026-08-30T09:20:00Z")
    writeChat("run", home: one.home, folder: elsewhere, start: "2026-08-30T10:19:10Z", end: "2026-08-30T10:20:30Z", midTurn: true)
    writeRecord(200, in: one.registry, session: "run", started: "2026-08-30T10:19:00Z", folder: elsewhere)
    let parent = process(100, started: "2026-08-30T10:00:00Z", folder: work)
    let run = process(200, started: "2026-08-30T10:19:00Z", folder: elsewhere)

    // As it was, with the run's process taken for anyone's: it is a row.
    let before = scan(SessionScanner(home: one.home, plugins: [ClaudeProvider()]), [parent, run])
    expect(rows(before) == ["claude:parent", "claude:run"], "A process with a record, in the list like any other, is a row")

    let scanner = SessionScanner(home: one.home, plugins: [ClaudeProvider()])
    let during = scan(scanner, [parent], startedByAgent: [run])
    expect(rows(during) == ["claude:parent"] && session(during, "parent")?.processIdentifier == 100, "A run an agent started is not a row, and the chat that started it keeps its own")
    expect(session(during, "run") == nil, "The run's session is not in the scan at all, so nothing is announced for it")
    expect(!during.running.contains { $0.process.pid == 200 } && during.lingering.isEmpty, "Its process is not offered for ending")
    expect(session(during, "old")?.processIdentifier == nil, "Its process is matched to no other chat in its folder")

    // The run ends: Claude Code takes its record away and the process is gone.
    try? fm.removeItem(at: one.registry.appending(path: "200.json"))
    let after = scan(scanner, [parent])
    expect(session(after, "run") == nil && rows(after) == ["claude:parent"], "Once it has ended, the same scanner still leaves it out")

    // After a restart nothing says it was a run; it is one more closed chat.
    let restarted = scan(SessionScanner(home: one.home, plugins: [ClaudeProvider()]), [parent])
    expect(session(restarted, "run") != nil && rows(restarted) == ["claude:parent"], "A scanner that never saw the process lists it as a chat that is closed")

    // Later a person resumes the run's conversation: it is theirs now.
    writeRecord(250, in: one.registry, session: "run", started: "2026-08-30T10:20:40Z", folder: elsewhere)
    let resumed = process(250, started: "2026-08-30T10:20:40Z", folder: elsewhere)
    let opened = scan(scanner, [parent, resumed])
    expect(rows(opened) == ["claude:parent", "claude:run"] && session(opened, "run")?.processIdentifier == 250 && opened.sharedSessions.isEmpty, "A run a person resumes afterwards is a row again, with their process")
    try? fm.removeItem(at: one.registry.appending(path: "250.json"))
    expect(session(scan(scanner, [parent]), "run") != nil, "And it stays a chat once they close it")

    // A person resumes it while the agent's own process still runs.
    let both = makeHome()
    writeChat("run", home: both.home, folder: elsewhere, start: "2026-08-30T10:19:10Z", end: "2026-08-30T10:20:30Z", midTurn: true)
    writeRecord(200, in: both.registry, session: "run", started: "2026-08-30T10:19:00Z", folder: elsewhere)
    writeRecord(250, in: both.registry, session: "run", started: "2026-08-30T10:20:40Z", folder: elsewhere)
    let bothScanner = SessionScanner(home: both.home, plugins: [ClaudeProvider()])
    _ = scan(bothScanner, [], startedByAgent: [run])
    let bothLive = scan(bothScanner, [resumed], startedByAgent: [run])
    expect(rows(bothLive) == ["claude:run"] && session(bothLive, "run")?.processIdentifier == 250, "With both live, the person's process is the row")
    expect(bothLive.sharedSessions == ["claude:run"] && ApprovalGate.process(for: bothLive.sessions[0], running: bothLive.running, shared: bothLive.sharedSessions) == nil,
           "And which of the two asked for a permission is not known, so the card leaves it to Claude")

    // A run in the folder of the chat that started it.
    let two = makeHome()
    writeChat("parent", home: two.home, folder: work, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:00Z", midTurn: true)
    writeRecord(100, in: two.registry, session: "parent", started: "2026-08-30T10:00:00Z", folder: work)
    writeChat("run", home: two.home, folder: work, start: "2026-08-30T10:19:10Z", end: "2026-08-30T10:20:30Z", midTurn: true)
    writeRecord(200, in: two.registry, session: "run", started: "2026-08-30T10:19:00Z", folder: work)
    let sameFolder = scan(SessionScanner(home: two.home, plugins: [ClaudeProvider()]), [parent], startedByAgent: [process(200, started: "2026-08-30T10:19:00Z", folder: work)])
    expect(rows(sameFolder) == ["claude:parent"] && session(sameFolder, "parent")?.processIdentifier == 100 && session(sameFolder, "run") == nil, "A run in the same folder takes nothing from the chat that started it")

    // A record left by an earlier process with the same pid proves nothing about the run.
    let three = makeHome()
    writeChat("earlier", home: three.home, folder: elsewhere, start: "2026-08-30T08:00:10Z", end: "2026-08-30T08:20:00Z")
    writeRecord(200, in: three.registry, session: "earlier", started: "2026-08-30T08:00:00Z", folder: elsewhere)
    let reused = scan(SessionScanner(home: three.home, plugins: [ClaudeProvider()]), [], startedByAgent: [run])
    expect(session(reused, "earlier") != nil, "A record of an earlier process with a run's pid does not hide that process's chat")

    for home in homes { try? fm.removeItem(at: home) }
}
