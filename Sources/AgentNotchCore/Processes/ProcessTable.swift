import Darwin
import Foundation

/// One running agent process, as libproc reports it.
public struct AgentProcess: Sendable, Hashable {
    public let pid: pid_t
    public let parentPID: pid_t
    public let providerID: String
    public let executablePath: String
    /// Standardised working directory.
    public let workingDirectory: String
    /// Controlling terminal, such as `/dev/ttys003`, when the process has one.
    public let tty: String?
    /// The account home the process was started under, from its environment.
    public let accountHome: String?
    /// A shell child is running under this process right now: a command tool is
    /// executing, which a prompt never has because nothing was approved.
    public let isExecuting: Bool
    /// When the kernel started this process. A harness's own record of a session's
    /// pid is trusted only while this agrees with it, because a pid outlives no
    /// process and the system hands it on.
    public let startTime: Date?

    public init(pid: pid_t, parentPID: pid_t, providerID: String, executablePath: String, workingDirectory: String, tty: String?, accountHome: String?, isExecuting: Bool, startTime: Date? = nil) {
        self.pid = pid
        self.parentPID = parentPID
        self.providerID = providerID
        self.executablePath = executablePath
        self.workingDirectory = workingDirectory
        self.tty = tty
        self.accountHome = accountHome
        self.isExecuting = isExecuting
        self.startTime = startTime
    }

    /// Asks this process alone to exit: SIGTERM, which lets the harness finish
    /// writing so the conversation can be resumed, or SIGKILL for one that ignored
    /// it. Refused when the start time is unknown, since nothing then proves the pid
    /// is still this process.
    @discardableResult
    public func end(force: Bool = false) -> Bool {
        guard let startTime else { return false }
        return ProcessInfoReader.signal(pid, parent: parentPID, startedAt: startTime, signal: force ? SIGKILL : SIGTERM)
    }
}

