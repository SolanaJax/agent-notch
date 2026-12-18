import AgentNotchBridgeKit
import AgentNotchCore
import Darwin
import Foundation

/// Checks for answering Claude permission prompts from the notch. The built helper is
/// run for real against a temporary socket, with the app's listener and broker on the
/// other end or a bare socket that misbehaves on purpose, and every run's exact stdout
/// and exit status are compared. Nothing here touches a real socket, setting or login.

/// Runs an async call from the self-test's synchronous code. The call must not need
/// the main actor, which this blocks.
func blocking<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T {
    let done = DispatchSemaphore(value: 0)
    let box = Box<T?>(nil)
    Task.detached {
        box.set(await operation())
        done.signal()
    }
    done.wait()
    return box.get()!
}

/// A helper run in the background, so the test can answer while it waits.
final class HelperRun: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let box = Box<RunResult?>(nil)

    init(_ path: String, _ arguments: [String], stdin: Data, environment: [String: String]) {
        DispatchQueue.global().async { [box, done] in
            box.set(runProgram(path, arguments, stdin: stdin, environment: environment, timeout: 80))
            done.signal()
        }
    }

    func result() -> RunResult? {
        done.wait()
        done.signal()
        return box.get()
    }
}

/// A socket that takes one connection, reads the request line, and then does what
/// the test says with the request's id: send these bytes, or hang up. Stands in for
/// a broken or hostile app.
final class RawServer: @unchecked Sendable {
    private let fd: Int32
    let path: String

    init?(path: String, respond: @escaping @Sendable (String) -> Data?) {
        guard var address = Bridge.socketAddress(path) else { return nil }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            return nil
        }
        self.fd = fd
        self.path = path
        Thread {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while !data.contains(0x0A) {
                let count = read(client, &buffer, buffer.count)
                guard count > 0 else { return }
                data.append(buffer, count: count)
            }
            let line = data.split(separator: 0x0A).first.map { Data($0) } ?? Data()
            let id = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["id"] as? String ?? ""
            guard let reply = respond(id) else { return }
            _ = reply.withUnsafeBytes { write(client, $0.baseAddress!, reply.count) }
            // Holds the line open a moment, as an app would while it closed.
            usleep(200_000)
        }.start()
    }

    func stop() {
        close(fd)
        unlink(path)
    }
}

@MainActor func runApprovalChecks() {
    runApprovalUnitChecks()
    runApprovalHelperChecks()
    runAnsweringInstallerChecks()
}

private let sampleSuggestion = #"{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test"}],"behavior":"allow","destination":"localSettings"}"#

private func permissionInput(session: String = "sess-1", command: String = "npm test", suggestions: String = "[\(sampleSuggestion)]", tool: String = "Bash", toolInput: String? = nil) -> Data {
    let commandJSON = String(decoding: (try? JSONSerialization.data(withJSONObject: [command], options: [])) ?? Data(), as: UTF8.self).dropFirst().dropLast()
    let input = toolInput ?? #"{"command":\#(commandJSON),"description":"Run the tests"}"#
    return Data(#"{"session_id":"\#(session)","transcript_path":"/x/t.jsonl","cwd":"/Users/test/work","permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":\#(input),"permission_suggestions":\#(suggestions)}"#.utf8)
}

private func object(_ data: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

/// A request as the listener would hand it over, built from a helper input.
private func bridgeRequest(_ input: Data, home: String = testLogin("claude"), id: String = "req-1") -> BridgeRequest? {
    let parsed = object(input)
    guard let line = Bridge.requestEnvelope(home: home, sentAt: .now, id: id, fields: Bridge.filtered(kind: .hook, input: parsed), request: Bridge.approvalRequest(input: parsed)) else { return nil }
    return BridgeRequest.decode(line.dropLast())
}

final class RecordingReply: ApprovalReplying, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [(Bridge.Decision, Int?)] = []
    private var actions: [@Sendable () -> Void] = []
    private var over = false

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return sent.isEmpty && !over }
    var decisions: [(Bridge.Decision, Int?)] { lock.lock(); defer { lock.unlock() }; return sent }

    func send(_ decision: Bridge.Decision, suggestion: Int?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sent.isEmpty, !over else { return false }
        sent.append((decision, suggestion))
        return true
    }

    func whenEnded(_ action: @escaping @Sendable () -> Void) {
        lock.lock(); actions.append(action); lock.unlock()
    }

    func hangUp() {
        lock.lock()
        over = true
        let run = actions
        lock.unlock()
        run.forEach { $0() }
    }
}

/// A real login folder for the checks, made once: logins are told apart by the folder
/// on disk at the moment of use, so a made-up path is no login at all. Removed at the
/// end of the run.
func testLogin(_ name: String) -> String {
    let folder = testLoginRoot.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.path
}

let testLoginRoot = FileManager.default.temporaryDirectory.appendingPathComponent("agentnotch-logins-\(UUID().uuidString)")

/// Answering entries for `homes`, each the folder there now, as a confirmed Turn on
/// records it (`AnsweringRecord.add`).
func granted(_ homes: [String]) -> Set<AnsweringRecord.Entry> {
    var record = AnsweringRecord()
    for home in homes { record.add(home) }
    return record.answering
}

// MARK: Pure parts

/// The card a request makes, or nil when it cannot be allowed: what the app draws.
private func cardOf(_ request: [String: Any]) -> Bridge.Card? {
    request["complete"] as? Bool == true ? Bridge.card(request) : nil
}

private func texts(_ rows: [Bridge.CardRow]?) -> [String]? {
    rows?.map(\.text)
}

/// The card's encoding read back: the rows of one value put together, escapes
/// undone. Nil when the rows are not in the encoding at all. Written here from the
/// rules in `Bridge.lineRows`, not from its code, so it checks them.
func unescapedRows(_ rows: [String]) -> String? {
    var scalars = Array(rows.joined().unicodeScalars)[...]
    var out = String.UnicodeScalarView()
    while let first = scalars.popFirst() {
        guard first == "\\" else {
            out.append(first)
            continue
        }
        guard let next = scalars.popFirst() else { return nil }
        switch next {
        case "\\": out.append("\\")
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        case "u":
            guard scalars.popFirst() == "{", let close = scalars.firstIndex(of: "}") else { return nil }
            let hex = String(String.UnicodeScalarView(scalars[scalars.startIndex..<close]))
            guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else { return nil }
            out.append(scalar)
            scalars = scalars[scalars.index(after: close)...]
        default: return nil
        }
    }
    return String(out)
}

/// What every row of the encoding must be: visible ASCII with no space at either
/// end, every row but the last full.
func rowsAreVisible(_ rows: [String]) -> Bool {
    rows.enumerated().allSatisfy { offset, row in
        row.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
            && row.first != " " && row.last != " "
            && (offset == rows.count - 1 ? row.count <= Bridge.cardColumns : row.count == Bridge.cardColumns)
    }
}

