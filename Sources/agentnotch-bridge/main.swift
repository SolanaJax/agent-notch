import AgentNotchBridgeKit
import Darwin
import Foundation

// Run by Claude Code, never by a person:
//
//   agentnotch-bridge hook --home <config dir>
//   agentnotch-bridge hook --answer --home <config dir>
//   agentnotch-bridge statusline --home <config dir> [--wrap <base64 of the previous statusLine>]
//
// It reads the JSON Claude Code writes on stdin, keeps the allowlisted fields, hands
// them to the app over its socket, and exits. It fails open every time: no app, no
// socket, a slow socket or bad input all end in exit 0 with nothing printed. In
// statusline mode it runs the status line command it replaced, with the same stdin,
// so that one keeps printing what it printed.
//
// Only as `hook --answer --home <dir>`, exactly as the separate answering switch
// installs it, and only for a PermissionRequest the card can show whole, does it wait
// for the app, at most `Bridge.answerWait`, and print the decision the person picked
// there. Every other outcome prints nothing, which leaves the prompt to Claude Code.
// In any other form it never waits and never prints a decision.
//
// It talks only to the app: inside an app bundle, to that bundle's own executable on
// the app's own socket, whatever the environment says (`Bridge.Placement`). And it
// speaks only for the login Claude Code runs under: a command written for one login
// but run by another, as when two logins share a settings file, sends and decides
// nothing.

signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
guard let mode = arguments.first.flatMap(Bridge.Kind.init(rawValue:)) else { exit(0) }

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let environment = ProcessInfo.processInfo.environment
let startedAt = Date()

/// The login Claude Code runs this under: its config folder, or `~/.claude` without one.
let runningHome = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude").path
let home = option("--home") ?? runningHome
let isOwnLogin = Bridge.namesLogin(home, runningHome)

// Where this helper runs, from the kernel's own record of its executable. Never
// from how it was called, which the caller chooses: not found, it trusts nobody.
let placement = Bridge.ownExecutablePath().map(Bridge.placement(ofHelperAt:)) ?? .unknown
let socket = Bridge.socketPath(environment: environment, placement: placement)
let app = Bridge.trustedPeer(environment: environment, placement: placement)

/// Reads stdin until EOF, the size limit, or the deadline, whichever comes first.
/// `complete` is false when it stopped early.
func readInput(limit: Int, deadline: Date) -> (data: Data, complete: Bool) {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    var poller = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    while data.count < limit {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return (data, false) }
        let ready = poll(&poller, 1, Int32(max(remaining * 1_000, 1)))
        if ready < 0, errno == EINTR { continue }
        guard ready > 0 else { return (data, false) }
        let count = read(STDIN_FILENO, &buffer, min(buffer.count, limit - data.count))
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return (data, count == 0) }
        data.append(buffer, count: count)
    }
    return (data, false)
}

/// Reads and drops what is left of stdin, until EOF or the deadline. Input past the
/// size limit, such as a permission request for a very large file write, is
/// discarded this way rather than left unread, so Claude Code's write never fails
/// against a closed pipe.
func drain(deadline: Date) {
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var poller = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    while deadline.timeIntervalSinceNow > 0 {
        let ready = poll(&poller, 1, Int32(max(deadline.timeIntervalSinceNow * 1_000, 1)))
        if ready < 0, errno == EINTR { continue }
        guard ready > 0 else { return }
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return }
    }
}

/// Reads the input, reports it when whole, and drops the rest.
func reportInput() {
    let deadline = startedAt.addingTimeInterval(Bridge.inputDeadline)
    let input = readInput(limit: Bridge.maximumInputBytes, deadline: deadline)
    if input.complete { report(input.data) } else { drain(deadline: deadline) }
}

/// Filters the input and sends it to the app. Silent on every failure.
func report(_ data: Data) {
    guard isOwnLogin, let app,
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    let fields = Bridge.filtered(kind: mode, input: object)
    guard !fields.isEmpty, let message = Bridge.envelope(kind: mode, home: home, sentAt: startedAt, fields: fields) else { return }
    Bridge.send(message, to: socket, peer: app)
}

/// The command of the status line this one wrapped, from the base64 JSON object the
/// installer stored with it.
func wrappedCommand() -> String? {
    guard let encoded = option("--wrap"),
          let data = Data(base64Encoded: encoded),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let command = object["command"] as? String, !command.isEmpty else { return nil }
    return command
}

nonisolated(unsafe) var childPID: pid_t = 0

