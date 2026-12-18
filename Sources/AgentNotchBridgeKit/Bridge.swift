import Darwin
import Foundation

/// The contract between `agentnotch-bridge`, which Claude Code runs, and the app.
///
/// One connection carries one message: a single JSON object on one line, at most
/// `maximumMessageBytes`, then the bridge closes its side. The app never answers a
/// message whose `reply` is false:
///
///     {"v":1,"kind":"hook","home":"/Users/me/.claude","sentAt":1765900000.25,
///      "reply":false,"fields":{"hook_event_name":"Stop","session_id":"…"}}
///
/// The one exception is a permission request sent by the opt-in answering hook, which
/// carries `"reply":true` and an `"id"` and reads one line back. See Approval.swift.
public enum Bridge {
    public static let protocolVersion = 1
    /// Largest message the bridge sends and the app accepts. The allowlist leaves a
    /// few hundred bytes, so anything near this is not from the bridge.
    public static let maximumMessageBytes = 16 * 1024
    /// Largest input the bridge reads to filter. A hook's input carries the
    /// conversation's last reply or a compaction summary, which can be long; past
    /// this nothing is sent, and in status line mode the rest is still passed on.
    public static let maximumInputBytes = 1 << 20
    /// How long the bridge waits for Claude Code to finish writing its input.
    public static let inputDeadline: TimeInterval = 2
    /// How long the bridge waits on the socket, connect and write together.
    public static let sendTimeout: TimeInterval = 0.3
    /// Overrides the socket path, for tests. Read only by a debug build of a helper
    /// that is not inside any app bundle (see `Placement`), so it can never point an
    /// installed or shipped helper at another socket.
    public static let socketEnvironment = "AGENTNOTCH_BRIDGE_SOCKET"
    /// Names the program a helper outside an app bundle answers to, for tests. Read
    /// under the same rule as `socketEnvironment`.
    public static let peerEnvironment = "AGENTNOTCH_BRIDGE_PEER"
    /// Whether this build reads the test variables at all. Only a debug build does:
    /// the app ships a release build, which has no way to be pointed elsewhere.
    #if DEBUG
    public static let readsTestVariables = true
    #else
    public static let readsTestVariables = false
    #endif
    public static let socketName = "bridge.sock"

    public enum Kind: String, Sendable, CaseIterable {
        case hook
        case statusline
    }

