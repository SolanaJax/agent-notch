import AgentNotchBridgeKit
import AgentNotchCore
import Darwin
import Foundation

/// Checks for the opt-in bridge: the built helper binary run for real against a
/// temporary socket and against none, and the app's listener. Everything lives in a
/// temporary folder that is removed at the end; no real socket or setting is touched.

/// What a run of a program gave back.
struct RunResult {
    var status: Int32
    var output: Data
    var seconds: TimeInterval
    var text: String { String(decoding: output, as: UTF8.self) }
}

/// Runs a program with the given stdin, waiting at most `timeout`. When `holdOpen`
/// is set, stdin is written but never closed, as a stuck Claude Code would.
///
/// The helper is run the way Claude Code runs it for the login named by `--home`:
/// with that login's `CLAUDE_CONFIG_DIR`. And it is told to trust this self-test as
/// the app, since the test listeners live in this process. `environment` overrides
/// both, which is how the checks for a wrong login or a wrong peer are made.
func runProgram(_ path: String, _ arguments: [String], stdin: Data, environment: [String: String] = [:], holdOpen: Bool = false, timeout: TimeInterval = 10) -> RunResult? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    env["CLAUDE_CONFIG_DIR"] = nil
    if let index = arguments.firstIndex(of: "--home"), index + 1 < arguments.count { env["CLAUDE_CONFIG_DIR"] = arguments[index + 1] }
    if let me = Bridge.ownExecutablePath() { env[Bridge.peerEnvironment] = me }
    env.merge(environment) { _, new in new }
    process.environment = env
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let started = Date()
    do { try process.run() } catch { return nil }
    let writer = input.fileHandleForWriting
    DispatchQueue.global().async {
        try? writer.write(contentsOf: stdin)
        if !holdOpen { try? writer.close() }
    }
    let collected = output.fileHandleForReading
    var data = Data()
    let reader = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        data = (try? collected.readToEnd()) ?? Data()
        reader.signal()
    }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline { usleep(10_000) }
    if process.isRunning {
        // Our own child only.
        process.terminate()
        process.waitUntilExit()
        try? writer.close()
        return nil
    }
    let seconds = Date().timeIntervalSince(started)
    try? writer.close()
    _ = reader.wait(timeout: .now() + 2)
    return RunResult(status: process.terminationStatus, output: data, seconds: seconds)
}

/// Messages a test listener received, safe to read from the main thread.
final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [BridgeMessage] = []

    func add(_ message: BridgeMessage) {
        lock.lock(); items.append(message); lock.unlock()
    }

    var messages: [BridgeMessage] { lock.lock(); defer { lock.unlock() }; return items }

    func reset() {
        lock.lock(); items.removeAll(); lock.unlock()
    }

    /// Waits until there are at least `count` messages, or `timeout` passes.
    func wait(for count: Int, timeout: TimeInterval = 3) -> [BridgeMessage] {
        let deadline = Date().addingTimeInterval(timeout)
        while messages.count < count, Date() < deadline { usleep(10_000) }
        return messages
    }
}

/// A short folder: a Unix socket path must fit in 104 bytes, and the usual temporary
/// folder is long.
func shortTemporaryFolder() -> URL {
    var template = Array("/tmp/an-check-XXXXXX".utf8CString)
    let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }
    let path = made.map { String(cString: $0) } ?? NSTemporaryDirectory() + "an-check-\(getpid())"
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return URL(fileURLWithPath: path, isDirectory: true)
}

/// The helper to run, or nil. Never in a release build: a release helper ignores the
/// test socket and would reach the running app's real one, so the checks that run
/// it are skipped there (`helperMissing`).
func bridgeBinary() -> String? {
    guard Bridge.readsTestVariables else { return nil }
    if let path = ProcessInfo.processInfo.environment["AGENTNOTCH_BRIDGE_BINARY"] { return path }
    let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    let path = executable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("agentnotch-bridge").path
    return FileManager.default.isExecutableFile(atPath: path) ? path : nil
}