/// What the process table says about each workspace.
///
/// Thresholds can only guess when a silent session is gone, and a transcript
/// cannot tell a command that is still running from a prompt that is still
/// waiting: both are one open `Bash` call. The process table knows both. Every
/// session runs its own agent binary, usually with the workspace as its working
/// directory, a closed window or terminal takes that process with it, and a
/// running command tool shows as a shell child of that process. Read natively
/// through libproc, so no subprocess is spawned; the whole table costs about ten
/// milliseconds.
public struct ProcessTable: Sendable, Hashable {
    public static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "nu", "pwsh"]

    public let processes: [AgentProcess]
    /// Agent processes that another agent started with a command of its own, such as
    /// an agent that ran `claude -p`. Nobody opened them, so they are not in
    /// `processes` and nothing is matched to them; they are kept here so the scan can
    /// tell which sessions are theirs and leave those out too.
    public let startedByAgent: [AgentProcess]

    public init(processes: [AgentProcess], startedByAgent: [AgentProcess] = []) {
        self.processes = processes
        self.startedByAgent = startedByAgent
    }

    /// What a shell is there for: to run one command and end, as an agent's command
    /// tool starts it (`zsh -c ...`, `bash -lc ...`), or anything else, such as
    /// waiting at a prompt for a person.
    public enum ShellUse: Sendable {
        case command, other

        /// By its arguments: `-c`, alone or among other single-letter options, before
        /// anything that is not an option. Arguments that cannot be read say nothing.
        /// PowerShell's `-NoExit` (or `-noe`) stays at a prompt after the command.
        public init(arguments: [String]?) {
            let options = (arguments ?? []).dropFirst().prefix { $0.hasPrefix("-") }
            let command = options.contains { !$0.hasPrefix("--") && $0.contains("c") }
            let stays = options.contains { $0.lowercased().hasPrefix("-noe") }
            self = command && !stays ? .command : .other
        }
    }

    /// The agent right above `pid`, and how many command shells sit between the two.
    /// Nil when anything else is between them, be it a prompt, an editor, a script or
    /// a parent that cannot be read, or when there is no agent above at all.
    static func agentAbove(_ pid: pid_t, parentOf: (pid_t) -> pid_t?, shell: (pid_t) -> ShellUse?, isAgent: (pid_t) -> Bool) -> (pid: pid_t, shells: Int)? {
        var current = pid
        var shells = 0
        for _ in 0..<64 {
            guard let parent = parentOf(current), parent > 1 else { return nil }
            if isAgent(parent) { return (parent, shells) }
            guard shell(parent) == .command else { return nil }
            shells += 1
            current = parent
        }
        return nil
    }

    /// Which of `agents` another agent started with a command of its own. This is
    /// kept narrow on purpose, since the cost of a wrong yes is a chat someone has
    /// open going missing, and the cost of a wrong no is one row too many, as before.
    /// For one of them, all of this holds:
    /// - it runs commands itself, and so does the agent above it (`runsCommands`).
    ///   An editor app is neither: a person works in it;
    /// - between the two there are command shells and nothing else, at least one:
    ///   `agent`, `zsh -c ...`, `claude -p ...`. With anything else in between, an
    ///   editor the agent opened for someone, a prompt, a script, there may be a
    ///   person at it, and the process is listed as before;
    /// - it has no terminal of its own (`ownTerminal`): none at all, or the one the
    ///   agent above has.
    /// An agent directly under such a process, with no terminal of its own, is part of
    /// that run: the native program an npm launcher starts.
    /// A command a person types into an agent's own shell escape (`!` in Claude Code
    /// or Codex) has the same shape and is left out the same way. It runs without a
    /// screen of its own either way, and a session it resumed is a chat again as soon
    /// as someone opens it (`SessionScanner.agentRuns`).
    public static func startedByAgent(
        among agents: [pid_t],
        parentOf: (pid_t) -> pid_t?,
        shell: (pid_t) -> ShellUse?,
        runsCommands: (pid_t) -> Bool?,
        ownTerminal: (_ pid: pid_t, _ agentAbove: pid_t) -> Bool
    ) -> Set<pid_t> {
        var above: [pid_t: (pid: pid_t, shells: Int)] = [:]
        for pid in agents where runsCommands(pid) == true {
            guard let parent = agentAbove(pid, parentOf: parentOf, shell: shell, isAgent: { runsCommands($0) != nil }) else { continue }
            if !ownTerminal(pid, parent.pid) { above[pid] = parent }
        }
        var started = Set(above.filter { runsCommands($0.value.pid) == true && $0.value.shells > 0 }.keys)
        var grew = true
        while grew {
            let under = above.filter { !started.contains($0.key) && $0.value.shells == 0 && started.contains($0.value.pid) }.keys
            started.formUnion(under)
            grew = !under.isEmpty
        }
        return started
    }

    public func processes(for providerID: String) -> [AgentProcess] {
        processes.filter { $0.providerID == providerID }
    }

    /// Agent processes whose working directory is the session's workspace, or a
    /// folder above or below it.
    public func processes(matching session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AgentProcess] {
        // Standardised once, not once per process: standardising a path asks the file
        // system about it, and this runs several times a session on every scan. Per
        // process, it was a quarter of the scan.
        let cwd = session.standardizedCWD
        let homePath = home.standardizedFileURL.path

        return processes(for: session.providerID).filter {
            WindowMatching.isWorkspacePath($0.workingDirectory, homePath: homePath)
                && Self.overlap(cwd, $0.workingDirectory)
        }
    }

    /// The process most likely to be this session's: a terminal session's agent has a
    /// controlling tty and an editor extension's has none. An editor row and a
    /// terminal row for the same folder otherwise picked the same process.
    public func process(for session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AgentProcess? {
        process(for: session, among: processes(matching: session, home: home))
    }

    private func process(for session: AgentSession, among matching: [AgentProcess]) -> AgentProcess? {
        if let pid = session.processIdentifier, let known = matching.first(where: { $0.pid == pid }) { return known }
        switch session.source {
        case .terminal: return matching.first { $0.tty != nil } ?? matching.first
        case .editor: return matching.first { $0.tty == nil } ?? matching.first
        case .unknown: return matching.first
        }
    }

    /// The session as the table sees it.
    ///
    /// No process for the provider at all means nothing is running. A process in
    /// the session's workspace keeps it alive, and a shell child under it turns an
    /// open call from "waiting" back into "working". When every process has a
    /// workspace directory and none matches, the session is dead. Some agents run
    /// with `/` as their directory (the Codex extension's server does), and then
    /// the table cannot say which workspace they serve, so the session is left as
    /// the transcript judged it.
    /// A command is running for this session right now: a shell is live under the
    /// process the session belongs to. Nil when no process could be matched, which
    /// is not the same as "nothing is running" and must not be read as one.
    public func isExecuting(_ session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool? {
        let all = processes(for: session.providerID)
        guard !all.isEmpty else { return nil }
        // An exact process, recorded by the harness, outranks a folder match.
        if let pid = session.processIdentifier, let exact = all.first(where: { $0.pid == pid }) { return exact.isExecuting }
        let matching = processes(matching: session, home: home)
        return matching.isEmpty ? nil : matching.contains(where: \.isExecuting)
    }

    public func apply(to session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AgentSession {
        guard session.state != .idle else { return session }
        let all = processes(for: session.providerID)
        guard !all.isEmpty else { return Self.dead(session) }
        // An exact process, recorded by the harness, outranks a folder match.
        if let pid = session.processIdentifier, let exact = all.first(where: { $0.pid == pid }) {
            var settled = session
            if session.state == .waiting, exact.isExecuting { settled.state = .working }
            return settled
        }
        let matching = processes(matching: session, home: home)
        if !matching.isEmpty {
            var settled = session
            settled.processIdentifier = process(for: session, among: matching)?.pid
            if session.state == .waiting, matching.contains(where: \.isExecuting) { settled.state = .working }
            return settled
        }
        let homePath = home.standardizedFileURL.path
        let unlocated = all.filter { !WindowMatching.isWorkspacePath($0.workingDirectory, homePath: homePath) }
        return unlocated.isEmpty ? Self.dead(session) : session
    }

    /// Nothing runs for the session: no process for its provider, or none in its folder
    /// while every process has a folder of its own. A process with `/` as its directory
    /// could serve any folder, so then the answer is no.
    public func isClosed(_ session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let all = processes(for: session.providerID)
        guard !all.isEmpty else { return true }
        guard processes(matching: session, home: home).isEmpty else { return false }

        let homePath = home.standardizedFileURL.path
        return all.allSatisfy { WindowMatching.isWorkspacePath($0.workingDirectory, homePath: homePath) }
    }

    /// A newer process has taken this one's place: its parent started another in the
    /// same folder after this one, and after `since`. Claude Code's editor extension
    /// starts a process for each conversation its panel opens and leaves the one it
    /// moved on from running until the window closes, so a session that was quiet
    /// when its sibling started is a conversation no panel shows any more.
    public func isSuperseded(_ pid: pid_t, since: Date) -> Bool {
        guard let process = processes.first(where: { $0.pid == pid }) else { return false }
        let floor = max(since, process.startTime ?? since)
        return siblings(of: process).contains { $0.startTime.map { $0 > floor } == true }
    }

    /// Another process from the same parent in the same folder, older or newer. A
    /// panel that switches back to an older conversation leaves the newer one
    /// running too, so start times alone cannot say which one is on screen.
    public func hasSibling(_ pid: pid_t) -> Bool {
        guard let process = processes.first(where: { $0.pid == pid }) else { return false }
        return !siblings(of: process).isEmpty
    }

    private func siblings(of process: AgentProcess) -> [AgentProcess] {
        processes.filter { other in
            other.pid != process.pid
                && other.providerID == process.providerID
                && other.parentPID == process.parentPID
                && other.workingDirectory == process.workingDirectory
        }
    }

    static func dead(_ session: AgentSession) -> AgentSession {
        var settled = session
        settled.state = .idle
        settled.completionSignal = false
        settled.backgroundWork = []
        settled.pendingCalls = []
        settled.processIdentifier = nil
        return settled
    }

    public static func isAlive(_ cwd: String, in workspaces: Set<String>) -> Bool {
        let path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        return workspaces.contains { overlap(path, $0) }
    }

    /// Same folder, or one above or below it: a session can `cd` into a subfolder,
    /// and an editor can launch the agent from a parent. Compared on path
    /// boundaries, so `acme` never matches `acme-two`.
    static func overlap(_ a: String, _ b: String) -> Bool {
        a == b || b.hasPrefix(a + "/") || a.hasPrefix(b + "/")
    }

    /// Nil when the table could not be read. A failed probe must never report a
    /// running session as dead, so callers treat nil as "unknown" and change nothing.
    public static func read(plugins: [any ProviderPlugin]) -> ProcessTable? {
        // Our own path must be readable, or the API is not available to this process.
        guard ProcessInfoReader.executablePath(of: getpid()) != nil else { return nil }
        // Ask for the size first: a fixed buffer silently drops processes on a busy
        // machine, and kern.maxproc is already above 8000 on current systems.
        let needed = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0))
        guard needed > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: needed / MemoryLayout<pid_t>.size + 64)
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return nil }
        let live = pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
        let byName: [String: any ProviderPlugin] = plugins.reduce(into: [:]) { table, plugin in
            for name in plugin.processNames { table[name] = plugin }
        }
        let nodePlugins = plugins.filter { !$0.nodeScriptMarkers.isEmpty }
        struct Partial { let pid: pid_t; let info: proc_bsdinfo; let plugin: any ProviderPlugin; let path: String; let cwd: String }
        var agents: [pid_t: Partial] = [:]
        for pid in live {
            guard let info = ProcessInfoReader.bsdInfo(of: pid) else { continue }
            // `proc_pidpath` resolves symlinks, so the native installer's `claude`
            // reports a file named by its version; the invoked name in `pbi_comm` is
            // what the user typed. Both are tried. An npm install is `node cli.js`,
            // recognised by its script path.
            let comm = ProcessInfoReader.commandName(info)
            let path = ProcessInfoReader.executablePath(of: pid) ?? comm
            var plugin = byName[comm] ?? byName[URL(fileURLWithPath: path).lastPathComponent]
            if plugin == nil, !nodePlugins.isEmpty, comm == "node" || URL(fileURLWithPath: path).lastPathComponent == "node" {
                let script = ProcessInfoReader.arguments(of: pid)?.dropFirst().first ?? ""
                plugin = nodePlugins.first { candidate in candidate.nodeScriptMarkers.contains { script.contains($0) } }
            }
            guard let plugin, let cwd = ProcessInfoReader.workingDirectory(of: pid) else { continue }
            agents[pid] = Partial(pid: pid, info: info, plugin: plugin, path: path, cwd: URL(fileURLWithPath: cwd).standardizedFileURL.path)
        }
        let started = startedByAgent(
            among: Array(agents.keys),
            parentOf: { ProcessInfoReader.parentPID(of: $0) },
            shell: { pid in
                guard let info = ProcessInfoReader.bsdInfo(of: pid), shells.contains(ProcessInfoReader.commandName(info)) else { return nil }
                return ShellUse(arguments: ProcessInfoReader.arguments(of: pid))
            },
            runsCommands: { agents[$0]?.plugin.runsCommands },
            ownTerminal: { pid, parent in
                let terminal = agents[pid].flatMap { ProcessInfoReader.tty($0.info) }
                return terminal != nil && terminal != agents[parent].flatMap { ProcessInfoReader.tty($0.info) }
            }
        )
        var executing = Set<pid_t>()
        for pid in live where agents[pid] == nil {
            guard let info = ProcessInfoReader.bsdInfo(of: pid), agents[pid_t(info.pbi_ppid)] != nil else { continue }
            if shells.contains(ProcessInfoReader.commandName(info)) { executing.insert(pid_t(info.pbi_ppid)) }
        }
        let processes = agents.values.map { partial -> AgentProcess in
            let home = partial.plugin.accountEnvironmentVariable.flatMap { variable in
                ProcessInfoReader.environment(of: partial.pid)?[variable]
            }.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path }
            return AgentProcess(
                pid: partial.pid,
                parentPID: pid_t(partial.info.pbi_ppid),
                providerID: partial.plugin.id,
                executablePath: partial.path,
                workingDirectory: partial.cwd,
                tty: ProcessInfoReader.tty(partial.info),
                accountHome: home,
                isExecuting: executing.contains(partial.pid),
                startTime: ProcessInfoReader.startTime(partial.info)
            )
        }.sorted { $0.pid < $1.pid }
        return ProcessTable(
            processes: processes.filter { !started.contains($0.pid) },
            startedByAgent: processes.filter { started.contains($0.pid) }
        )
    }
}

