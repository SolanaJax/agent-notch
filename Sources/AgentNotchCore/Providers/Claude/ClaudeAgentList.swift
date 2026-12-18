import Foundation

/// Claude background sessions, from `claude agents --json --all`, run only while the
/// "background sessions" setting is on.
///
/// A background session has no terminal and often no transcript the scanner would
/// pick, so this is the one place it can be seen. The command only reads: it lists
/// what the login's supervisor knows and changes nothing. A missing CLI, one too old
/// to have the command (2.1.145 for `--json`, 2.1.169 for `--all`), or anything
/// unexpected in its answer means no extra rows, never an error on screen.
public enum ClaudeAgentList {
    /// Long enough for a cold start of the CLI, short enough that a hung one never
    /// holds up the next listing.
    public static let timeout: TimeInterval = 10
    /// The answer is a short list; anything bigger is not it.
    static let maximumOutput = 4 * 1024 * 1024

    /// The CLI, from the places its installers put it, then PATH. An app started from
    /// the Dock has almost nothing on PATH, which is why the usual places come first.
    public static func findExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser, environment: [String: String] = ProcessInfo.processInfo.environment, fileManager: FileManager = .default) -> URL? {
        let usual = [
            home.appendingPathComponent(".local/bin/claude").path,
            home.appendingPathComponent(".claude/local/claude").path,
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            home.appendingPathComponent(".npm-global/bin/claude").path
        ]
        let fromPath = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
        return (usual + fromPath).first { fileManager.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    /// The rows of every login, each listed in turn by `list`. None is started once the
    /// task is cancelled, and then nil, so a listing cut short is not shown.
    public static func eachLogin<Account: Sendable>(_ accounts: [Account], isolation: isolated (any Actor)? = #isolation, _ list: (Account) async -> [AgentSession]) async -> [AgentSession]? {
        var found: [AgentSession] = []
        for account in accounts {
            guard !Task.isCancelled else { return nil }
            found += await list(account)
        }
        return found
    }

    /// Runs the CLI for one login, off the caller's thread, and returns its output,
    /// or nil on any failure or after `timeout`. The default login runs without
    /// `CLAUDE_CONFIG_DIR`, as Claude Code itself does; any other gets its folder.
    public static func run(_ executable: URL, arguments: [String], home: URL, defaultHome: URL?, timeout: TimeInterval = timeout) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(executable, arguments: arguments, home: home, defaultHome: defaultHome, timeout: timeout))
            }
        }
    }

    static func runBlocking(_ executable: URL, arguments: [String], home: URL, defaultHome: URL?, timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = ProcessInfo.processInfo.environment
        if home.standardizedFileURL.path == defaultHome?.standardizedFileURL.path {
            environment.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        } else {
            environment["CLAUDE_CONFIG_DIR"] = home.path
        }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let collected = OutputBuffer(limit: maximumOutput)
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty || !collected.append(chunk) { handle.readabilityHandler = nil }
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // Our own child, started above, and nothing else.
            process.terminate()
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        output.fileHandleForReading.readabilityHandler = nil
        let rest = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        _ = collected.append(rest)
        guard process.terminationStatus == 0, !collected.overflowed else { return nil }
        return collected.data
    }

    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var over = false
        let limit: Int

        init(limit: Int) { self.limit = limit }

        /// False once the output is too big to be the list.
        func append(_ chunk: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }

            guard !over else { return false }
            buffer.append(chunk)
            if buffer.count > limit { over = true }
            return !over
        }

        var data: Data { lock.lock(); defer { lock.unlock() }; return buffer }
        var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return over }
    }

    /// The background sessions in one answer, as rows. Interactive sessions are left
    /// to the scanner, which already shows them. An answer that is not a list of
    /// objects, as from a CLI too old to have the command, gives nothing.
    ///
    /// `previous` is the last listing. A session seen busy there and done now
    /// finished between the two, so it is stamped now; dated back to its start, it
    /// would look older than the busy row and no finished notice would be raised.
    public static func parse(_ data: Data, account: String, now: Date = .now, previous: [AgentSession] = []) -> [AgentSession] {
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        let prior = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.compactMap { $0 as? [String: Any] }.compactMap { session(from: $0, account: account, now: now, prior: prior) }
    }

    static func session(from entry: [String: Any], account: String, now: Date, prior: [String: AgentSession] = [:]) -> AgentSession? {
        guard JSON.string(entry["kind"]) == "background",
              let id = JSON.string(entry["sessionId"]) ?? JSON.string(entry["id"]), !id.isEmpty else { return nil }
        let startedAt = JSON.number(entry["startedAt"]).flatMap(Date.agentEpoch) ?? now
        let cwd = JSON.string(entry["cwd"]) ?? ""
        let listedState = JSON.string(entry["state"])
        var state = SessionState.idle
        var completion = false
        var failed = false
        var attention: String?
        switch listedState {
        case "working":
            state = .working
        case "blocked":
            state = .waiting
            attention = JSON.string(entry["waitingFor"]) ?? "input needed"
        case "done":
            completion = true
        case "failed":
            completion = true
            failed = true
        default:
            break
        }
        // An alive session reports its process's status too, which is the fresher of
        // the two when they disagree about waiting.
        if JSON.string(entry["status"]) == "waiting", let waitingFor = JSON.string(entry["waitingFor"]) {
            state = .waiting
            attention = waitingFor
        }
        let busy = state != .idle
        let seen = prior["claude:\(id)"]
        let lastActive = busy ? now : seen.map { $0.state != .idle ? now : $0.lastActive } ?? startedAt
        var session = AgentSession(
            id: "claude:\(id)",
            providerID: "claude",
            cwd: cwd,
            lastActive: lastActive,
            state: state,
            model: nil,
            branch: nil,
            gauges: [],
            completionSignal: completion,
            source: .terminal,
            account: account,
            // `exactly`: a value out of range, or not whole, is no pid, and converting
            // one unchecked traps.
            processIdentifier: JSON.number(entry["pid"]).flatMap { Int32(exactly: $0) }
        )
        session.isBackground = true
        session.runFailed = failed
        session.attention = attention
        session.title = JSON.string(entry["name"])
        return session
    }
}