@MainActor func runBridgeChecks() {
    let folder = shortTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let socket = folder.appendingPathComponent("b.sock").path
    let secret = "SECRET-PROMPT-TEXT"

    // MARK: Listener

    let inbox = Inbox()
    let listener = BridgeListener(path: socket) { inbox.add($0) }
    expect((try? listener.start()) != nil, "The bridge listener opens its socket")
    var info = stat()
    expect(lstat(socket, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600, "The bridge socket is readable and writable by this user only")
    let second = BridgeListener(path: socket) { _ in }
    expect((try? second.start()) == nil && listener.isRunning, "A second listener does not take over a socket that is in use")
    do {
        try second.start()
    } catch {
        expect(error as? BridgeListener.StartError == .inUse, "A socket in use is reported as in use")
    }

    let oversized = Data(repeating: UInt8(ascii: "a"), count: Bridge.maximumMessageBytes + 4_096)
    _ = Bridge.send(oversized, to: socket, timeout: 1)
    _ = Bridge.send(Data("not json\n".utf8), to: socket, timeout: 1)
    _ = Bridge.send(Data(#"{"v":2,"kind":"hook","home":"/h","sentAt":1,"reply":false,"fields":{}}"#.utf8) + Data("\n".utf8), to: socket, timeout: 1)
    let deadline = Date().addingTimeInterval(3)
    while listener.stats.oversized + listener.stats.malformed < 3, Date() < deadline { usleep(10_000) }
    expect(listener.stats.oversized == 1, "The listener drops a message over the size limit")
    expect(listener.stats.malformed == 2, "The listener drops a malformed message and one from another protocol version")
    expect(inbox.messages.isEmpty, "Nothing dropped reaches the app")

    let smuggled = #"{"v":1,"kind":"hook","home":"/h","sentAt":1,"reply":false,"fields":{"session_id":"s1","hook_event_name":"Stop","prompt":"\#(secret)","tool_input":"x"}}"#
    _ = Bridge.send(Data((smuggled + "\n").utf8), to: socket, timeout: 1)
    let smuggledResult = inbox.wait(for: 1)
    expect(smuggledResult.count == 1 && smuggledResult[0].fields["prompt"] == nil && smuggledResult[0].fields["tool_input"] == nil && smuggledResult[0].text("session_id") == "s1",
           "The listener keeps only allowlisted fields, whoever wrote the message")

    // MARK: Helper binary

    guard let bridge = bridgeBinary() else {
        helperMissing("the helper's observe-only checks")
        listener.stop()
        return
    }
    let env = [Bridge.socketEnvironment: socket]
    let hookInput = Data(#"{"session_id":"s2","hook_event_name":"Notification","notification_type":"permission_prompt","message":"\#(secret)","prompt":"\#(secret)","tool_input":{"command":"\#(secret)"},"cwd":"/Users/test/work","transcript_path":"/x.jsonl","background_tasks":[{"id":1},{"id":2}]}"#.utf8)

    inbox.reset()
    let hook = runProgram(bridge, ["hook", "--home", "/Users/test/.claude-work"], stdin: hookInput, environment: env)
    expect(hook?.status == 0 && hook?.output.isEmpty == true, "Hook mode exits 0 and prints nothing, which Claude Code would otherwise read as context")
    let hookMessages = inbox.wait(for: 1)
    let hookMessage = hookMessages.first
    expect(hookMessage?.kind == .hook && hookMessage?.home == "/Users/test/.claude-work" && hookMessage?.text("notification_type") == "permission_prompt" && hookMessage?.number("background_tasks") == 2,
           "Hook mode reports the event, the login and the counted background work to the app")
    let leaked = hookMessage.map { message in
        message.fields.keys.contains { ["message", "prompt", "tool_input", "cwd", "transcript_path"].contains($0) }
            || message.fields.values.contains { if case .text(let text) = $0 { return text.contains(secret) } else { return false } }
    } ?? true
    expect(!leaked, "Hook mode never sends prompt, message, tool input, folder or transcript path")

    let statusInput = Data(#"{"session_id":"s3","session_name":"parser work","model":{"id":"claude-opus-5","display_name":"Opus"},"workspace":{"current_dir":"/Users/test/work"},"context_window":{"total_input_tokens":50000,"context_window_size":1000000,"used_percentage":5},"rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1893460000},"seven_day":{"used_percentage":12,"resets_at":1893900000}},"cost":{"total_api_duration_ms":1234,"total_cost_usd":0.5}}"#.utf8)
    inbox.reset()
    let status = runProgram(bridge, ["statusline", "--home", "/Users/test/.claude"], stdin: statusInput, environment: env)
    expect(status?.status == 0 && status?.output.isEmpty == true, "Status line mode with nothing to wrap prints nothing and exits 0")
    let statusMessage = inbox.wait(for: 1).first
    expect(statusMessage?.kind == .statusline && statusMessage?.number("context_window.context_window_size") == 1_000_000 && statusMessage?.number("rate_limits.five_hour.used_percentage") == 42.5 && statusMessage?.text("session_name") == "parser work",
           "Status line mode reports context size, limits and the session name")
    expect(statusMessage?.fields["workspace.current_dir"] == nil && statusMessage?.fields["cost.total_cost_usd"] == nil, "Status line mode leaves out fields not on its list")

    let wrapped = Data(#"{"type":"command","command":"cat; echo; echo wrapped-ok; exit 3"}"#.utf8).base64EncodedString()
    inbox.reset()
    let wrapping = runProgram(bridge, ["statusline", "--home", "/Users/test/.claude", "--wrap", wrapped], stdin: statusInput, environment: env)
    expect(wrapping?.status == 3 && wrapping?.text.hasPrefix(String(decoding: statusInput, as: UTF8.self)) == true && wrapping?.text.contains("wrapped-ok") == true,
           "A wrapped status line gets the same input, and its output and exit status pass through")
    expect(inbox.wait(for: 1).count == 1, "A wrapped status line still reports to the app")

    let missing = [Bridge.socketEnvironment: folder.appendingPathComponent("none.sock").path]
    let noSocketHook = runProgram(bridge, ["hook", "--home", "/h"], stdin: hookInput, environment: missing)
    expect(noSocketHook?.status == 0 && noSocketHook?.output.isEmpty == true && (noSocketHook?.seconds ?? 99) < 1.5, "With the app not listening, hook mode exits 0 at once and prints nothing")
    let noSocketWrap = runProgram(bridge, ["statusline", "--home", "/h", "--wrap", wrapped], stdin: statusInput, environment: missing)
    expect(noSocketWrap?.text.contains("wrapped-ok") == true && noSocketWrap?.status == 3, "With the app not listening, a wrapped status line still shows")

    inbox.reset()
    let unknown = runProgram(bridge, ["answer"], stdin: hookInput, environment: env)
    let bare = runProgram(bridge, [], stdin: hookInput, environment: env)
    expect(unknown?.status == 0 && unknown?.output.isEmpty == true && bare?.status == 0 && bare?.output.isEmpty == true, "An unknown or missing mode exits 0 and prints nothing")
    let garbage = runProgram(bridge, ["hook", "--home", "/h"], stdin: Data("not json at all".utf8), environment: env)
    let huge = runProgram(bridge, ["hook", "--home", "/h"], stdin: Data(repeating: UInt8(ascii: " "), count: Bridge.maximumInputBytes + 10) + hookInput, environment: env)
    expect(garbage?.status == 0 && garbage?.output.isEmpty == true && huge?.status == 0 && huge?.output.isEmpty == true, "Input that is not JSON, or too big, exits 0 and prints nothing")
    let stuck = runProgram(bridge, ["hook", "--home", "/h"], stdin: Data(#"{"session_id":"#.utf8), environment: env, holdOpen: true)
    expect(stuck?.status == 0 && (stuck?.seconds ?? 99) < Bridge.inputDeadline + 1.5, "Input that never ends is given up on after the deadline, with exit 0")
    usleep(200_000)
    expect(inbox.messages.isEmpty, "Nothing is sent for an unknown mode or for input that is not whole")

    // MARK: The written commands, run through a shell as Claude Code runs them

    let gone = folder.appendingPathComponent("moved/agentnotch-bridge").path
    let goneHook = runProgram("/bin/sh", ["-c", ClaudeIntegration.hookCommand(bridge: gone, home: "/h")], stdin: hookInput)
    expect(goneHook?.status == 0 && goneHook?.output.isEmpty == true, "The written hook command exits 0 quietly when the helper is missing")
    let original = OrderedJSON.object([("type", .string("command")), ("command", .string("cat >/dev/null; echo fallback-ok"))])
    let goneLine = runProgram("/bin/sh", ["-c", ClaudeIntegration.statusLineCommand(bridge: gone, home: "/h", wrapping: original)], stdin: statusInput)
    expect(goneLine?.text == "fallback-ok\n" && goneLine?.status == 0, "With the helper missing, the written status line falls back to the original")
    let goneBare = runProgram("/bin/sh", ["-c", ClaudeIntegration.statusLineCommand(bridge: gone, home: "/h", wrapping: nil)], stdin: statusInput)
    expect(goneBare?.status == 0 && goneBare?.output.isEmpty == true, "With the helper missing and nothing wrapped, the status line exits 0 quietly")
    inbox.reset()
    let liveLine = runProgram("/bin/sh", ["-c", ClaudeIntegration.statusLineCommand(bridge: bridge, home: "/h", wrapping: original)], stdin: statusInput, environment: env.merging(["CLAUDE_CONFIG_DIR": "/h"]) { _, new in new })
    expect(liveLine?.text == "fallback-ok\n" && inbox.wait(for: 1).count == 1, "The written status line runs the helper, which shows the original and reports")
    inbox.reset()
    let liveHook = runProgram("/bin/sh", ["-c", ClaudeIntegration.hookCommand(bridge: bridge, home: "/Users/test/it's here")], stdin: hookInput, environment: env.merging(["CLAUDE_CONFIG_DIR": "/Users/test/it's here"]) { _, new in new })
    expect(liveHook?.status == 0 && inbox.wait(for: 1).first?.home == "/Users/test/it's here", "A login folder with a quote in its name survives the written command")

    // One settings file shared by two logins runs the same written command under
    // both. Only the login the command was written for speaks; the other sends
    // nothing rather than speaking in the first one's name.
    inbox.reset()
    let otherLogin = runProgram(bridge, ["hook", "--home", "/Users/test/.claude-work"], stdin: hookInput, environment: env.merging(["CLAUDE_CONFIG_DIR": "/Users/test/.claude-other"]) { _, new in new })
    let unsetLogin = runProgram(bridge, ["hook", "--home", "/Users/test/.claude-work"], stdin: hookInput, environment: env.merging(["CLAUDE_CONFIG_DIR": ""]) { _, new in new })
    usleep(300_000)
    expect(otherLogin?.status == 0 && unsetLogin?.status == 0 && inbox.messages.isEmpty, "A command written for one login but run under another sends nothing")

    // The helper hands its input only to the program it trusts as the app.
    inbox.reset()
    let wrongPeer = runProgram(bridge, ["hook", "--home", "/Users/test/.claude-work"], stdin: hookInput, environment: env.merging([Bridge.peerEnvironment: "/usr/bin/true"]) { _, new in new })
    usleep(300_000)
    expect(wrongPeer?.status == 0 && wrongPeer?.output.isEmpty == true && inbox.messages.isEmpty, "The helper sends nothing to a listener that is not the app")

    listener.stop()
    expect(lstat(socket, &info) != 0, "Stopping the listener removes its socket")

    // MARK: Where the helper lives decides what it trusts

    let bundle = folder.appendingPathComponent("Fake.app/Contents")
    try? FileManager.default.createDirectory(at: bundle.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: bundle.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
    let plist = try? PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Fake"], format: .xml, options: 0)
    try? plist?.write(to: bundle.appendingPathComponent("Info.plist"))
    let helperInBundle = bundle.appendingPathComponent("Helpers/agentnotch-bridge").path
    let installed = Bridge.placement(ofHelperAt: helperInBundle)
    expect(installed == .installed(appExecutable: bundle.appendingPathComponent("MacOS/Fake").path), "A helper inside an app bundle trusts only that bundle's own executable")
    let override = [Bridge.socketEnvironment: socket, Bridge.peerEnvironment: "/usr/bin/true"]
    expect(Bridge.socketPath(environment: override, placement: installed) == Bridge.defaultSocketPath() && Bridge.trustedPeer(environment: override, placement: installed) == bundle.appendingPathComponent("MacOS/Fake").path,
           "An installed helper ignores the test variables for its socket and its app")
    let loose = Bridge.placement(ofHelperAt: folder.appendingPathComponent("agentnotch-bridge").path)
    expect(Bridge.socketPath(environment: override, placement: loose, readsTestVariables: true) == socket && Bridge.trustedPeer(environment: override, placement: loose, readsTestVariables: true) == "/usr/bin/true",
           "A debug helper outside any app bundle, as in a build folder, honours them")
    expect(Bridge.placement(ofHelperAt: folder.appendingPathComponent("Other.app/Contents/Helpers/agentnotch-bridge").path) == .installed(appExecutable: nil)
           && Bridge.trustedPeer(environment: override, placement: .installed(appExecutable: nil)) == nil,
           "A helper in a bundle with no readable executable name trusts nothing")
    let misplaced = [
        folder.appendingPathComponent("Fake.app/Contents/MacOS/agentnotch-bridge").path,
        folder.appendingPathComponent("Fake.app/agentnotch-bridge").path,
        folder.appendingPathComponent("Fake.app/Contents/Helpers/sub/agentnotch-bridge").path,
        "agentnotch-bridge"
    ].map(Bridge.placement(ofHelperAt:))
    expect(misplaced.allSatisfy { $0 == .unknown } && Bridge.trustedPeer(environment: override, placement: .unknown) == nil
           && Bridge.socketPath(environment: override, placement: .unknown) == Bridge.defaultSocketPath(),
           "A helper inside an app bundle but not where the app puts it, or at a path that is not absolute, trusts nobody and ignores the test variables")
    expect(Bridge.trustedPeer(environment: override, placement: loose, readsTestVariables: false) == nil
           && Bridge.socketPath(environment: override, placement: loose, readsTestVariables: false) == Bridge.defaultSocketPath(),
           "A release build outside a bundle reads no test variable and trusts nobody")

    // The peer's executable path against the one expected, to the letter. A file that
    // is there matches however its name is spelt, since realpath gives the stored name;
    // two names that only look alike, where no file settles it, do not.
    let accented = folder.appendingPathComponent("cafe\u{301}")
    try? FileManager.default.createDirectory(at: accented, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: accented.appendingPathComponent("Peer").path, contents: Data())
    expect(Bridge.samePath(folder.appendingPathComponent("caf\u{E9}/Peer").path, accented.appendingPathComponent("Peer").path),
           "One executable reached by two spellings of its folder is the same peer")
    expect(!Bridge.samePath(folder.appendingPathComponent("gone/caf\u{E9}").path, folder.appendingPathComponent("gone/cafe\u{301}").path)
           && !Bridge.samePath(folder.appendingPathComponent("gone/\u{212A}").path, folder.appendingPathComponent("gone/K").path),
           "Two peer paths that only look alike are not the same peer")
    // Two executables that are both there, alike in all but the spelling of their
    // path: same contents, folder names that differ only by an accent, and a second
    // name for the very same file. The peer is the expected path, not a look-alike or a
    // copy, and not the same file at another place.
    let plain = folder.appendingPathComponent("cafe")
    try? FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
    let peer = accented.appendingPathComponent("Peer").path, lookAlike = plain.appendingPathComponent("Peer").path
    let hardLink = plain.appendingPathComponent("Peer-link").path
    FileManager.default.createFile(atPath: lookAlike, contents: Data())
    try? FileManager.default.linkItem(atPath: peer, toPath: hardLink)
    for path in [peer, lookAlike] { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
    expect(FileManager.default.isExecutableFile(atPath: peer) && FileManager.default.isExecutableFile(atPath: lookAlike) && FileManager.default.fileExists(atPath: hardLink)
           && !Bridge.samePath(peer, lookAlike) && !Bridge.samePath(lookAlike, peer) && !Bridge.samePath(peer, hardLink),
           "Two executables that are both there at differently spelt paths are two peers, even with the same contents or the same file behind them")
    let goneLogin = folder.appendingPathComponent("gone").path
    expect(!Bridge.namesLogin(goneLogin + "/caf\u{E9}", goneLogin + "/cafe\u{301}") && !Bridge.namesLogin(goneLogin + "/\u{212A}", goneLogin + "/K")
           && Bridge.namesLogin(goneLogin + "/caf\u{E9}/", goneLogin + "//x/../caf\u{E9}"),
           "Two login folders that are not there match by their text only to the letter, with extra slashes and dots taken out")
    expect(Bridge.namesLogin(folder.appendingPathComponent("caf\u{E9}").path, accented.path),
           "A login folder that is there matches however its name is spelt")

    // A file that is not a socket is never removed to make room.
    let taken = folder.appendingPathComponent("taken.sock")
    try? Data("mine".utf8).write(to: taken)
    let blocked = BridgeListener(path: taken.path) { _ in }
    do {
        try blocked.start()
        expect(false, "A listener does not start over a file that is not a socket")
    } catch {
        expect(error as? BridgeListener.StartError == .pathTaken && (try? Data(contentsOf: taken)) == Data("mine".utf8), "A file in the way of the socket is left alone")
    }
    let long = BridgeListener(path: "/tmp/" + String(repeating: "x", count: 120)) { _ in }
    expect((try? long.start()) == nil, "A socket path too long for the system is refused")
}