    /// `~/Library/Application Support/AgentNotch/bridge.sock`, the app's own folder,
    /// found the same way `SettingsStore` finds it.
    public static func defaultSocketPath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        return base.appending(path: "AgentNotch", directoryHint: .isDirectory).appending(path: socketName).path
    }

    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        environment[socketEnvironment].flatMap { $0.isEmpty ? nil : $0 } ?? defaultSocketPath()
    }

    // MARK: Who is on the other end

    /// Where a helper runs, which decides what it talks to.
    public enum Placement: Sendable, Equatable {
        /// `<App>.app/Contents/Helpers/agentnotch-bridge`, as the app ships it. It talks
        /// only to the app's own socket, and only to the app's executable in that same
        /// bundle. No environment variable changes either.
        case installed(appExecutable: String?)
        /// In a folder outside any app bundle, as in a build folder. A debug build
        /// reads the test variables there, and answers to `AgentNotch` beside it
        /// unless they say otherwise; a release build trusts nobody.
        case unbundled(folder: String)
        /// Anything else: inside an app bundle but not where the app puts it, or a
        /// path that could not be found. It trusts nobody and so decides nothing.
        case unknown
    }

    public static func placement(ofHelperAt path: String) -> Placement {
        guard path.hasPrefix("/") else { return .unknown }
        let helper = URL(fileURLWithPath: path).standardizedFileURL
        let helpers = helper.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents", bundle.pathExtension == "app" else {
            let insideBundle = helper.pathComponents.contains { $0.hasSuffix(".app") }
            return insideBundle ? .unknown : .unbundled(folder: helpers.path)
        }
        // Unreadable, the helper trusts nobody and so decides nothing.
        let info = (try? Data(contentsOf: contents.appendingPathComponent("Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let name = (info?["CFBundleExecutable"] as? String).flatMap { $0.isEmpty || $0.contains("/") ? nil : $0 }
        return .installed(appExecutable: name.map { contents.appendingPathComponent("MacOS").appendingPathComponent($0).path })
    }

    public static func socketPath(environment: [String: String], placement: Placement, readsTestVariables: Bool = readsTestVariables) -> String {
        guard case .unbundled = placement, readsTestVariables else { return defaultSocketPath() }
        return socketPath(environment: environment)
    }

    /// The program the helper may hand its input to and take an answer from. Nil
    /// when that cannot be told, and then the helper sends nothing.
    public static func trustedPeer(environment: [String: String], placement: Placement, readsTestVariables: Bool = readsTestVariables) -> String? {
        switch placement {
        case .installed(let app):
            return app
        case .unbundled(let folder):
            guard readsTestVariables else { return nil }
            return environment[peerEnvironment].flatMap { $0.isEmpty ? nil : $0 } ?? URL(fileURLWithPath: folder).appendingPathComponent("AgentNotch").path
        case .unknown:
            return nil
        }
    }

    /// This process's own executable, links resolved.
    public static func ownExecutablePath() -> String? {
        executablePath(of: getpid())
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The executable of the process at the other end of a connected Unix socket,
    /// found by its audit token, so a pid handed on after that process exited is not
    /// taken for it. Nil when it cannot be told.
    public static func peerExecutable(_ fd: Int32) -> String? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath_audittoken(&token, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Whether the process at the other end runs `expected`, links resolved on both
    /// sides. Same user is not enough: any program this user runs could listen on
    /// the socket while the app is closed, or write to it while it is open.
    public static func isPeer(_ fd: Int32, _ expected: String) -> Bool {
        guard let actual = peerExecutable(fd) else { return false }
        return samePath(actual, expected)
    }

    /// Two executable paths, links resolved, to the letter, and both there. `realpath`
    /// gives each name as it is stored on disk, so one file reached by two spellings
    /// still matches; Swift's `==` would also match two different files whose names
    /// are only spelt with other code points, as a disk that keeps both can hold.
    public static func samePath(_ a: String, _ b: String) -> Bool {
        guard let first = realPath(a), let second = realPath(b) else { return false }
        return first.utf8.elementsEqual(second.utf8)
    }

    /// A login's config folder as one spelling: `~` expanded, links resolved, and
    /// `.`, `..`, doubled and trailing slashes taken out. What a new answering entry
    /// is saved as, and the text `namesLogin` falls back on; whether two folders are
    /// one login is `sameLogin`, asked when it is used.
    public static func loginFolder(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Whether two paths are one login folder now: both are folders that are there,
    /// and following every link they are the same folder on disk (same device and
    /// file number). Asked at the moment of use, never from a spelling saved earlier,
    /// so a folder that became a link, or stopped being one, since a path was saved
    /// is judged as it is now. A path that is not there is no login at all, not even
    /// one that matches its own spelling.
    public static func sameLogin(_ a: String, _ b: String) -> Bool {
        guard let first = folderIdentity(a), let second = folderIdentity(b) else { return false }
        return first == second
    }

    /// `sameLogin`, or the same path to the letter once `~`, links, `.`, `..` and extra
    /// slashes are taken out (`exactFolder`): for taking a saved entry out, so one whose
    /// folder is gone can still be removed by its own path, and for the helper, whose
    /// command names the very folder Claude Code was started with.
    public static func namesLogin(_ a: String, _ b: String) -> Bool {
        sameLogin(a, b) || exactFolder(a).utf8.elementsEqual(exactFolder(b).utf8)
    }

    /// A path as text, every code point kept: the names stored on disk (`realpath`)
    /// when it is there, otherwise `.`, `..` and extra slashes taken out. Not
    /// `loginFolder`, whose `URL` path turns é into e and an accent, so two names that
    /// only look alike would read as one.
    static func exactFolder(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return realPath(expanded) ?? (expanded as NSString).standardizingPath
    }

    /// The folder at `path`, links followed, as its device and file number; nil when
    /// there is no folder there.
    public static func folderIdentity(_ path: String) -> [UInt64]? {
        var info = stat()
        guard stat((path as NSString).expandingTildeInPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        // dev_t is signed: a device number with its top bit set must not trap.
        return [UInt64(UInt32(bitPattern: info.st_dev)), UInt64(info.st_ino)]
    }

    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    // MARK: Allowlist

    /// What is kept from a hook's input: ids, names, event names, reasons and counts.
    /// Never the prompt, a message, a tool's input, a file path or a summary.
    public static let hookFields = [
        "hook_event_name", "session_id", "agent_id", "agent_type", "permission_mode",
        // SessionStart: how it started, the model, a name the person gave it.
        "source", "model", "session_title",
        // SessionEnd and Interrupt: why. Interrupt: from where.
        "reason", "via",
        // Notification: which kind, never its text.
        "notification_type",
        // StopFailure: the error type, never its details.
        "error",
        // PreCompact and PostCompact: manual or automatic.
        "trigger",
        // PermissionRequest: which tool, never what it would do.
        "tool_name"
    ]
    /// Lists kept as their length only: work still running when a turn stops.
    public static let hookCountedFields = ["background_tasks", "session_crons"]

    /// What is kept from the status line's input, as dotted paths.
    public static let statusLineFields = [
        "session_id", "session_name", "version",
        "model.id", "model.display_name",
        "context_window.total_input_tokens", "context_window.context_window_size",
        "rate_limits.five_hour.used_percentage", "rate_limits.five_hour.resets_at",
        "rate_limits.seven_day.used_percentage", "rate_limits.seven_day.resets_at",
        // Grows only when an API response arrives, so a redraw can be told from a new
        // reading of the limits.
        "cost.total_api_duration_ms"
    ]

    /// Longest string kept. Names and ids are short; anything longer is cut.
    static let maximumStringLength = 200

    /// The allowlisted fields of one input, flattened to dotted keys. Only strings,
    /// numbers and booleans survive; anything else at an allowed path is dropped.
    public static func filtered(kind: Kind, input: [String: Any]) -> [String: Any] {
        var kept: [String: Any] = [:]
        let paths = kind == .hook ? hookFields : statusLineFields
        for path in paths {
            if let value = scalar(at: path, in: input) { kept[path] = value }
        }
        if kind == .hook {
            for path in hookCountedFields {
                if let list = input[path] as? [Any] { kept[path] = list.count }
            }
        }
        return kept
    }

    private static func scalar(at path: String, in object: [String: Any]) -> Any? {
        var current: Any? = object
        for part in path.split(separator: ".") {
            current = (current as? [String: Any])?[String(part)]
        }
        switch current {
        case let text as String:
            return String(text.prefix(maximumStringLength))
        case let number as NSNumber:
            // A bool is an NSNumber too; both are kept as they are.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            return number.doubleValue.isFinite ? number : nil
        default:
            return nil
        }
    }

    /// The line the bridge sends, or nil when it would be too long.
    public static func envelope(kind: Kind, home: String, sentAt: Date, fields: [String: Any]) -> Data? {
        let object: [String: Any] = [
            "v": protocolVersion,
            "kind": kind.rawValue,
            "home": String(home.prefix(1_024)),
            "sentAt": sentAt.timeIntervalSince1970,
            "reply": false,
            "fields": fields
        ]
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        data.append(0x0A)
        return data.count <= maximumMessageBytes ? data : nil
    }

    // MARK: Socket client

    /// Sends one message and closes. False when nobody is listening, the socket is
    /// someone else's, or it does not take the message in time. Never waits longer
    /// than `timeout`, and never reads anything back. With `peer`, nothing is written
    /// unless the process listening runs that program; the helper always gives one.
    @discardableResult
    public static func send(_ data: Data, to path: String, peer: String? = nil, timeout: TimeInterval = sendTimeout) -> Bool {
        guard let fd = connectAndWrite(data, to: path, peer: peer, timeout: timeout) else { return false }
        shutdown(fd, SHUT_WR)
        // Stays until the listener hangs up, at most `timeout`: a listener that checks
        // which program wrote can only tell while that program is still running.
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var byte: UInt8 = 0
        let deadline = Date().addingTimeInterval(timeout)
        while deadline.timeIntervalSinceNow > 0 {
            let ready = poll(&poller, 1, Int32(max(deadline.timeIntervalSinceNow * 1_000, 1)))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
        }
        close(fd)
        return true
    }

    /// Connects, writes all of `data`, and hands back the open socket. Nil, with the
    /// socket closed, when nobody is listening or the write does not finish in time.
    static func connectAndWrite(_ data: Data, to path: String, peer: String?, timeout: TimeInterval) -> Int32? {
        guard var address = socketAddress(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        // Non-blocking connect: a listener whose backlog is full answers EAGAIN at
        // once instead of holding Claude Code's hook.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        if let peer, !isPeer(fd, peer) {
            close(fd)
            return nil
        }
        _ = fcntl(fd, F_SETFL, flags)
        let deadline = Date().addingTimeInterval(timeout)
        var sent = 0
        let total = data.count
        while sent < total {
            let result = data.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), total - sent)
            }
            if result > 0 {
                sent += result
            } else if result < 0, errno == EINTR, Date() < deadline {
                continue
            } else {
                close(fd)
                return nil
            }
        }
        return fd
    }

    /// A Unix socket address, or nil for a path longer than the 104 bytes it holds.
    public static func socketAddress(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }
}
