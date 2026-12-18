import AgentNotchCore
import Foundation

/// A session with no registry record of its own, beside processes that have one, is
/// matched to a process by folder. `/clear`, or a resume inside a running session,
/// leaves such a session behind: the process's record then names another conversation.
/// Closing it safely needs proof that no live process is its own, and these are the
/// cases where there is none. Any change to that matching must leave them as they are.
@MainActor func runClearedChecks() {
    let fm = FileManager.default
    let root = "/Users/test/work/cleared"
    let ms = { (value: String) in Int(date(value).timeIntervalSince1970 * 1000) }
    var homes: [URL] = []

    func makeHome() -> (home: URL, projects: URL, registry: URL) {
        let home = fm.temporaryDirectory.appending(path: "agentnotch-cleared-\(UUID().uuidString)", directoryHint: .isDirectory)
        let projects = home.appending(path: ".claude/projects/-Users-test-work-cleared", directoryHint: .isDirectory)
        let registry = home.appending(path: ".claude/sessions", directoryHint: .isDirectory)
        for directory in [projects, registry] { try? fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        homes.append(home)
        return (home, projects, registry)
    }

    /// A chat that ends on a finished turn, or mid-turn on an open tool call, which
    /// reads as working for a while.
    func writeChat(_ id: String, in projects: URL, start: String, end: String, midTurn: Bool = false, terminal: Bool = false, folder: String = root) {
        let last = midTurn
            ? #"{"type":"assistant","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(end)","message":{"model":"claude-sonnet-4","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_\#(id)","name":"WebFetch"}],"usage":{"input_tokens":10}}}"#
            : #"{"type":"assistant","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(end)","message":{"model":"claude-sonnet-4","stop_reason":"end_turn","usage":{"input_tokens":10}}}"#
        let first = #"{"type":"user","cwd":"\#(folder)","sessionId":"\#(id)","timestamp":"\#(start)","entrypoint":"\#(terminal ? "cli" : "claude-vscode")","message":{"content":"go"}}"#
        let file = projects.appending(path: "\(id).jsonl")
        try? Data(([first, last].joined(separator: "\n") + "\n").utf8).write(to: file)
        try? fm.setAttributes([.modificationDate: date(end)], ofItemAtPath: file.path)
    }

    /// A record as Claude Code writes it. `movedAt` is the stamp it adds when the
    /// process moves to this conversation from another one.
    func writeRecord(_ pid: Int32, in registry: URL, session: String, started: String?, movedAt: String? = nil, waiting: Bool = false, folder: String = root, written: String? = nil) {
        let moved = movedAt.map { #""sessionSince":\#(ms($0)),"# } ?? ""
        let status = waiting ? #""status":"waiting","waitingFor":"permission","# : #""status":"busy","#
        let record = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"\#(folder)",\#(started.map { #""startedAt":\#(ms($0)),"# } ?? "")\#(moved)\#(status)"entrypoint":"claude-vscode"}"#
        let file = registry.appending(path: "\(pid).json")
        try? Data(record.utf8).write(to: file)
        if let written { try? fm.setAttributes([.modificationDate: date(written)], ofItemAtPath: file.path) }
    }

    func process(_ pid: Int32, started: String, tty: String? = nil, folder: String = root) -> AgentProcess {
        AgentProcess(pid: pid, parentPID: 500, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: folder, tty: tty, accountHome: nil, isExecuting: false, startTime: date(started))
    }

    func scan(_ home: URL, _ processes: [AgentProcess], now: String = "2026-08-30T10:21:00Z") -> DashboardSnapshot {
        scanned(SessionScanner(home: home, plugins: [ClaudeProvider()]), .init(table: ProcessTable(processes: processes), now: date(now)))
    }

    func session(_ snapshot: DashboardSnapshot, _ id: String) -> AgentSession? {
        snapshot.sessions.first { $0.id == "claude:\(id)" }
    }

    func rows(_ snapshot: DashboardSnapshot, now: String = "2026-08-30T10:21:00Z") -> [String] {
        snapshot.openSessions(for: "claude", now: date(now)).map(\.id).sorted()
    }

    // MARK: No record, or one not proved to be the live process's own

    // No record anywhere, as an older Claude Code leaves it: a chat is matched to the
    // process in its folder.
    let plain = makeHome()
    writeChat("before", in: plain.projects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:00Z", midTurn: true)
    let plainScan = scan(plain.home, [process(300, started: "2026-08-30T10:00:00Z")])
    expect(rows(plainScan) == ["claude:before"] && session(plainScan, "before")?.processIdentifier == 300, "With no record at all, a chat is still matched to the process in its folder")

    // A record left by an earlier process with the same pid says nothing about this one.
    writeRecord(300, in: plain.registry, session: "next", started: "2026-08-30T08:00:00Z")
    let reusedScan = scan(plain.home, [process(300, started: "2026-08-30T10:00:00Z")])
    expect(rows(reusedScan) == ["claude:before"] && session(reusedScan, "before")?.processIdentifier == 300, "A record of an earlier process with the same pid does not take the process away from the chat")

    // A record that is not proved to be the live process's own: it has no start time,
    // or was written before the process started, as one left by an earlier process
    // with the same pid would be. The busy chat on that process stays a row, on it.
    for (label, started, written) in [("no start time", String?.none, String?.none), ("written before the process started", "2026-08-30T10:00:00Z", "2026-08-30T08:00:00Z")] {
        let unproved = makeHome()
        writeChat("before", in: unproved.projects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:00Z", midTurn: true)
        writeRecord(300, in: unproved.registry, session: "gone", started: started, written: written)
        let unprovedScan = scan(unproved.home, [process(300, started: "2026-08-30T10:00:00Z")])
        expect(rows(unprovedScan) == ["claude:before"] && session(unprovedScan, "before")?.processIdentifier == 300 && session(unprovedScan, "before")?.state == .working,
               "A record not proved to be the live process's own does not take the process away from the chat (\(label))")

        // The same beside a second process whose record is proved.
        writeChat("other", in: unproved.projects, start: "2026-08-30T09:00:10Z", end: "2026-08-30T10:19:00Z", midTurn: true)
        writeRecord(305, in: unproved.registry, session: "other", started: "2026-08-30T09:00:00Z")
        let pairScan = scan(unproved.home, [process(300, started: "2026-08-30T10:00:00Z"), process(305, started: "2026-08-30T09:00:00Z")])
        expect(rows(pairScan) == ["claude:before", "claude:other"] && session(pairScan, "before")?.processIdentifier == 300 && session(pairScan, "other")?.processIdentifier == 305
               && session(pairScan, "before")?.state == .working,
               "Beside a proved record too, the chat on the process with the unproved one keeps its row and process (\(label))")
    }

    // MARK: A process with no record beside recorded ones

    // A chat with no record on a process of its own that has none, beside a recorded chat.
    let mixed = makeHome()
    writeChat("loose", in: mixed.projects, start: "2026-08-30T10:10:00Z", end: "2026-08-30T10:20:30Z", midTurn: true)
    writeChat("other", in: mixed.projects, start: "2026-08-30T09:00:10Z", end: "2026-08-30T10:20:50Z", midTurn: true)
    writeRecord(301, in: mixed.registry, session: "other", started: "2026-08-30T09:00:00Z")
    let mixedScan = scan(mixed.home, [process(298, started: "2026-08-30T10:09:00Z"), process(301, started: "2026-08-30T09:00:00Z")])
    expect(rows(mixedScan) == ["claude:loose", "claude:other"] && session(mixedScan, "loose")?.processIdentifier == 298 && session(mixedScan, "other")?.processIdentifier == 301,
           "A chat with no record, on a process with none, is a row of its own beside a recorded chat")

    // A cleared editor chat, a second recorded editor chat, and a busy terminal chat
    // with no record on its own process: the cleared chat is not moved to the
    // terminal's process, where it would take that chat's row by being the newer.
    let beside = makeHome()
    writeChat("before", in: beside.projects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:00Z", midTurn: true)
    writeChat("other", in: beside.projects, start: "2026-08-30T09:00:10Z", end: "2026-08-30T10:20:02Z", midTurn: true)
    writeChat("shell", in: beside.projects, start: "2026-08-30T09:30:00Z", end: "2026-08-30T10:19:50Z", midTurn: true, terminal: true)
    writeRecord(300, in: beside.registry, session: "next", started: "2026-08-30T10:00:00Z", movedAt: "2026-08-30T10:20:00Z")
    writeRecord(301, in: beside.registry, session: "other", started: "2026-08-30T09:00:00Z")
    let besideScan = scan(beside.home, [process(300, started: "2026-08-30T10:00:00Z"), process(301, started: "2026-08-30T09:00:00Z"), process(302, started: "2026-08-30T09:29:00Z", tty: "ttys004")])
    expect(rows(besideScan).contains("claude:other") && rows(besideScan).contains("claude:shell")
           && session(besideScan, "other")?.processIdentifier == 301 && session(besideScan, "shell")?.processIdentifier == 302,
           "Beside a terminal chat with no record, the recorded chat and the terminal chat each keep their row and process")

    // Terminals with no record in a project and its subfolders, and a recorded process
    // in another subfolder that has just cleared: both busy chats stay rows.
    let api = root + "/api"
    let web = root + "/web"
    for abandoned in [false, true] {
        let nested = makeHome()
        let apiProjects = nested.home.appending(path: ".claude/projects/-Users-test-work-cleared-api", directoryHint: .isDirectory)
        try? fm.createDirectory(at: apiProjects, withIntermediateDirectories: true)
        writeChat("inapi", in: apiProjects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:10Z", midTurn: true, terminal: true, folder: api)
        writeChat("inroot", in: nested.projects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:20Z", midTurn: true, terminal: true)
        writeRecord(300, in: nested.registry, session: "next", started: "2026-08-30T10:00:00Z", movedAt: "2026-08-30T10:20:00Z", folder: web)
        // The chat in the subfolder runs on its own process, or was abandoned and has none.
        let own = abandoned ? [] : [process(301, started: "2026-08-30T10:00:00Z", tty: "ttys002", folder: api)]
        let table = [process(300, started: "2026-08-30T10:00:00Z", tty: "ttys001", folder: web)] + own + [process(302, started: "2026-08-30T10:00:00Z", tty: "ttys003")]
        let nestedScan = scan(nested.home, table)
        expect(rows(nestedScan) == ["claude:inapi", "claude:inroot"] && session(nestedScan, "inroot")?.isClosed == false && session(nestedScan, "inapi")?.isClosed == false
               && session(nestedScan, "inroot")?.state == .working && session(nestedScan, "inapi")?.state == .working,
               "Two busy terminal chats with no record, in a project and a subfolder, both stay rows beside a recorded process that cleared\(abandoned ? ", also when one of them has no process left" : "")")
    }

    // A busy terminal chat with no record, resumed after its project folder was moved:
    // its transcript is filed under the new folder and still names the old one, which
    // only the recorded process in the folder above overlaps.
    let moved = makeHome()
    let movedProjects = moved.home.appending(path: ".claude/projects/-Users-test-work-cleared-new-home", directoryHint: .isDirectory)
    try? fm.createDirectory(at: movedProjects, withIntermediateDirectories: true)
    writeChat("moved", in: movedProjects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:20Z", midTurn: true, terminal: true, folder: root + "/old-place")
    writeRecord(300, in: moved.registry, session: "next", started: "2026-08-30T10:00:00Z", movedAt: "2026-08-30T10:20:00Z")
    let movedTable = [process(300, started: "2026-08-30T10:00:00Z", tty: "ttys001"), process(301, started: "2026-08-30T10:00:00Z", tty: "ttys002", folder: root + "/new-home")]
    let movedScan = scan(moved.home, movedTable)
    expect(rows(movedScan) == ["claude:moved"] && session(movedScan, "moved")?.isClosed == false && session(movedScan, "moved")?.state == .working,
           "A busy chat with no record, resumed after its folder was moved, stays a row while its own process has no record")

    // Two busy terminal chats started in the home folder, one with a record and one
    // without, beside a recorded process in a project that has just cleared. A process
    // in the home folder, or at the disk root, matches no folder.
    for place in ["home", "disk root"] {
        let atHome = makeHome()
        let homePath = atHome.home.standardizedFileURL.path
        let top = place == "home" ? homePath : "/"
        let homeProjects = atHome.home.appending(path: ".claude/projects/\(String(homePath.map { $0.isLetter || $0.isNumber ? $0 : "-" }))", directoryHint: .isDirectory)
        try? fm.createDirectory(at: homeProjects, withIntermediateDirectories: true)
        writeChat("known", in: homeProjects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:10Z", midTurn: true, terminal: true, folder: homePath)
        writeChat("loose", in: homeProjects, start: "2026-08-30T10:00:10Z", end: "2026-08-30T10:20:20Z", midTurn: true, terminal: true, folder: homePath)
        writeRecord(300, in: atHome.registry, session: "next", started: "2026-08-30T10:00:00Z", movedAt: "2026-08-30T10:20:00Z", folder: homePath + "/project")
        writeRecord(301, in: atHome.registry, session: "known", started: "2026-08-30T10:00:00Z", folder: homePath)
        let table = [
            process(300, started: "2026-08-30T10:00:00Z", tty: "ttys001", folder: homePath + "/project"),
            process(301, started: "2026-08-30T10:00:00Z", tty: "ttys002", folder: homePath),
            process(302, started: "2026-08-30T10:00:00Z", tty: "ttys003", folder: top)
        ]
        let homeScan = scan(atHome.home, table)
        expect(rows(homeScan) == ["claude:known", "claude:loose"] && session(homeScan, "loose")?.state == .working && session(homeScan, "known")?.processIdentifier == 301,
               "Two busy chats started in the home folder both stay rows while one process, in the \(place), has no record")
    }

    for home in homes { try? fm.removeItem(at: home) }
}