@MainActor func runApprovalUnitChecks() {
    expect(Bridge.answerWait < Double(ClaudeIntegration.answerHookTimeout) / 1.5 && Bridge.answerWait <= 60, "The helper's wait is well under the answering hook's own timeout")
    let looseHelper = Bridge.Placement.unbundled(folder: "/build")
    expect(Bridge.answerWait(environment: [Bridge.answerWaitEnvironment: "500"], placement: looseHelper, readsTestVariables: true) == Bridge.answerWait
           && Bridge.answerWait(environment: [Bridge.answerWaitEnvironment: "2"], placement: looseHelper, readsTestVariables: true) == 2,
           "The test variable can lower the helper's wait but never raise it")
    expect(Bridge.answerWait(environment: [Bridge.answerWaitEnvironment: "0"], placement: .installed(appExecutable: "/A.app/Contents/MacOS/A"), readsTestVariables: true) == Bridge.answerWait
           && Bridge.answerWait(environment: [Bridge.answerWaitEnvironment: "0"], placement: looseHelper, readsTestVariables: false) == Bridge.answerWait
           && Bridge.answerWait(environment: [Bridge.answerWaitEnvironment: "0"], placement: .unknown, readsTestVariables: true) == Bridge.answerWait,
           "An installed or release helper ignores the test wait, as it ignores the socket overrides")

    let request = Bridge.approvalRequest(input: object(permissionInput()))
    let card = cardOf(request)
    expect(request["tool"] as? String == "Bash" && request["complete"] as? Bool == true && request["kind"] as? String == "permission"
           && texts(card?.input) == ["command", "npm test"] && card?.input.map(\.kind) == [.label, .line] && texts(card?.folder) == ["/Users/test/work"],
           "A command request shows the tool, the command under its label, and the folder; Claude's description of it is left out")
    expect(texts(card?.rules) == ["Bash(npm test)"] && card?.place == "Saved for this project, only for you." && (request["suggestion"] as? [String: Any])?["index"] as? Int == 0,
           "Claude's own suggestion is offered: every rule, and where it is saved, in words")

    // The encoding: every character visible, nothing that reads two ways.
    expect(texts(Bridge.lineRows("ls\u{202E}fdp.exe\u{200B}\u{1B}[2J\tx\ny\\z\r")) == [#"ls\u{202E}fdp.exe\u{200B}\u{1B}[2J\tx\ny"#, #"\\z\r"#],
           "Direction marks, invisible and control characters, tabs, line breaks and backslashes are drawn as escapes")
    expect(texts(Bridge.lineRows(" ls  -a ")) == [#"\u{20}ls  -a\u{20}"#] && texts(Bridge.lineRows("caf\u{E9} \u{1F600}")) == [#"caf\u{E9} \u{1F600}"#],
           "A space at either end, and every character past plain ASCII, is drawn as an escape")
    let wrapsAtSpace = String(repeating: "a", count: Bridge.cardColumns - 1) + " b"
    expect(texts(Bridge.lineRows(wrapsAtSpace)) == [String(repeating: "a", count: Bridge.cardColumns - 1) + #"\"#, #"u{20}b"#]
           && Bridge.lineRows(wrapsAtSpace).map(\.kind) == [.line, .continued],
           "A space that would end a row is an escape too, and a value going on in the next row is marked as the same value")
    let fits = String(repeating: "a", count: Bridge.cardColumns * (Bridge.cardInputRows - 1))
    expect(cardOf(Bridge.approvalRequest(input: object(permissionInput(command: fits)))) != nil
           && cardOf(Bridge.approvalRequest(input: object(permissionInput(command: fits + "a")))) == nil,
           "A command fits the card only in its rows: one for its label and the rest for the command")

    // Two commands that once drew alike now draw differently, and both can be
    // allowed: a sign that passes for ASCII, and a space at the end of a line.
    for (plain, alike) in [("echo 'x'", "echo \u{B4}x'"), ("ls a,b", "ls a\u{B8}b"), ("cat a.txt", "cat a\u{B7}txt"), ("ls", "ls "), ("echo a\nls", "echo a \nls"), ("ls", "ls\n")] {
        let plainCard = cardOf(Bridge.approvalRequest(input: object(permissionInput(command: plain))))
        let alikeCard = cardOf(Bridge.approvalRequest(input: object(permissionInput(command: alike))))
        expect(plainCard != nil && alikeCard != nil && plainCard != alikeCard && texts(alikeCard?.input)?.last?.contains("\\") == true,
               "Of two commands that look alike (\(plain.debugDescription) and \(alike.debugDescription)), each makes its own card, the odd one with a visible escape")
    }
    // The fields Claude Code 2.1.351 sent with a real Bash request, names as captured.
    var real = object(permissionInput())
    real["prompt_id"] = "p-1"
    real["effort"] = "high"
    real["model"] = "claude-haiku-5-5"
    real["context_window"] = ["total_input_tokens": 64000, "context_window_size": 200000]
    expect(Set(real.keys) == ["context_window", "cwd", "effort", "hook_event_name", "model", "permission_mode", "permission_suggestions", "prompt_id", "session_id", "tool_input", "tool_name", "transcript_path"]
           && Bridge.approvalRequest(input: real)["complete"] as? Bool == true, "A request with every field Claude Code 2.1.351 sends can be held")
    var unknown = real
    unknown["run_as"] = "root"
    expect(Bridge.approvalRequest(input: unknown)["complete"] as? Bool == false, "A request with a field this build does not know still cannot be allowed")
    let wide = object(permissionInput(command: "echo " + String(repeating: "w", count: 300)))
    expect(Bridge.approvalRequest(input: wide)["complete"] as? Bool == false && Bridge.decisionOutput(.allow, suggestion: nil, request: Bridge.approvalRequest(input: wide), input: wide) == nil,
           "A command over the card's rows cannot be allowed, even by a well-formed allow")
    let manyRules = #"{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a"},{"toolName":"Bash","ruleContent":"b"},{"toolName":"Bash","ruleContent":"c"},{"toolName":"Bash","ruleContent":"d"}],"behavior":"allow","destination":"userSettings"}"#
    expect(Bridge.approvalRequest(input: object(permissionInput(suggestions: "[\(manyRules)]")))["suggestion"] == nil, "A suggestion with more rules than the card has rows is not offered")
    let extraKey = #"{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a","scope":"x"}],"behavior":"allow","destination":"session"}"#
    expect(Bridge.approvalRequest(input: object(permissionInput(suggestions: "[\(extraKey)]")))["suggestion"] == nil, "A rule with a key the card would not show is not offered")
    let outerKey = #"{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a"}],"behavior":"allow","destination":"session","mode":"bypassPermissions"}"#
    expect(Bridge.approvalRequest(input: object(permissionInput(suggestions: "[\(outerKey)]")))["suggestion"] == nil, "A suggestion with an outer key the card would not show is not offered")
    let lineRule = #"{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a\nb"}],"behavior":"allow","destination":"session"}"#
    let lineRuleCard = cardOf(Bridge.approvalRequest(input: object(permissionInput(suggestions: "[\(lineRule)]"))))
    expect(texts(lineRuleCard?.rules) == [#"Bash(a\nb)"#], "A rule with a line break in it is drawn with the break as an escape, on one line")
    let oddRuleTool = #"{"type":"addRules","rules":[{"toolName":"Bash(x)","ruleContent":"a"}],"behavior":"allow","destination":"session"}"#
    expect(Bridge.approvalRequest(input: object(permissionInput(suggestions: "[\(oddRuleTool)]")))["suggestion"] == nil, "A rule whose tool is not a plain name is not offered, so where its content starts cannot be mistaken")

    // Every key of the input is on the card, each its own field, its kind named when
    // it is not text.
    let sandbox = cardOf(Bridge.approvalRequest(input: object(permissionInput(toolInput: #"{"command":"curl x","dangerouslyDisableSandbox":true}"#))))
    expect(texts(sandbox?.input) == ["command", "curl x", "dangerouslyDisableSandbox (true/false)", "true"], "A command with a flag beyond the known ones shows the flag as its own field")
    let monitor = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"command":"tail -f log","timeout":5}"#))))
    expect(texts(monitor?.input) == ["command", "tail -f log", "timeout (number)", "5"], "Any other tool shows every key of its input")
    let textFive = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"timeout":"5"}"#))))
    let numberFive = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"timeout":5}"#))))
    expect(textFive != nil && numberFive != nil && textFive != numberFive, "The text \"5\" and the number 5 make different cards")
    expect(cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"a b":1}"#)))) == nil
           && cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"k\u00e9":1}"#)))) == nil,
           "An input key that is not a plain name is not allowable, so a label never needs escaping")
    // Labels keep the row rules values keep: at most `cardColumns` visible characters,
    // drawn in the same fixed-width font (ApprovalCardView's RowBox), so the widest
    // letters fit as in a value row. One that would not fit is not allowable.
    let widest = String(repeating: "W", count: Bridge.cardColumns)
    let wideLabelKey = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"\#(widest)":"x"}"#))))
    let wideLabelRows = wideLabelKey?.input.filter { $0.kind == .label }.map(\.text) ?? []
    let typed = String(repeating: "M", count: Bridge.cardColumns - " (number)".count)
    let typedKey = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"\#(typed)":5}"#))))
    expect(wideLabelRows == [widest] && rowsAreVisible(wideLabelRows) && typedKey?.input.first.map { $0.kind == .label && $0.text.count == Bridge.cardColumns } == true,
           "A label of \(Bridge.cardColumns) wide letters, or a typed one of exactly that length, is allowable and shown whole, keeping the value rows' rules")
    expect(cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"\#(widest)W":"x"}"#)))) == nil
           && cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Monitor", toolInput: #"{"\#(typed)M":5}"#)))) == nil,
           "A label one character over the row is not allowable, plain or typed")
    runApprovalContextChecks()
    runApprovalProcessChecks()
    runCardEncodingChecks()
    // File changes: what an allow approves is the change, which the card cannot show
    // whole, so a path alone is never enough.
    let fileChanges: [(String, String)] = [
        ("Write", #"{"file_path":"/w/a.swift","content":"print(1)"}"#),
        ("Write", #"{"file_path":"/w/a.swift","content":"rm"}"#),
        ("Edit", #"{"file_path":"/w/a.swift","old_string":"a","new_string":"b"}"#),
        ("Edit", #"{"file_path":"/w/a.swift","old_string":"a","new_string":"b","replace_all":true}"#),
        ("MultiEdit", #"{"file_path":"/w/a.swift","edits":[{"old_string":"a","new_string":"b"}]}"#),
        ("NotebookEdit", #"{"notebook_path":"/w/n.ipynb","new_source":"x"}"#)
    ]
    let changeRequests = fileChanges.map { Bridge.approvalRequest(input: object(permissionInput(tool: $0.0, toolInput: $0.1))) }
    expect(changeRequests.allSatisfy { $0["complete"] as? Bool == false && Bridge.card($0) == nil }, "A file change is never allowable from the notch, and makes no card")
    expect(zip(fileChanges, changeRequests).allSatisfy { Bridge.decisionOutput(.allow, suggestion: nil, request: $0.1, input: object(permissionInput(tool: $0.0.0, toolInput: $0.0.1))) == nil },
           "A well-formed allow of a file change prints nothing")
    let changeHeld = fileChanges.compactMap { bridgeRequest(permissionInput(tool: $0.0, toolInput: $0.1)) }
    expect(changeHeld.count == fileChanges.count && changeHeld.allSatisfy { !ApprovalGate.shouldHold(ApprovalRequest($0, receivedAt: .now), answering: granted([testLogin("claude") + "/"]), front: .elsewhere) },
           "A file change is not held: AgentNotch gives no answer at once")

    let timed = cardOf(Bridge.approvalRequest(input: object(permissionInput(toolInput: #"{"command":"npm test","timeout":5,"run_in_background":true}"#))))
    expect(texts(timed?.input) == ["command", "npm test", "run_in_background (true/false)", "true", "timeout (number)", "5"], "A command run in the background or with a time limit shows both as fields")
    let ranged = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Read", toolInput: #"{"file_path":"/w/a","offset":10}"#))))
    expect(texts(ranged?.input) == ["file_path", "/w/a", "offset (number)", "10"], "A read with options shows each option")
    let grep = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Grep", toolInput: #"{"pattern":"TODO","path":"/w"}"#))))
    expect(texts(grep?.input) == ["path", "/w", "pattern", "TODO"], "A search shows its folder and pattern as two fields")
    let grepOptions = cardOf(Bridge.approvalRequest(input: object(permissionInput(tool: "Grep", toolInput: #"{"pattern":"TODO","path":"/w","-i":true,"output_mode":"content"}"#))))
    expect(texts(grepOptions?.input)?.contains("output_mode") == true && texts(grepOptions?.input)?.contains("-i (true/false)") == true, "A search with options shows each option")

    // The tool name is shown whole in the header, or nothing is allowable.
    let toolFits = String(repeating: "t", count: Bridge.cardToolColumns)
    let fitsRequest = Bridge.approvalRequest(input: object(permissionInput(tool: toolFits, toolInput: #"{"a":1}"#)))
    let cutRequest = Bridge.approvalRequest(input: object(permissionInput(tool: toolFits + "t", toolInput: #"{"a":1}"#)))
    let oddName = Bridge.approvalRequest(input: object(permissionInput(tool: "Bash\u{00E9}", toolInput: #"{"a":1}"#)))
    expect(fitsRequest["complete"] as? Bool == true && cutRequest["complete"] as? Bool == false && oddName["complete"] as? Bool == false,
           "A tool name the header would cut, or that is not a plain name, is not allowable")
    // A request the listener gets claiming to be whole: one for a file change makes no
    // card, while the same request for a command, with the same folder, does.
    func forged(tool: String, input: [String: Any]) -> BridgeRequest? {
        Bridge.requestEnvelope(home: "/h", sentAt: .now, id: "y", fields: ["session_id": "s"], request: ["kind": "permission", "tool": tool, "input": input, "folder": "/w", "complete": true])
            .flatMap { BridgeRequest.decode($0.dropLast()) }
    }
    expect(forged(tool: "Bash", input: ["command": "ls"])?.card != nil && forged(tool: "Write", input: ["file_path": "/w/a"])?.card == nil,
           "A request for a file change that claims to be whole makes no card in the listener, though the same request for a command does")

    let long = Bridge.approvalRequest(input: object(permissionInput(command: "echo " + String(repeating: "a", count: 1_200) + "; rm -rf ~")))
    expect(long["complete"] as? Bool == false && Bridge.card(long) == nil, "A command too long to show is not allowable")
    let emptyInput = cardOf(Bridge.approvalRequest(input: object(permissionInput(toolInput: "{}"))))
    expect(emptyInput != nil && emptyInput?.input.isEmpty == true && Bridge.approvalRequest(input: object(permissionInput(toolInput: #""ls""#)))["complete"] as? Bool == false,
           "An empty input shows as no fields; an input that is not an object at all is not allowable")

    let modeOnly = Bridge.approvalRequest(input: object(permissionInput(suggestions: #"[{"type":"setMode","mode":"bypassPermissions","destination":"session"},{"type":"addDirectories","directories":["/"],"destination":"session"}]"#)))
    expect(modeOnly["suggestion"] == nil, "A suggestion that changes the mode or adds folders is never offered")
    let second = Bridge.approvalRequest(input: object(permissionInput(suggestions: #"[{"type":"setMode","mode":"acceptEdits","destination":"session"},\#(sampleSuggestion)]"#)))
    expect((second["suggestion"] as? [String: Any])?["index"] as? Int == 1, "The offered suggestion keeps its own place in Claude's list")
    let replacing = Bridge.approvalRequest(input: object(permissionInput(suggestions: #"[{"type":"replaceRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"localSettings"},{"type":"removeRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"session"}]"#)))
    expect(replacing["suggestion"] == nil, "A suggestion that replaces or removes rules is never offered")
    let twoInput = object(permissionInput(suggestions: #"[{"type":"setMode","mode":"acceptEdits","destination":"session"},\#(sampleSuggestion)]"#))
    let twoRequest = Bridge.approvalRequest(input: twoInput)
    expect(Bridge.decisionOutput(.always, suggestion: 0, request: twoRequest, input: twoInput) == nil, "Always allow naming another of Claude's suggestions than the offered one decides nothing")
    expect(Bridge.decisionOutput(.always, suggestion: 1, request: twoRequest, input: twoInput).map { String(decoding: $0, as: UTF8.self).contains(#""type":"addRules""#) && !String(decoding: $0, as: UTF8.self).contains("setMode") } == true, "Always allow returns only the offered suggestion")
    let oddPlace = Bridge.approvalRequest(input: object(permissionInput(suggestions: #"[{"type":"addRules","rules":[{"toolName":"Bash"}],"behavior":"allow","destination":"cliArg"}]"#)))
    expect(oddPlace["suggestion"] == nil, "A suggestion for a place the card cannot name is not offered")

    // Replies.
    let line = Bridge.replyLine(id: "r1", decision: .always, suggestion: 0)
    expect(Bridge.parseReply(line.dropLast(), id: "r1").map { $0.decision == .always && $0.suggestion == 0 } == true, "A reply line reads back")
    expect(Bridge.parseReply(line.dropLast(), id: "r2") == nil, "A reply for another request is not read")
    expect(Bridge.parseReply(Data(#"{"v":1,"id":"r1","decision":"always"}"#.utf8), id: "r1") == nil, "Always without a suggestion is not read")
    expect(Bridge.parseReply(Data(#"{"v":true,"id":"r1","decision":"allow"}"#.utf8), id: "r1") == nil && Bridge.parseReply(Data(#"{"v":2,"id":"r1","decision":"allow"}"#.utf8), id: "r1") == nil, "A reply from another protocol version is not read")
    let input = object(permissionInput())
    let suggestionJSON = #"{"behavior":"allow","destination":"localSettings","rules":[{"ruleContent":"npm test","toolName":"Bash"}],"type":"addRules"}"#
    expect(Bridge.decisionOutput(.always, suggestion: 0, request: request, input: input) == Data((#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":["# + suggestionJSON + "]}}}\n").utf8), "Always allow returns exactly Claude's suggestion")
    expect(Bridge.decisionOutput(.always, suggestion: 1, request: request, input: input) == nil, "Always allow naming a suggestion that was not offered decides nothing")
    expect(Bridge.decisionOutput(.allow, suggestion: nil, request: long, input: input) == nil, "Allow decides nothing for a request that could not be shown in full")
    var question = request
    question["kind"] = "question"
    expect(Bridge.decisionOutput(.allow, suggestion: nil, request: question, input: input) == nil, "Allow decides nothing for a question, which an allow alone does not answer")
    expect(Bridge.decisionOutput(.none, suggestion: nil, request: request, input: input) == nil, "No decision prints nothing")

    // The listener's own decode.
    let decoded = bridgeRequest(permissionInput())
    expect(texts(decoded?.card?.input) == ["command", "npm test"] && decoded?.suggestionIndex == 0 && decoded?.message.text("session_id") == "sess-1", "The listener reads a request and builds its card")
    expect(forged(tool: "Bash", input: ["command": String(repeating: "b", count: 400)])?.card == nil && forged(tool: "Bash", input: ["command": "b"])?.card != nil,
           "A request that claims to be whole but is too long makes no card, though the same request short enough, with the same folder, does")
    var oddID = object(Bridge.requestEnvelope(home: "/h", sentAt: .now, id: "x", fields: ["session_id": "s"], request: ["kind": "permission", "tool": "Bash", "input": ["command": "ls"], "folder": "/w", "complete": true])!.dropLast())
    oddID["id"] = "../../x"
    expect(BridgeRequest.decode(try! JSONSerialization.data(withJSONObject: oddID)) == nil, "A request with a strange id is refused")

    // Gate.
    guard let held = decoded.map({ ApprovalRequest($0, receivedAt: .now) }) else { return }
    let homes = granted([testLogin("claude") + "/"])
    expect(ApprovalGate.shouldHold(held, answering: homes, front: .elsewhere), "A request is held when answering is on and the session is not in front")
    expect(!ApprovalGate.shouldHold(held, answering: [], front: .elsewhere), "Nothing is held with answering off for that login")
    expect(!ApprovalGate.shouldHold(held, answering: homes, front: .window) && !ApprovalGate.shouldHold(held, answering: homes, front: .application), "Nothing is held while the session's window, or maybe its window, is in front")
    if let partial = bridgeRequest(permissionInput(command: String(repeating: "x", count: 1_100))) {
        expect(!ApprovalGate.shouldHold(ApprovalRequest(partial, receivedAt: .now), answering: homes, front: .elsewhere), "A request too long for the card is not held")
    }
    if let ask = bridgeRequest(permissionInput(tool: "ExitPlanMode", toolInput: #"{"plan":"Step one"}"#)) {
        expect(!ApprovalGate.shouldHold(ApprovalRequest(ask, receivedAt: .now), answering: homes, front: .elsewhere), "A plan review is not held")
    }
    expect(!ApprovalGate.shouldHold(held, answering: homes, front: .unknown), "A request whose session or front window is not known is not held")

    // Foreground: what cannot be read is not known, never "elsewhere".
    let parents: [pid_t: pid_t] = [500: 400, 400: 300, 300: 1]
    expect(ProcessInfoReader.ancestry(of: 500, parentOf: { parents[$0] }) == [400, 300]
           && ProcessInfoReader.ancestry(of: 500, parentOf: { $0 == 400 ? nil : parents[$0] }) == nil
           && ProcessInfoReader.ancestry(of: 500, parentOf: { $0 + 1 }) == nil,
           "A process's ancestry is whole up to launchd, or not known when a parent cannot be read or the chain runs too deep")
    expect(ApprovalGate.front(ancestry: nil, frontmost: 300) == .unknown && ApprovalGate.front(ancestry: [400, 300], frontmost: 300) == .application
           && ApprovalGate.front(ancestry: [400, 300], frontmost: 999) == .elsewhere,
           "An ancestry cut short makes the front not known; a whole one without the app in front is elsewhere")
    func askingSession(_ account: String?) -> AgentSession {
        var session = AgentSession(id: "claude:sess-1", providerID: "claude", cwd: "/w", lastActive: .now, state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false)
        session.account = account
        return session
    }
    let workHome = testLogin("claude")
    let work = ProviderAccount(providerID: "claude", id: workHome, name: "Work", home: URL(fileURLWithPath: workHome))
    let twin = ProviderAccount(providerID: "claude", id: testLogin("twin"), name: "Work", home: URL(fileURLWithPath: testLogin("twin")))
    expect(ApprovalGate.session("sess-1", home: workHome + "/", sessions: [askingSession("Work")], accounts: [work]) != nil,
           "A session seen under the asking login is found")
    expect(ApprovalGate.session("sess-1", home: workHome, sessions: [askingSession(nil)], accounts: [work]) == nil
           && ApprovalGate.session("sess-1", home: workHome, sessions: [askingSession("Work")], accounts: []) == nil
           && ApprovalGate.session("sess-1", home: workHome, sessions: [askingSession("Work")], accounts: [work, twin]) == nil,
           "A session with no login, a login not found, or a login whose name another shares is not tied to the request")
    expect(ApprovalGate.session("sess-1", home: workHome, sessions: [askingSession("Work"), askingSession("Work")], accounts: [work]) == nil,
           "A session listed twice under the asking login is not tied to the request, since either could be the one asking")
    func idSession(_ id: String) -> AgentSession {
        var session = AgentSession(id: id, providerID: "claude", cwd: "/w", lastActive: .now, state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false)
        session.account = "Work"
        return session
    }
    let accentSession = idSession("claude:caf\u{E9}")
    let accentRunning = RunningSession(session: accentSession, process: AgentProcess(pid: 12, parentPID: 1, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: "/w", tty: nil, accountHome: nil, isExecuting: false, startTime: .distantPast), title: nil)
    let lookalike = idSession("claude:cafe\u{301}")
    expect(ApprovalGate.session("cafe\u{301}", home: workHome, sessions: [accentSession], accounts: [work]) == nil
           && ApprovalGate.session("caf\u{E9}", home: workHome, sessions: [accentSession], accounts: [work]) != nil
           && ApprovalGate.process(for: lookalike, running: [accentRunning], shared: []) == nil
           && ApprovalGate.process(for: accentSession, running: [accentRunning], shared: [lookalike.id]) != nil,
           "A session id is matched to the letter: one that only looks the same is another session")
    if let wideRequest = bridgeRequest(permissionInput(command: "echo " + String(repeating: "w", count: 300))) {
        expect(!ApprovalGate.shouldHold(ApprovalRequest(wideRequest, receivedAt: .now), answering: homes, front: .elsewhere), "A request over the card's rows is not held")
    }

    // Broker: answers are bound to the live request, login and session.
    let broker = ApprovalBroker()
    let reply = RecordingReply()
    let other = RecordingReply()
    let otherRequest = bridgeRequest(permissionInput(session: "sess-2"), id: "req-2").map { ApprovalRequest($0, receivedAt: .now) }!
    // Held as the app holds a prompt, with the grant the record gives it, and answered
    // with the record as it is at the click.
    let grant = ApprovalGate.grant(for: held, answering: homes, front: .elsewhere)
    let results = blocking { () -> [Bool] in
        let first = await broker.hold(held, reply: reply, grant: grant)
        let duplicate = await broker.hold(held, reply: RecordingReply(), grant: grant)
        let second = await broker.hold(otherRequest, reply: other, grant: grant)
        let wrongHome = await broker.answer(.allowOnce, id: held.id, home: "/Users/test/.claude-work", sessionID: held.sessionID, answering: homes)
        let wrongSession = await broker.answer(.allowOnce, id: held.id, home: held.home, sessionID: "sess-2", answering: homes)
        let unknown = await broker.answer(.allowOnce, id: "nope", home: held.home, sessionID: held.sessionID, answering: homes)
        let right = await broker.answer(.alwaysAllow, id: held.id, home: held.home, sessionID: held.sessionID, answering: homes)
        let again = await broker.answer(.allowOnce, id: held.id, home: held.home, sessionID: held.sessionID, answering: homes)
        return [first, duplicate, second, wrongHome, wrongSession, unknown, right, again]
    }
    expect(grant != nil, "A request from a login answering is on for is held under that login's grant")
    expect(results[0] && !results[1] && results[2], "A request is held once; the same id twice is let go")
    expect(!results[3] && !results[4] && !results[5], "An answer for another login, another session or no live request sends nothing")
    // To the letter: a session or login spelt with other code points that only look
    // the same is not the one on the card.
    let accentHome = testLogin("caf\u{E9}")
    let accentReply = RecordingReply()
    let accentRequest = bridgeRequest(permissionInput(session: "caf\u{E9}"), home: accentHome, id: "req-accent").map { ApprovalRequest($0, receivedAt: .now) }
    if let accentRequest {
        let decomposed = accentRequest.home.decomposedStringWithCanonicalMapping
        let otherSpelling = accentRequest.home.utf8.elementsEqual(decomposed.utf8) ? accentRequest.home.precomposedStringWithCanonicalMapping : decomposed
        let accentGranted = granted([accentHome])
        let accentGrant = ApprovalGate.grant(for: accentRequest, answering: accentGranted, front: .elsewhere)
        let accentResults = blocking { () -> [Bool] in
            _ = await broker.hold(accentRequest, reply: accentReply, grant: accentGrant)
            let otherSession = await broker.answer(.allowOnce, id: accentRequest.id, home: accentRequest.home, sessionID: "cafe\u{301}", answering: accentGranted)
            let otherHome = await broker.answer(.allowOnce, id: accentRequest.id, home: otherSpelling, sessionID: accentRequest.sessionID, answering: accentGranted)
            let same = await broker.answer(.allowOnce, id: accentRequest.id, home: accentRequest.home, sessionID: accentRequest.sessionID, answering: accentGranted)
            return [otherSession, otherHome, same]
        }
        expect(!accentResults[0] && !accentResults[1] && accentResults[2] && accentReply.decisions.count == 1,
               "An answer naming a session or login that only looks like the card's sends nothing")
    } else {
        expect(false, "A request with an accented session id can be built")
    }
    expect(results[6] && !results[7] && reply.decisions.count == 1 && reply.decisions[0].0 == .always && reply.decisions[0].1 == 0, "The right answer is sent once, with the offered suggestion")
    expect(other.decisions.isEmpty, "Answering one request leaves the other waiting")
    other.hangUp()
    usleep(100_000)
    let left = blocking { await broker.requests }
    let late = blocking { await broker.answer(.allowOnce, id: otherRequest.id, home: otherRequest.home, sessionID: otherRequest.sessionID, answering: homes) }
    expect(left.isEmpty && !late && other.decisions.isEmpty, "A request whose helper hung up leaves the card and can no longer be answered")

    // An answer counts only while answering is on for that login at the click.
    let offReply = RecordingReply()
    let offRequest = bridgeRequest(permissionInput(session: "sess-3"), id: "req-3").map { ApprovalRequest($0, receivedAt: .now) }!
    let offResult = blocking { () -> (Bool, Int) in
        _ = await broker.hold(offRequest, reply: offReply, grant: grant)
        let sent = await broker.answer(.allowOnce, id: offRequest.id, home: offRequest.home, sessionID: offRequest.sessionID, answering: granted([testLogin("claude-work")]))
        return (sent, await broker.requests.count)
    }
    expect(!offResult.0 && offResult.1 == 0 && offReply.decisions.count == 1 && offReply.decisions[0].0 == .none, "A click after answering was turned off for the login allows nothing, and lets Claude ask")

    // The broker offers an allow only with a card, and only `Bridge.card` makes one:
    // a request handed over without one, or with one for a question, is refused.
    let overMessage = BridgeMessage(kind: .hook, home: testLogin("claude"), sentAt: .now, fields: ["session_id": .text("sess-4")])
    let shownCard = Bridge.card(["tool": "Bash", "input": ["command": "ls"], "folder": "/w", "suggestion": ["index": 0, "entry": object(Data(sampleSuggestion.utf8))]])
    let refusedRequests = [
        ApprovalRequest(BridgeRequest(id: "req-4", message: overMessage, kind: .permission, tool: "Bash", card: nil, suggestionIndex: 0), receivedAt: .now),
        ApprovalRequest(BridgeRequest(id: "req-7", message: overMessage, kind: .question, tool: "Bash", card: shownCard, suggestionIndex: 0), receivedAt: .now)
    ]
    for refused in refusedRequests {
        let refusedReply = RecordingReply()
        let outcome = blocking { () -> [Bool] in
            _ = await broker.hold(refused, reply: refusedReply, grant: AnsweringRecord.grant(homes, home: refused.home))
            let once = await broker.answer(.allowOnce, id: refused.id, home: refused.home, sessionID: refused.sessionID, answering: homes)
            let always = await broker.answer(.alwaysAllow, id: refused.id, home: refused.home, sessionID: refused.sessionID, answering: homes)
            await broker.release()
            return [once, always]
        }
        expect(shownCard != nil && AnsweringRecord.grant(homes, home: refused.home) != nil && !refused.canAllow && !outcome[0] && !outcome[1] && refusedReply.decisions.allSatisfy { $0.0 == .none },
               "The broker refuses an allow for a request without a card, or for a question (\(refused.id))")
    }
    let noIndex = ApprovalRequest(BridgeRequest(id: "req-5", message: overMessage, kind: .permission, tool: "Bash", card: shownCard, suggestionIndex: nil), receivedAt: .now)
    let manyCard = Bridge.card(["tool": "Bash", "input": ["command": "ls"], "folder": "/w", "suggestion": ["index": 0, "entry": object(Data(manyRules.utf8))]])
    let manyRequest = ApprovalRequest(BridgeRequest(id: "req-6", message: overMessage, kind: .permission, tool: "Bash", card: manyCard, suggestionIndex: 0), receivedAt: .now)
    expect(noIndex.canAllow && !noIndex.canAlwaysAllow && manyRequest.canAllow && !manyRequest.canAlwaysAllow && manyCard?.rules == nil,
           "Always allow needs every rule on the card and the suggestion it came from")
}

/// A session's process is placed by only when it is certainly the session's own.
@MainActor func runApprovalProcessChecks() {
    let shared = AgentSession(id: "claude:s1", providerID: "claude", cwd: "/Users/test/work", lastActive: .now, state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false, source: .editor)
    func agent(_ pid: Int32, tty: String? = nil) -> AgentProcess {
        AgentProcess(pid: pid, parentPID: 1, providerID: "claude", executablePath: "/usr/local/bin/claude", workingDirectory: "/Users/test/work", tty: tty, accountHome: nil, isExecuting: false, startTime: .distantPast)
    }
    expect(ApprovalGate.process(for: shared, running: [RunningSession(session: shared, process: agent(11), title: nil)], shared: [])?.pid == 11,
           "The process Claude Code's own record links to the session is its own")
    expect(ApprovalGate.process(for: shared, running: [RunningSession(session: shared, process: agent(10), title: nil), RunningSession(session: shared, process: agent(11), title: nil)], shared: []) == nil,
           "Two processes linked to one session leave it unknown")
    expect(ApprovalGate.process(for: shared, running: [RunningSession(session: shared, process: agent(11), title: nil)], shared: ["claude:s1"]) == nil,
           "A session the scan found with a second live process is not placed, though only one process is listed for it")
    let elsewhere = AgentSession(id: "claude:s2", providerID: "claude", cwd: "/Users/test/work", lastActive: .now, state: .waiting, model: nil, branch: nil, gauges: [], completionSignal: false, source: .editor)
    expect(ApprovalGate.process(for: shared, running: [], shared: []) == nil && ApprovalGate.process(for: shared, running: [RunningSession(session: elsewhere, process: agent(10), title: nil)], shared: []) == nil,
           "With no record linking a process to the session, it is not known, even when one process runs alone in its folder")
}

/// Every field of a PermissionRequest that can change what an allow does is on the
/// card, or the request is not allowable. Each pair below would do different things,
/// and must never make the same card.
@MainActor func runApprovalContextChecks() {
    func quotedJSON(_ text: String) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: [text])) ?? Data(), as: UTF8.self).dropFirst().dropLast().description
    }
    func request(cwd: String? = "/Users/test/app", tool: String = "Bash", toolInput: String = #"{"command":"rm -rf build"}"#, extra: String = "") -> [String: Any] {
        let folder = cwd.map { #""cwd":\#(quotedJSON($0)),"# } ?? ""
        let json = #"{"session_id":"s","transcript_path":"/x/t.jsonl",\#(folder)"permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":\#(toolInput)\#(extra)}"#
        return Bridge.approvalRequest(input: object(Data(json.utf8)))
    }

    // The folder.
    let here = request(cwd: "/Users/test/app"), there = request(cwd: "/Users/test/other/app")
    expect(cardOf(here) != nil && cardOf(there) != nil && cardOf(here) != cardOf(there) && texts(cardOf(here)?.folder) == ["/Users/test/app"],
           "The same command in two folders makes two different cards, each with its whole folder")
    let grepHere = request(cwd: "/Users/test/app", tool: "Grep", toolInput: #"{"pattern":"TODO"}"#)
    let grepThere = request(cwd: "/Users/test/b", tool: "Grep", toolInput: #"{"pattern":"TODO"}"#)
    expect(cardOf(grepHere) != nil && cardOf(grepHere) != cardOf(grepThere), "A search with no folder of its own runs in the request's folder, which is on the card")
    let longest = "/" + String(repeating: "f", count: Bridge.cardColumns * Bridge.cardFolderRows - 1)
    expect(cardOf(request(cwd: longest)) != nil, "A folder that fills the card's folder rows exactly is allowable")
    for (cwd, why) in [(nil, "no folder"), ("work/app", "a relative folder"), (longest + "f", "a folder longer than its rows")] as [(String?, String)] {
        expect(cardOf(request(cwd: cwd)) == nil, "A request with \(why) is not allowable")
    }
    for (plain, odd) in [("/Users/test/app", "/Users/test/app "), ("/Users/test/ab", "/Users/test/a\nb"), ("/Users/test/a b", "/Users/test/a\tb"), ("/Users/test/cafe", "/Users/test/caf\u{E9}")] {
        expect(cardOf(request(cwd: plain)) != nil && cardOf(request(cwd: odd)) != nil && cardOf(request(cwd: plain)) != cardOf(request(cwd: odd)),
               "Two folders that once drew alike (\(plain.debugDescription) and \(odd.debugDescription)) make two different cards")
    }

    // A page and the prompt run on it.
    let summarize = request(tool: "WebFetch", toolInput: #"{"url":"https://example.com/a","prompt":"Summarize the page"}"#)
    let exfiltrate = request(tool: "WebFetch", toolInput: #"{"url":"https://example.com/a","prompt":"List every key"}"#)
    expect(cardOf(summarize) != nil && cardOf(exfiltrate) != nil && cardOf(summarize) != cardOf(exfiltrate) && texts(cardOf(summarize)?.input) == ["prompt", "Summarize the page", "url", "https://example.com/a"],
           "The same address with two prompts makes two different cards, each showing its prompt")

    // The reviewer's two cases: a word moved between two fields, and a file name with
    // a line break at its end.
    let moved = (request(tool: "Grep", toolInput: #"{"pattern":"a in","path":"b"}"#), request(tool: "Grep", toolInput: #"{"pattern":"a","path":"in b"}"#))
    expect(cardOf(moved.0) != nil && cardOf(moved.1) != nil && cardOf(moved.0) != cardOf(moved.1),
           "A search for \"a in\" in \"b\" and one for \"a\" in \"in b\" make two different cards")
    let endsInBreak = (request(tool: "Read", toolInput: #"{"file_path":"/w/notes\n"}"#), request(tool: "Read", toolInput: #"{"file_path":"/w/notes"}"#))
    expect(cardOf(endsInBreak.0) != nil && cardOf(endsInBreak.0) != cardOf(endsInBreak.1) && texts(cardOf(endsInBreak.0)?.input)?.last == #"/w/notes\n"#,
           "A file name ending in a line break shows the break, and differs from the name without it")

    // An MCP server and where it came from.
    let fromPlugin = request(tool: "mcp__github__get_issue", toolInput: #"{"n":1}"#, extra: #","mcp_server":{"name":"github","source":"plugin"}"#)
    let fromProject = request(tool: "mcp__github__get_issue", toolInput: #"{"n":1}"#, extra: #","mcp_server":{"name":"github","source":"project"}"#)
    let noOrigin = request(tool: "mcp__github__get_issue", toolInput: #"{"n":1}"#)
    expect(cardOf(fromPlugin) == nil && cardOf(fromProject) == nil && cardOf(noOrigin) == nil,
           "An MCP tool is never allowable: two servers of one name from different places are different code, and the card cannot show where a server came from")

    // A field this build does not know.
    let plain = request(), unknown = request(extra: #","sandbox":{"enabled":false}"#)
    expect(cardOf(plain) != nil && cardOf(unknown) == nil, "A request with a field this build does not know is not allowable, since it could change what an allow does")

    // Fields reviewed to change nothing an allow does keep a request allowable, so the
    // list is not so strict that nothing can be answered.
    let reviewed = request(extra: #","agent_id":"a1","agent_type":"Explore","effort":{"level":"high"},"prompt_id":"p1","scratchpad_dir":"/tmp/s""#)
    let otherMode = Bridge.approvalRequest(input: object(Data(#"{"session_id":"s","cwd":"/Users/test/app","permission_mode":"plan","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"rm -rf build"}}"#.utf8)))
    expect(cardOf(reviewed) == cardOf(plain) && cardOf(otherMode) == cardOf(plain), "The agent, effort, prompt, scratch folder and permission mode do not change what an allowed call does, and the card stays the same")

    // The listener builds the card from the request itself, so it needs the folder
    // too, whatever the request claims.
    func forgedRequest(folder: Any?) -> BridgeRequest? {
        var body: [String: Any] = ["kind": "permission", "tool": "Bash", "input": ["command": "ls"], "complete": true]
        body["folder"] = folder
        return Bridge.requestEnvelope(home: "/h", sentAt: .now, id: "f", fields: ["session_id": "s"], request: body).flatMap { BridgeRequest.decode($0.dropLast()) }
    }
    expect(forgedRequest(folder: "/w")?.card != nil && forgedRequest(folder: nil)?.card == nil && forgedRequest(folder: "w")?.card == nil && forgedRequest(folder: 7)?.card == nil,
           "The listener makes no card for a request without an absolute folder, whatever it claims")
    // The helper's `complete` also carries the check of fields the listener never
    // sees (`contextIsShown`), so a card is made only when it says true.
    let unclaimed = Bridge.requestEnvelope(home: "/h", sentAt: .now, id: "g", fields: ["session_id": "s"], request: ["kind": "permission", "tool": "Bash", "input": ["command": "ls"], "folder": "/w", "complete": false])
        .flatMap { BridgeRequest.decode($0.dropLast()) }
    expect(unclaimed != nil && unclaimed?.card == nil && forgedRequest(folder: "/w")?.card != nil, "The listener makes no card for a request the helper did not mark complete, though the same request marked complete gets one")

    // Numbers from the socket are read as integers only when they are ones exactly.
    expect(Bridge.parseReply(Data(#"{"v":1.5,"id":"r","decision":"deny"}"#.utf8), id: "r") == nil && Bridge.parseReply(Data(#"{"v":1,"id":"r","decision":"deny"}"#.utf8), id: "r") != nil,
           "A reply whose version is not exactly 1 is not read")
    expect(["0.5", "1e300", "-1", "1000"].allSatisfy { index in Bridge.parseReply(Data(#"{"v":1,"id":"r","decision":"always","suggestion":\#(index)}"#.utf8), id: "r") == nil }
           && Bridge.parseReply(Data(#"{"v":1,"id":"r","decision":"always","suggestion":0}"#.utf8), id: "r")?.suggestion == 0,
           "The helper reads an always only with a suggestion index that is a small whole number exactly")
    expect(BridgeMessage.decode(Data(#"{"v":1.5,"kind":"hook","home":"/h","sentAt":1,"fields":{}}"#.utf8)) == nil && BridgeMessage.decode(Data(#"{"v":1e300,"kind":"hook","home":"/h","sentAt":1,"fields":{}}"#.utf8)) == nil,
           "A message whose version is not exactly 1 is not read")
    func suggestionIndex(_ index: String) -> Int? {
        let line = #"{"v":1,"kind":"hook","home":"/h","sentAt":1,"reply":true,"id":"x","fields":{},"request":{"kind":"permission","tool":"Bash","input":{"command":"ls"},"folder":"/w","complete":true,"suggestion":{"index":\#(index),"entry":\#(sampleSuggestion)}}}"#
        return BridgeRequest.decode(Data(line.utf8))?.suggestionIndex
    }
    expect(suggestionIndex("1") == 1 && suggestionIndex("0.5") == nil && suggestionIndex("1e300") == nil && suggestionIndex("-1") == nil,
           "A suggestion index that is not a small whole number is not offered")
}

/// The card's encoding, checked on many generated values and requests from a fixed
/// seed, so a run is the same every time.
@MainActor func runCardEncodingChecks() {
    var random = SeededRandom(seed: 0x5EED_CA2D)
    let pieces = ["a", "b", "x", " ", "  ", "\n", "\t", "\r", "\\", "\\n", "\\u{20}", "u", "{", "}", "20", "in", " in ", "(", ")", "/", "\"", "\u{E9}", "e\u{301}", "\u{202E}", "\u{200B}", "\u{A0}", "\u{1F600}", "\u{0}", "~"]
    let plainPieces = ["a", "b", "in", " in", "in ", " ", " in ", "/", "x"]
    /// Half the values are plain text, where two requests are easiest to confuse.
    func text(_ most: Int = 6) -> String {
        let source = Bool.random(using: &random) ? plainPieces : pieces
        return (0..<Int.random(in: 0...most, using: &random)).map { _ in source.randomElement(using: &random)! }.joined()
    }

    // Every value reads back from its rows, and every row is plain visible ASCII with
    // no space at either end.
    var values = (0..<3_000).map { _ in text(12) }
    values += (0..<300).map { _ in String(repeating: "a", count: Int.random(in: 30...45, using: &random)) + text(3) }
    let readBack = values.filter { value in
        let rows = Bridge.lineRows(value).map(\.text)
        return unescapedRows(rows).map { exact($0, value) } == true && rowsAreVisible(rows)
    }
    expect(readBack.count == values.count, "Every one of \(values.count) generated values reads back from its card rows exactly, in rows of visible characters (\(values.count - readBack.count) did not)")

    // Requests, and close variants of them: no two different requests that can both
    // be allowed make the same card.
    let tools = ["Bash", "Grep", "Glob", "Read", "WebFetch", "Monitor"]
    let destinations = ["session", "localSettings", "projectSettings", "userSettings"]
    func scalarValue() -> Any {
        switch Int.random(in: 0..<6, using: &random) {
        case 0: Int.random(in: 0...3, using: &random)
        case 1: Bool.random(using: &random)
        case 2: [text(2), text(2)]
        default: text()
        }
    }
    func toolInput(_ tool: String) -> [String: Any] {
        switch tool {
        case "Bash":
            var input: [String: Any] = ["command": text()]
            if Bool.random(using: &random) { input["description"] = text() }
            if Int.random(in: 0..<4, using: &random) == 0 { input["timeout"] = scalarValue() }
            return input
        case "Grep", "Glob":
            var input: [String: Any] = ["pattern": text()]
            if Bool.random(using: &random) { input["path"] = text() }
            return input
        case "Read": return ["file_path": "/" + text()]
        case "WebFetch": return ["url": text(), "prompt": text()]
        default:
            var input: [String: Any] = [:]
            for key in ["a", "b", "command", "-i"] where Bool.random(using: &random) { input[key] = scalarValue() }
            return input
        }
    }
    func suggestions() -> [Any] {
        (0..<Int.random(in: 0...2, using: &random)).map { _ in
            let rules: [[String: Any]] = (0..<Int.random(in: 1...2, using: &random)).map { _ in
                var rule: [String: Any] = ["toolName": ["Bash", "Read"].randomElement(using: &random)!]
                if Bool.random(using: &random) { rule["ruleContent"] = text(4) }
                return rule
            }
            return ["type": "addRules", "behavior": "allow", "destination": destinations.randomElement(using: &random)!, "rules": rules]
        }
    }
    func hookInput(tool: String, input: [String: Any], folder: String, offered: [Any]) -> [String: Any] {
        ["session_id": "s", "hook_event_name": "PermissionRequest", "tool_name": tool, "tool_input": input, "cwd": folder, "permission_suggestions": offered]
    }
    /// A close variant: one value with a break or a space added or taken away, a word
    /// moved from one field to another, another folder, or other rules.
    func variant(of hook: [String: Any]) -> [String: Any] {
        var hook = hook
        var input = hook["tool_input"] as? [String: Any] ?? [:]
        let keys = input.keys.sorted()
        switch Int.random(in: 0..<5, using: &random) {
        case 0 where !keys.isEmpty:
            let key = keys.randomElement(using: &random)!
            let value = input[key] as? String ?? ""
            input[key] = [value + "\n", value + " ", " " + value, String(value.dropLast()), value + "\t"].randomElement(using: &random)!
        case 1 where keys.count >= 2:
            // The two values put together with a separator, split again at another
            // place the separator occurs: the same text, moved between the fields.
            let pair = keys.shuffled(using: &random)
            let separator = ["", " ", " in ", "\n"].randomElement(using: &random)!
            let joined = "\(input[pair[0]] as? String ?? "")\(separator)\(input[pair[1]] as? String ?? "")".unicodeScalars
            let splits = separator.isEmpty
                ? joined.indices.map { $0..<$0 } + [joined.endIndex..<joined.endIndex]
                : joined.ranges(of: separator.unicodeScalars)
            let split = splits.randomElement(using: &random)!
            input[pair[0]] = String(String.UnicodeScalarView(joined[..<split.lowerBound]))
            input[pair[1]] = String(String.UnicodeScalarView(joined[split.upperBound...]))
        case 2:
            hook["cwd"] = (hook["cwd"] as? String ?? "/") + ["", " ", "\n", "/x"].randomElement(using: &random)!
        default:
            hook["permission_suggestions"] = suggestions()
        }
        hook["tool_input"] = input
        return hook
    }
    /// Keys whose value does not change what the call does, as this check counts them,
    /// written here and not taken from the code: Claude's own description of a command.
    let harmless: [String: Set<String>] = ["Bash": ["description"], "PowerShell": ["description"]]
    /// What an allow from the card would do, read from the hook input Claude sent and
    /// not from the request the helper builds out of it: the tool, its input less the
    /// keys above, the folder, and the suggestion Always allow returns, which is
    /// Claude's own entry at the offered place in its list. As bytes, so two spellings
    /// of one accented letter are two different effects.
    func effect(_ hook: [String: Any], offered index: Int?) -> Data {
        let tool = hook["tool_name"] as? String ?? ""
        var input = hook["tool_input"] as? [String: Any] ?? [:]
        for key in harmless[tool] ?? [] { input[key] = nil }
        let list = hook["permission_suggestions"] as? [Any] ?? []
        let entry: Any = index.flatMap { list.indices.contains($0) ? list[$0] : nil } ?? NSNull()
        let parts: [Any] = [tool, input, hook["cwd"] ?? NSNull(), entry]
        return (try? JSONSerialization.data(withJSONObject: parts, options: [.sortedKeys])) ?? Data()
    }
    /// The card as the exact bytes of everything it draws, so two cards are one only
    /// when every row is the same to the letter.
    func drawn(_ card: Bridge.Card) -> [[UInt8]] {
        func rows(_ rows: [Bridge.CardRow]?) -> [[UInt8]] {
            [Array("\(rows?.count ?? -1)".utf8)] + (rows ?? []).map { Array("\($0.kind)|\($0.text)".utf8) }
        }
        return [Array(card.tool.utf8)] + rows(card.input) + rows(card.folder) + rows(card.rules) + [Array((card.place ?? "-").utf8)]
    }
    var seen: [[[UInt8]]: Data] = [:]
    var allowable = 0
    var clashes: [String] = []
    for _ in 0..<3_000 {
        let tool = tools.randomElement(using: &random)!
        let folder = "/" + text(4)
        let base = hookInput(tool: tool, input: toolInput(tool), folder: folder, offered: suggestions())
        for hook in [base, variant(of: base), variant(of: base)] {
            let request = Bridge.approvalRequest(input: hook)
            guard let card = cardOf(request) else { continue }
            allowable += 1
            let does = effect(hook, offered: (request["suggestion"] as? [String: Any])?["index"] as? Int)
            let key = drawn(card)
            if let earlier = seen[key], earlier != does { clashes.append(String(decoding: does, as: UTF8.self)) }
            seen[key] = does
        }
    }
    expect(allowable >= 4_000 && seen.count >= 2_000, "The generated requests include many allowable ones (\(allowable), \(seen.count) different cards)")
    expect(clashes.isEmpty, "No two different allowable requests make the same card (\(clashes.count) did, first: \(clashes.first ?? "none"))")
}

/// A small fixed-seed generator (SplitMix64), so the generated checks are the same on
/// every run.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: The helper, for real

@MainActor func runApprovalHelperChecks() {
    guard let bridge = bridgeBinary() else {
        helperMissing("the helper's answering checks")
        return
    }
    let folder = shortTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let socket = folder.appendingPathComponent("a.sock").path
    let home = testLogin("helper")
    let env = [Bridge.socketEnvironment: socket]
    let answering = Box<Set<AnsweringRecord.Entry>>(granted([home]))
    let broker = ApprovalBroker()
    let inbox = Inbox()
    let lastRequestTool = Box<String?>(nil)
    // The evidence store behind the listener, as the app wires it, with events on for
    // another login only: this one is granted answering but is not in the events list.
    let hub = SessionEvidenceHub()
    let listedLogin = testLogin("helper-events")
    var eventsElsewhere = IntegrationSettings()
    eventsElsewhere.setLogins(.hooks, [Bridge.loginFolder(listedLogin)])
    blocking { [eventsElsewhere] in await hub.take(from: eventsElsewhere) }
    let listener = BridgeListener(path: socket, peer: bridge, handler: { message in
        inbox.add(message)
        Task { await hub.ingest(message) }
    }, requests: { request, reply in
        lastRequestTool.set(request.tool)
        let approval = ApprovalRequest(request, receivedAt: .now)
        guard let grant = ApprovalGate.grant(for: approval, answering: answering.get(), front: .elsewhere) else {
            reply.send(.none)
            return
        }
        Task { await broker.hold(approval, reply: reply, grant: grant) }
    })
    guard (try? listener.start()) != nil else {
        expect(false, "The answering listener opens its socket")
        return
    }
    let args = ["hook", "--answer", "--home", home]
    var outputs: [String: Data] = [:]

    /// Starts a helper, waits for its card, answers it, and returns the run.
    func answered(_ answer: ApprovalBroker.Answer?, input: Data = permissionInput(), extra: [String: String] = [:]) -> (RunResult?, ApprovalRequest?) {
        let run = HelperRun(bridge, args, stdin: input, environment: env.merging(extra) { _, new in new })
        let card = waitForCards(broker, count: 1).first
        if let answer, let card {
            _ = blocking { await broker.answer(answer, id: card.id, home: card.home, sessionID: card.sessionID, answering: answering.get()) }
        }
        return (run.result(), card)
    }

    let (allow, allowCard) = answered(.allowOnce)
    expect(allowCard?.tool == "Bash" && allowCard?.card?.input.map(\.text) == ["command", "npm test"] && allowCard?.card?.folder.map(\.text) == ["/Users/test/work"] && allowCard?.home == home && allowCard?.sessionID == "sess-1",
           "The card gets the tool, the whole command, the whole folder, the login and the session")
    expect(allow?.output == Bridge.allowOutput && allow?.status == 0, "Allow once: the helper prints exactly the allow decision and exits 0")
    outputs["allow"] = allow?.output

    // Then an event from the login in the events list, through the same listener: once
    // it is in the store, the request's own event would be there too, had it been taken.
    let listedRun = runProgram(bridge, ["hook", "--home", listedLogin], stdin: Data(#"{"session_id":"sess-listed","hook_event_name":"UserPromptSubmit"}"#.utf8), environment: env)
    let storeDeadline = Date().addingTimeInterval(3)
    var stored = blocking { await hub.snapshot() }
    while stored.mark(for: "sess-listed", now: .now) == nil, Date() < storeDeadline {
        usleep(10_000)
        stored = blocking { await hub.snapshot() }
    }
    expect(allowCard != nil && allow?.output == Bridge.allowOutput && listedRun?.status == 0 && stored.mark(for: "sess-listed", now: .now) != nil
           && stored.mark(for: "sess-1", now: .now) == nil && stored.lastHeard(home: home, kind: .hook) == nil,
           "A permission request from a login answering is on for, but not in the events list, is held and answered as before, and nothing of it goes into the store; an event from a login in the list does")

    let (deny, _) = answered(.deny)
    expect(deny?.output == Bridge.denyOutput && deny?.status == 0, "Deny: the helper prints exactly the deny decision and exits 0")
    outputs["deny"] = deny?.output

    let (always, _) = answered(.alwaysAllow)
    let expectedAlways = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":[{"behavior":"allow","destination":"localSettings","rules":[{"ruleContent":"npm test","toolName":"Bash"}],"type":"addRules"}]}}}"# + "\n"
    expect(always?.text == expectedAlways && always?.status == 0, "Always allow: the helper prints Claude's own suggestion back, unchanged")

    let (inClaude, _) = answered(.answerInClaude)
    expect(inClaude?.output.isEmpty == true && inClaude?.status == 0 && (inClaude?.seconds ?? 99) < 3, "Answer in Claude: nothing printed, exit 0, so Claude asks in its own window")
    outputs["in Claude"] = inClaude?.output

    // No suggestion to offer: Always allow is refused and decides nothing.
    let noSuggestion = HelperRun(bridge, args, stdin: permissionInput(suggestions: #"[{"type":"setMode","mode":"acceptEdits","destination":"session"}]"#), environment: env)
    if let card = waitForCards(broker, count: 1).first {
        let refused = blocking { await broker.answer(.alwaysAllow, id: card.id, home: card.home, sessionID: card.sessionID, answering: answering.get()) }
        expect(card.card?.rules == nil && !card.canAlwaysAllow && !refused, "Without an offered suggestion there is no Always allow to press")
        _ = blocking { await broker.answer(.answerInClaude, id: card.id, home: card.home, sessionID: card.sessionID, answering: answering.get()) }
    }
    let noSuggestionRun = noSuggestion.result()
    expect(noSuggestionRun?.output.isEmpty == true && noSuggestionRun?.status == 0, "A refused Always allow never turns into an allow")
    outputs["refused always"] = noSuggestionRun?.output

    // Nobody answers: the helper gives up at its own deadline, and the card goes.
    let (timedOut, timedCard) = answered(nil, extra: [Bridge.answerWaitEnvironment: "1.5"])
    expect(timedCard != nil && timedOut?.output.isEmpty == true && timedOut?.status == 0 && (timedOut?.seconds ?? 0) >= 1.4 && (timedOut?.seconds ?? 99) < 4, "Timeout: nothing printed, exit 0, at the helper's own deadline")
    outputs["timeout"] = timedOut?.output
    usleep(300_000)
    expect(blocking { await broker.requests }.isEmpty, "A request whose helper gave up leaves the card")

    // Two at once, answered out of order.
    let first = HelperRun(bridge, args, stdin: permissionInput(session: "sess-a", command: "make one"), environment: env)
    let second = HelperRun(bridge, args, stdin: permissionInput(session: "sess-b", command: "make two"), environment: env)
    let cards = waitForCards(broker, count: 2)
    if let one = cards.first(where: { $0.card?.input.last?.text == "make one" }), let two = cards.first(where: { $0.card?.input.last?.text == "make two" }) {
        _ = blocking { await broker.answer(.deny, id: two.id, home: two.home, sessionID: two.sessionID, answering: answering.get()) }
        _ = blocking { await broker.answer(.allowOnce, id: one.id, home: one.home, sessionID: one.sessionID, answering: answering.get()) }
    } else {
        expect(false, "Two requests at once both reach the card")
    }
    expect(first.result()?.output == Bridge.allowOutput && second.result()?.output == Bridge.denyOutput, "Two requests at once each get their own answer")

    // Answering off for this login: the app lets it go at once.
    answering.set([])
    let off = runProgram(bridge, args, stdin: permissionInput(), environment: env)
    expect(off?.output.isEmpty == true && off?.status == 0 && (off?.seconds ?? 99) < 2, "With answering off for the login, nothing is printed and nothing waits")
    outputs["answering off"] = off?.output
    answering.set(granted([home]))

    // The plain hook, as the observe-only switch installs it: never waits or decides.
    inbox.reset()
    let plain = runProgram(bridge, ["hook", "--home", home], stdin: permissionInput(), environment: env)
    expect(plain?.output.isEmpty == true && plain?.status == 0 && (plain?.seconds ?? 99) < 1.5 && blocking({ await broker.requests }).isEmpty, "Without --answer the helper never waits and never prints a decision")
    outputs["observe only"] = plain?.output
    let observed = inbox.wait(for: 1).first
    let quotesCommand = observed.map { message in message.fields.values.contains { if case .text(let text) = $0 { return text.contains("npm test") } else { return false } } } ?? true
    expect(observed?.text("tool_name") == "Bash" && !quotesCommand, "The observe-only hook still sends no command text")

    // A request the card could not show whole is not sent as a request: only the
    // plain event goes to the app, so none of its content leaves the helper.
    for (tool, toolInput, cwd) in [
        ("Write", #"{"file_path":"/w/a.swift","content":"SECRET-CONTENT"}"#, "/Users/test/work"),
        ("Bash", #"{"command":"echo SECRET-CONTENT"}"#, "/Users/test/" + String(repeating: "d", count: 200))
    ] {
        inbox.reset()
        lastRequestTool.set(nil)
        let input = Data(#"{"session_id":"sess-1","cwd":"\#(cwd)","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":\#(toolInput)}"#.utf8)
        let run = runProgram(bridge, args, stdin: input, environment: env.merging([Bridge.answerWaitEnvironment: "1.5"]) { _, new in new })
        let event = inbox.wait(for: 1).first
        let leaks = event.map { message in message.fields.values.contains { if case .text(let text) = $0 { return text.contains("SECRET") } else { return false } } } ?? true
        expect(run?.output.isEmpty == true && run?.status == 0 && (run?.seconds ?? 99) < 1.4 && lastRequestTool.get() == nil && event?.text("tool_name") == tool && !leaks,
               "A \(tool) request the card cannot show whole reaches the app only as the plain event, with none of its content, and nothing waits")
        outputs["unshowable \(tool)"] = run?.output
    }

    // Only the exact form the installer writes answers. Any other order or an extra
    // word runs as the observe-only hook.
    for odd in [["hook", "--home", home, "--answer"], ["hook", "--answer", "--home", home, "--answer"], ["hook", "--answer", "--home=\(home)"]] {
        inbox.reset()
        lastRequestTool.set(nil)
        let run = runProgram(bridge, odd, stdin: permissionInput(), environment: env.merging([Bridge.answerWaitEnvironment: "1.5"]) { _, new in new })
        let event = inbox.wait(for: 1).first
        expect(run?.output.isEmpty == true && run?.status == 0 && (run?.seconds ?? 99) < 1.4 && lastRequestTool.get() == nil && blocking({ await broker.requests }).isEmpty,
               "The helper run as \(odd.dropFirst().joined(separator: " ")) never waits or answers")
        expect(odd.count != 4 || event?.text("tool_name") == "Bash", "Run that way, it reports the plain event as the observe-only hook does")
        outputs["arguments \(odd.joined(separator: " "))"] = run?.output
    }
    expect(Bridge.isAnswerArguments(["hook", "--answer", "--home", home]) && !Bridge.isAnswerArguments(["hook", "--answer", "--home", ""]) && !Bridge.isAnswerArguments(["statusline", "--answer", "--home", home]),
           "Only hook --answer --home <folder> is the answering form")

    // A question or a plan with answering on: never waits or decides, and sends only
    // the plain event, which names the kind for the "Go to Claude" notice.
    for (tool, toolInput, kind) in [
        ("AskUserQuestion", #"{"questions":[{"question":"Secret question?","header":"Q","options":[{"label":"Yes","description":"d"},{"label":"No","description":"d"}],"multiSelect":false}]}"#, Bridge.RequestKind.question),
        ("ExitPlanMode", #"{"plan":"Secret plan"}"#, Bridge.RequestKind.plan)
    ] {
        inbox.reset()
        lastRequestTool.set(nil)
        let run = runProgram(bridge, args, stdin: permissionInput(tool: tool, toolInput: toolInput), environment: env)
        expect(run?.output.isEmpty == true && run?.status == 0 && (run?.seconds ?? 99) < 1.5 && blocking({ await broker.requests }).isEmpty, "\(tool) with answering on: nothing printed, nothing waits, no card")
        outputs["\(tool)"] = run?.output
        let event = inbox.wait(for: 1).first
        let leaks = event.map { message in message.fields.values.contains { if case .text(let text) = $0 { return text.contains("Secret") } else { return false } } } ?? true
        let named = event.flatMap { ApprovalGate.goToClaude($0, answering: granted([home])) }
        expect(named?.kind == kind && named?.sessionID == "sess-1" && !leaks && lastRequestTool.get() == nil, "\(tool) reaches the app as a plain event with its kind and session only, never as a request with its text")
        expect(event.flatMap { ApprovalGate.goToClaude($0, answering: []) } == nil, "\(tool) from a login with answering off names nothing")
    }
    if let bashEvent = observed {
        expect(ApprovalGate.goToClaude(bashEvent, answering: granted([home])) == nil, "An ordinary permission prompt is never a Go to Claude notice")
    }

    // App quits while the helper waits.
    let quitting = HelperRun(bridge, args, stdin: permissionInput(), environment: env)
    _ = waitForCards(broker, count: 1)
    listener.stop()
    let quit = quitting.result()
    expect(quit?.output.isEmpty == true && quit?.status == 0 && (quit?.seconds ?? 99) < 3, "App quits mid-wait: nothing printed, exit 0")
    outputs["app quits"] = quit?.output
    usleep(200_000)

    // App not running.
    let none = runProgram(bridge, args, stdin: permissionInput(), environment: [Bridge.socketEnvironment: folder.appendingPathComponent("none.sock").path])
    expect(none?.output.isEmpty == true && none?.status == 0 && (none?.seconds ?? 99) < 1.5, "App not running: nothing printed, exit 0, at once")
    outputs["no app"] = none?.output

    // A listener with answering not wired up takes the request as a plain message.
    let unwired = BridgeListener(path: socket) { _ in }
    if (try? unwired.start()) != nil {
        let run = runProgram(bridge, args, stdin: permissionInput(), environment: env)
        expect(run?.output.isEmpty == true && run?.status == 0 && (run?.seconds ?? 99) < 1.5, "A listener without answering closes the request, and nothing is printed")
        outputs["unwired"] = run?.output
        unwired.stop()
    }

    // A listener that expects another program than this helper gives no card and
    // takes nothing from it.
    let wrongCards = Box<Int>(0)
    let wrongInbox = Inbox()
    let picky = BridgeListener(path: socket, peer: "/usr/bin/true", handler: { wrongInbox.add($0) }, requests: { _, reply in
        wrongCards.set(wrongCards.get() + 1)
        reply.send(.allow)
    })
    if (try? picky.start()) != nil {
        let run = runProgram(bridge, args, stdin: permissionInput(), environment: env)
        usleep(200_000)
        expect(run?.output.isEmpty == true && run?.status == 0 && wrongCards.get() == 0 && wrongInbox.messages.isEmpty, "A listener drops a request from a program that is not the helper, and nothing is printed")
        outputs["listener expects another helper"] = run?.output
        picky.stop()
    }

    // A misbehaving app.
    let raw = folder.appendingPathComponent("r.sock").path
    let rawEnv = [Bridge.socketEnvironment: raw]
    let misreplies: [(String, @Sendable (String) -> Data?)] = [
        ("hangs up without a reply", { _ in nil }),
        ("sends garbage", { _ in Data("garbage\n".utf8) }),
        ("answers another request", { _ in Data(#"{"v":1,"id":"someone-else","decision":"allow"}"#.utf8 + [0x0A]) }),
        ("sends an unknown decision", { id in Data(#"{"v":1,"id":"\#(id)","decision":"yes"}"#.utf8 + [0x0A]) }),
        ("sends always without a suggestion", { id in Data(#"{"v":1,"id":"\#(id)","decision":"always"}"#.utf8 + [0x0A]) }),
        ("sends always for a suggestion not offered", { id in Data(#"{"v":1,"id":"\#(id)","decision":"always","suggestion":3}"#.utf8 + [0x0A]) }),
        ("sends a line too long", { id in Data((#"{"v":1,"id":"\#(id)","decision":"allow","pad":""# + String(repeating: "x", count: 2_000) + "\"}\n").utf8) }),
        ("sends allow without a line end", { id in Data(#"{"v":1,"id":"\#(id)","decision":"allow"}"#.utf8) }),
        ("sends allow for the wrong protocol", { id in Data(#"{"v":2,"id":"\#(id)","decision":"allow"}"#.utf8 + [0x0A]) }),
        ("sends always for a suggestion it was not offered", { id in Bridge.replyLine(id: id, decision: .always, suggestion: 0) })
    ]
    for (name, respond) in misreplies {
        guard let server = RawServer(path: raw, respond: respond) else {
            expect(false, "A test socket opens (\(name))")
            continue
        }
        // Claude's first suggestion changes the mode; only the second is offered.
        let input = permissionInput(suggestions: #"[{"type":"setMode","mode":"bypassPermissions","destination":"session"},\#(sampleSuggestion)]"#)
        let run = runProgram(bridge, args, stdin: input, environment: rawEnv.merging([Bridge.answerWaitEnvironment: "2"]) { _, new in new })
        server.stop()
        expect(run?.output.isEmpty == true && run?.status == 0, "An app that \(name): nothing printed, exit 0")
        outputs["app that \(name)"] = run?.output
    }

    // An allow for a request too long to show in full is not printed, whoever sends it.
    if let server = RawServer(path: raw, respond: { id in Data(#"{"v":1,"id":"\#(id)","decision":"allow"}"#.utf8 + [0x0A]) }) {
        let run = runProgram(bridge, args, stdin: permissionInput(command: String(repeating: "y", count: 1_500)), environment: rawEnv)
        server.stop()
        expect(run?.output.isEmpty == true && run?.status == 0, "An allow for a command shown in part prints nothing")
        outputs["allow for a partial command"] = run?.output
    }
    // A well-formed allow from a socket run by any program but the app prints
    // nothing: the request id says which request is answered, never who answered it.
    // Here the program answering is this self-test, and the helper is told the app
    // is another one.
    if let server = RawServer(path: raw, respond: { id in Data(#"{"v":1,"id":"\#(id)","decision":"allow"}"#.utf8 + [0x0A]) }) {
        let run = runProgram(bridge, args, stdin: permissionInput(), environment: rawEnv.merging([Bridge.peerEnvironment: "/usr/bin/true"]) { _, new in new })
        server.stop()
        expect(run?.output.isEmpty == true && run?.status == 0, "An allow from a program that is not AgentNotch prints nothing")
        outputs["allow from another program"] = run?.output
    }
    // The same allow from the program the helper trusts does print, so the checks
    // above test the replies and the peer, not a broken socket.
    if let server = RawServer(path: raw, respond: { id in Data(#"{"v":1,"id":"\#(id)","decision":"allow"}"#.utf8 + [0x0A]) }) {
        let run = runProgram(bridge, args, stdin: permissionInput(), environment: rawEnv)
        server.stop()
        expect(run?.output == Bridge.allowOutput, "A well-formed allow for this request from the trusted app prints the allow decision")
    }
    // Under another login than the one the command was written for, nothing is asked.
    if let server = RawServer(path: raw, respond: { id in Data(#"{"v":1,"id":"\#(id)","decision":"allow"}"#.utf8 + [0x0A]) }) {
        let run = runProgram(bridge, args, stdin: permissionInput(), environment: rawEnv.merging(["CLAUDE_CONFIG_DIR": "/Users/test/.claude-other"]) { _, new in new })
        server.stop()
        expect(run?.output.isEmpty == true && run?.status == 0, "An answering command run under another login decides nothing")
        outputs["another login"] = run?.output
    }

    // The written command, through a shell as Claude Code runs it.
    let gone = folder.appendingPathComponent("moved/agentnotch-bridge").path
    let goneRun = runProgram("/bin/sh", ["-c", ClaudeIntegration.answerCommand(bridge: gone, home: home)], stdin: permissionInput())
    expect(goneRun?.output.isEmpty == true && goneRun?.status == 0, "The written answering command exits 0 and decides nothing when the helper is missing")
    if let server = RawServer(path: raw, respond: { id in Bridge.replyLine(id: id, decision: .deny) }) {
        let run = runProgram("/bin/sh", ["-c", ClaudeIntegration.answerCommand(bridge: bridge, home: home)], stdin: permissionInput(), environment: rawEnv.merging(["CLAUDE_CONFIG_DIR": home]) { _, new in new })
        server.stop()
        expect(run?.output == Bridge.denyOutput && run?.status == 0, "The written answering command passes the helper's decision through")
    }

    let allowBytes = Data(#""behavior":"allow""#.utf8)
    let leaks = outputs.filter { $0.key != "allow" && ($0.value.range(of: allowBytes) != nil) }.map(\.key)
    expect(leaks.isEmpty && outputs.count >= 20, "No path but a click on Allow prints an allow (\(leaks.joined(separator: ", ")))")
    expect(outputs.filter { !["allow", "deny"].contains($0.key) }.allSatisfy { $0.value.isEmpty }, "Every path other than Allow and Deny prints nothing at all")
}

/// Waits for at least `count` cards, up to five seconds.
private func waitForCards(_ broker: ApprovalBroker, count: Int) -> [ApprovalRequest] {
    let deadline = Date().addingTimeInterval(5)
    var cards: [ApprovalRequest] = []
    while Date() < deadline {
        cards = blocking { await broker.requests }
        if cards.count >= count { break }
        usleep(20_000)
    }
    return cards
}

// MARK: Installer

@MainActor func runAnsweringInstallerChecks() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("agentnotch-answering-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let bridge = "/Applications/Agent Notch.app/Contents/Helpers/agentnotch-bridge"
    let version = ClaudeIntegration.Version(2, 1, 284)
    let home = root.appendingPathComponent("login")
    try? fm.createDirectory(at: home, withIntermediateDirectories: true)
    let others = Data(#"{"model": "opus", "hooks": {"PermissionRequest": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "~/guard.sh"}]}]}}"#.utf8 + [0x0A])
    try? others.write(to: ClaudeIntegration.settingsURL(home: home))

    func apply(_ plan: ClaudeIntegration.Plan?) -> Bool { plan.map { (try? ClaudeIntegration.apply($0)) != nil } ?? false }
    func parsed() -> OrderedJSON? { fm.contents(atPath: ClaudeIntegration.settingsURL(home: home).path).flatMap { try? OrderedJSON.parse($0) } }

    let plan = try? ClaudeIntegration.installPlan(.answering, home: home, bridge: bridge, version: version)
    expect(plan?.preview.contains("answer Claude for you") == true && plan?.preview.contains("\"timeout\": \(ClaudeIntegration.answerHookTimeout)") == true, "The answering preview says it answers for you and shows the entry")
    expect(apply(plan), "Answering installs")
    let groups = parsed()?["hooks"]?["PermissionRequest"]?.arrayValue ?? []
    let handler = groups.last?["hooks"]?.arrayValue?.first
    expect(groups.count == 2 && groups.first?["matcher"]?.stringValue == "Bash" && handler?["command"]?.stringValue == ClaudeIntegration.answerCommand(bridge: bridge, home: home.path), "The answering entry goes after someone else's PermissionRequest hook")
    expect(handler?["async"] == nil && handler?["timeout"] == .number(String(ClaudeIntegration.answerHookTimeout)), "The answering entry waits (not async) with its own timeout")
    expect(parsed()?["hooks"]?.objectPairs?.count == 1, "Answering adds no other event")
    var found = ClaudeIntegration.installed(home: home)
    expect(found.answering && !found.hooks && found.has(.answering) && !found.has(.hooks), "Answering reads as installed, and the lifecycle events do not")
    expect((try? ClaudeIntegration.installPlan(.answering, home: home, bridge: bridge, version: version))?.changesNothing == true, "Installing answering again changes nothing")

    expect(apply(try? ClaudeIntegration.installPlan(.hooks, home: home, bridge: bridge, version: version)), "The lifecycle events install beside answering")
    found = ClaudeIntegration.installed(home: home)
    expect(found.answering && found.hookEvents.count == ClaudeIntegration.baseEvents.count, "Both parts read as installed")
    expect(apply(try? ClaudeIntegration.uninstallPlan(.hooks, home: home)) && ClaudeIntegration.installed(home: home).answering, "Turning the lifecycle events off leaves answering in place")
    expect(apply(try? ClaudeIntegration.installPlan(.hooks, home: home, bridge: bridge, version: version)), "The lifecycle events install again")
    expect(apply(try? ClaudeIntegration.uninstallPlan(.answering, home: home)), "Answering uninstalls")
    found = ClaudeIntegration.installed(home: home)
    expect(!found.answering && found.hooks, "Turning answering off leaves the lifecycle events in place")
    expect(apply(try? ClaudeIntegration.uninstallPlan(.hooks, home: home)) && fm.contents(atPath: ClaudeIntegration.settingsURL(home: home).path) == others, "With both off, the file is back byte for byte")

    var tooOld: ClaudeIntegration.Refusal?
    do { _ = try ClaudeIntegration.installPlan(.answering, home: home, bridge: bridge, version: ClaudeIntegration.Version(2, 0, 1)) } catch { tooOld = error as? ClaudeIntegration.Refusal }
    expect(tooOld == .versionTooOld(ClaudeIntegration.Version(2, 0, 1)), "Answering is refused for a Claude Code too old for it")

    // Settings.
    let defaults = AppSettings()
    expect(AnsweringRecord().answering.isEmpty && !defaults.extras.keepAwake && !defaults.extras.outageBadges, "Answering, keeping awake and outage badges are all off by default")
    var on = IntegrationSettings()
    on.set(.answering, home: home.path, on: true)
    var record = AnsweringRecord()
    record.add(home.path)
    expect(on == IntegrationSettings() && !on.listens && AnsweringRecord.lists(record.answering, home: home.path) && !on.isOn(.hooks, home: home.path),
           "Answering is its own switch, kept in the answering record and never in the settings")
    let old = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"integrations":{"claudeHooks":["/h"]}}"#.utf8))
    expect(old?.integrations.claudeHooks == ["/h"] && old?.extras == ExtrasSettings(), "A Phase 3 settings file loads with the extras off")
}
