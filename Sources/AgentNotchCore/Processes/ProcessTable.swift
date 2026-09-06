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

    public init(processes: [AgentProcess]) {
        self.processes = processes
    }

    public func processes(for providerID: String) -> [AgentProcess] {
        processes.filter { $0.providerID == providerID }
    }

    /// Agent processes whose working directory is the session's workspace, or a
    /// folder above or below it.
    public func processes(matching session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AgentProcess] {
        processes(for: session.providerID).filter {
            WindowMatching.isWorkspacePath($0.workingDirectory, home: home)
                && Self.overlap(session.standardizedCWD, $0.workingDirectory)
        }
    }

    /// The process most likely to be this session's: a terminal session's agent has a
    /// controlling tty and an editor extension's has none. An editor row and a
    /// terminal row for the same folder otherwise picked the same process.
    public func process(for session: AgentSession, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AgentProcess? {
        let matching = processes(matching: session, home: home)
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
            settled.processIdentifier = process(for: session, home: home)?.pid
            if session.state == .waiting, matching.contains(where: \.isExecuting) { settled.state = .working }
            return settled
        }
        let unlocated = all.filter { !WindowMatching.isWorkspacePath($0.workingDirectory, home: home) }
        return unlocated.isEmpty ? Self.dead(session) : session
    }

    private static func dead(_ session: AgentSession) -> AgentSession {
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
        return ProcessTable(processes: processes)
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

    static func startTime(_ info: proc_bsdinfo) -> Date? {
        guard info.pbi_start_tvsec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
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