/// Passes the signals Claude Code uses to cancel a status line on to the command.
func forwardSignals() {
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig) { received in
            if childPID > 0 { kill(childPID, received) }
            _exit(128 + received)
        }
    }
}

/// Runs the wrapped command through `/bin/sh -c`, as Claude Code runs a status line,
/// with stdout and stderr shared, so its output reaches Claude Code untouched.
func spawn(_ command: String) -> (pid: pid_t, input: Int32)? {
    var pipeEnds: [Int32] = [0, 0]
    guard pipe(&pipeEnds) == 0 else { return nil }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, pipeEnds[0], STDIN_FILENO)
    posix_spawn_file_actions_addclose(&actions, pipeEnds[0])
    posix_spawn_file_actions_addclose(&actions, pipeEnds[1])
    var pid: pid_t = 0
    // Typed on its own line: the Swift 6.0 compiler otherwise reads the strings as C pointers.
    let words: [String] = ["/bin/sh", "-c", command]
    let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    let result = posix_spawn(&pid, "/bin/sh", &actions, nil, argv, environ)
    close(pipeEnds[0])
    guard result == 0 else {
        close(pipeEnds[1])
        return nil
    }
    return (pid, pipeEnds[1])
}

@Sendable func writeAll(_ data: Data, to fd: Int32) -> Bool {
    var written = 0
    while written < data.count {
        let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: written), data.count - written) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return false }
        written += count
    }
    return true
}

/// Sends a PermissionRequest to the app and prints the decision it sends back, if it
/// sends one in time for this very request. Anything else is reported as usual and
/// prints nothing.
func answer() {
    let deadline = startedAt.addingTimeInterval(Bridge.inputDeadline)
    let input = readInput(limit: Bridge.maximumInputBytes, deadline: deadline)
    guard input.complete else {
        drain(deadline: deadline)
        return
    }
    guard let object = (try? JSONSerialization.jsonObject(with: input.data)) as? [String: Any],
          object["hook_event_name"] as? String == "PermissionRequest", isOwnLogin, let app else {
        report(input.data)
        return
    }
    let request = Bridge.approvalRequest(input: object)
    // A question or a plan is never answered from the notch, so neither its text nor
    // a wait goes to the app: the plain event is enough for the "Go to Claude" notice.
    // Nor is a request the card could not show whole, such as a file change: the app
    // would not hold it, so its content has no reason to leave the helper.
    guard request["kind"] as? String == Bridge.RequestKind.permission.rawValue, request["complete"] as? Bool == true else {
        report(input.data)
        return
    }
    let id = UUID().uuidString
    let fields = Bridge.filtered(kind: .hook, input: object)
    guard let message = Bridge.requestEnvelope(home: home, sentAt: startedAt, id: id, fields: fields, request: request),
          let line = Bridge.ask(message, to: socket, peer: app, deadline: startedAt.addingTimeInterval(Bridge.answerWait(environment: environment, placement: placement))),
          let reply = Bridge.parseReply(line, id: id),
          let output = Bridge.decisionOutput(reply.decision, suggestion: reply.suggestion, request: request, input: object) else { return }
    _ = writeAll(output, to: STDOUT_FILENO)
}

switch mode {
case .hook:
    // Answers only in the one form the installer writes, so that the form Settings
    // looks for in settings.json is the only one that can answer. Any other
    // spelling, order or extra word runs as the observe-only hook.
    if Bridge.isAnswerArguments(arguments) { answer() } else { reportInput() }
    exit(0)

case .statusline:
    guard let command = wrappedCommand() else {
        reportInput()
        exit(0)
    }
    forwardSignals()
    // The command starts before the input is read, so wrapping it adds no wait of its
    // own to the status line.
    guard let child = spawn(command) else { exit(0) }
    childPID = child.pid
    let input = readInput(limit: Bridge.maximumInputBytes, deadline: startedAt.addingTimeInterval(Bridge.inputDeadline))
    let feeder = Thread {
        if writeAll(input.data, to: child.input), !input.complete {
            // Past the size limit or the deadline: the rest goes to the command as it
            // comes, as it did before the status line was wrapped.
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = read(STDIN_FILENO, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0, writeAll(Data(buffer[0..<count]), to: child.input) else { break }
            }
        }
        close(child.input)
    }
    feeder.start()
    if input.complete { report(input.data) }
    var status: Int32 = 0
    while waitpid(child.pid, &status, 0) < 0, errno == EINTR {}
    let exited = status & 0x7f == 0
    exit(exited ? (status >> 8) & 0xff : 128 + (status & 0x7f))
}