/// libproc and sysctl reads, one process at a time.
public enum ProcessInfoReader {
    public static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    static func commandName(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { bytes in
            String(cString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    public static func parentPID(of pid: pid_t) -> pid_t? {
        bsdInfo(of: pid).map { pid_t($0.pbi_ppid) }
    }

    /// Parent, grandparent and so on up to launchd, nearest first.
    public static func ancestors(of pid: pid_t) -> [pid_t] {
        var chain: [pid_t] = []
        var current = pid
        while let parent = parentPID(of: current), parent > 1, chain.count < 64 {
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// Every ancestor up to launchd, nearest first, or nil when the chain could not
    /// be read to its end: a parent whose details cannot be read, or one too deep to
    /// follow. A chain cut short says nothing about who is not in it.
    public static func ancestry(of pid: pid_t, parentOf: (pid_t) -> pid_t? = { ProcessInfoReader.parentPID(of: $0) }) -> [pid_t]? {
        var chain: [pid_t] = []
        var current = pid
        while chain.count < 64 {
            guard let parent = parentOf(current) else { return nil }
            guard parent > 1 else { return chain }
            chain.append(parent)
            current = parent
        }
        return nil
    }

    public static func startTime(of pid: pid_t) -> Date? {
        bsdInfo(of: pid).flatMap(startTime)
    }

    static func startTime(_ info: proc_bsdinfo) -> Date? {
        guard info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    /// Sends `signal` to `pid` only while it still names the process that was seen,
    /// under the same parent and with the same start time: between a scan and now it
    /// may have exited and its number been handed on.
    static func signal(_ pid: pid_t, parent: pid_t, startedAt: Date, signal: Int32) -> Bool {
        guard let info = bsdInfo(of: pid),
              pid_t(info.pbi_ppid) == parent,
              startTime(info) == startedAt else { return false }
        return kill(pid, signal) == 0
    }

    /// Whether a shell runs right under `pid`, as a command tool's does. Nil when the
    /// children cannot all be listed, or any child's details cannot be read (one that
    /// exited meanwhile included), which callers must not read as "none".
    public static func runsShell(under pid: pid_t) -> Bool? {
        runsShell(under: pid) { child in bsdInfo(of: child).map(commandName) }
    }

    /// `runsShell(under:)` with the command name of each child from `commandOf`, nil
    /// for one that cannot be read. Separate so the self-test can make a child
    /// unreadable.
    public static func runsShell(under pid: pid_t, commandOf: (pid_t) -> String?) -> Bool? {
        let count = proc_listchildpids(pid, nil, 0)
        guard count >= 0 else { return nil }
        var children = [pid_t](repeating: 0, count: Int(count) + 16)
        let found = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        // The call answers with a count of pids on this system, not bytes. A full
        // buffer may mean more children than it held.
        guard found >= 0, Int(found) < children.count else { return nil }
        var shell = false
        for child in children.prefix(Int(found)) where child > 0 {
            guard let name = commandOf(child) else { return nil }
            if ProcessTable.shells.contains(name) { shell = true }
        }
        return shell
    }

    /// Memory the process holds, as Activity Monitor's Memory column counts it.
    public static func memoryFootprint(of pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }

    /// Controlling terminal device path, `/dev/ttys003`, or nil without one.
    static func tty(_ info: proc_bsdinfo) -> String? {
        guard info.e_tdev != UInt32.max, info.e_tdev != 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 128)
        guard let name = devname_r(dev_t(info.e_tdev), mode_t(S_IFCHR), &buffer, Int32(buffer.count)) else { return nil }
        return "/dev/" + String(cString: name)
    }

    /// The arguments and environment of another process owned by this user, through
    /// `KERN_PROCARGS2`. Needs no permission for same-user processes. Nil for
    /// processes of other users, or ones that have exited.
    static func argumentsAndEnvironment(of pid: pid_t) -> (arguments: [String], environment: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = 4
        // The executable path, then padding.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        func next() -> String? {
            guard index < size else { return nil }
            var end = index
            while end < size, buffer[end] != 0 { end += 1 }
            let value = String(decoding: buffer[index..<end], as: UTF8.self)
            index = end + 1
            return value
        }
        var arguments: [String] = []
        for _ in 0..<argc {
            guard let argument = next() else { break }
            arguments.append(argument)
        }
        // Environment strings, up to the first empty one.
        var environment: [String: String] = [:]
        while let entry = next(), !entry.isEmpty {
            if let separator = entry.firstIndex(of: "=") {
                environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
        }
        return (arguments, environment)
    }

    public static func environment(of pid: pid_t) -> [String: String]? {
        argumentsAndEnvironment(of: pid)?.environment
    }

    /// `argv` of another process owned by this user, `argv[0]` first.
    public static func arguments(of pid: pid_t) -> [String]? {
        argumentsAndEnvironment(of: pid)?.arguments
    }
}
