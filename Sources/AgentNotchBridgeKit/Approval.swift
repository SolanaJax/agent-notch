import Darwin
import Foundation

/// Answering a Claude Code permission prompt from the notch: the request the helper
/// sends, the one line the app sends back, and the exact decision the helper prints.
///
/// Built so that failing open never means allowing:
/// - The helper waits for an answer only when its command says `--answer`, which only
///   the separate answering switch installs, and never past `answerWait`.
/// - It prints a decision only for a reply that names its own request id and one of
///   the decisions below. No reply, a hang-up, a late reply, a reply it cannot read or
///   one for another request all print nothing, so Claude Code asks in its own window.
/// - "Always allow" prints the suggestion Claude Code itself sent, unchanged, and only
///   the one the helper offered: the app sends back an index, never a rule.
/// - Allow is never printed for a request the card cannot show all of (`card`): a
///   file change, an MCP tool, a question or a plan, a request with a field this
///   build has not reviewed (`contextIsShown`), or one whose input, folder or rules do
///   not fit the card's fixed rows in the card's one encoding. That encoding draws
///   every character, so two requests that would do different things never make the
///   same card.
/// - A request that cannot be allowed is not sent to the app as a request at all,
///   only as the plain event the observe-only hook sends, so none of its content
///   leaves the helper.
/// - Nothing is sent to, and no answer taken from, a process that is not the app
///   (`isPeer`).
///
/// Request, helper to app, one line, write side left open while it waits:
///
///     {"v":1,"kind":"hook","home":"…","sentAt":…,"reply":true,"id":"<uuid>",
///      "fields":{…the observe allowlist…},
///      "request":{"kind":"permission","tool":"Bash","input":{"command":"npm test"},
///                 "folder":"/Users/me/app","complete":true,
///                 "suggestion":{"index":0,"entry":{…Claude's own suggestion…}}}}
///
/// The app builds the card from `request` with the same `card` function the helper
/// used, so both ends agree on what is shown. Reply, app to helper, one line:
/// `{"v":1,"id":"<uuid>","decision":"allow"}`, with `"suggestion":<index>` when the
/// decision is `always`.
extension Bridge {
    /// The longest the helper waits for the app, counted from when it started. Well
    /// under the hook's own limit, which the installer sets to twice this, so the
    /// helper always gives up first and Claude Code never has to cancel it. A minute
    /// is long enough to read a card and press a button; past it, Claude Code's own
    /// prompt is the better place to answer.
    public static let answerWait: TimeInterval = 60
    /// Lowers `answerWait`, for tests. It can never raise it, and it is read under the
    /// same rule as `socketEnvironment`: only by a debug helper outside any app bundle.
    public static let answerWaitEnvironment = "AGENTNOTCH_BRIDGE_ANSWER_WAIT"
    /// A reply is one short line; anything longer is not from the app.
    public static let maximumReplyBytes = 1_024

    /// The card draws everything in rows of at most this many characters in a
    /// fixed-width font, each row on its own line, never wrapped by the text system.
    /// The card is laid out so this many fit across with room to spare.
    public static let cardColumns = 40
    /// Rows the card has for the call's input: a label row for each key, and the
    /// rows of its value. Anything that needs more is not held: Claude asks for it.
    public static let cardInputRows = 8
    /// Rows for the folder the request runs in. A relative path in a command, or a
    /// search with no folder of its own, acts on this folder, so the same command in
    /// two folders is two different requests: the whole path is on the card, or the
    /// request is not allowable. Three rows hold any plain path of up to 120
    /// characters, which covers project folders and worktrees under them.
    public static let cardFolderRows = 3
    /// Rows for the rules "Always allow" adds, a line each.
    public static let cardRuleRows = 3
    /// The longest tool name the card's header shows whole: it is drawn first, in the
    /// fixed-width font, so this many fit beside the "1 of N" mark (about 211 of the
    /// 240 points left there).
    public static let cardToolColumns = 32

    /// Tools that change a file. What an allow approves is the change itself, which
    /// is far bigger than the card, so these are never allowable from the notch and
    /// are left to Claude Code's own prompt, where the whole change can be read.
    static let fileChangeTools: Set<String> = ["Edit", "MultiEdit", "Write", "NotebookEdit"]

    /// Whether a request for `tool` can be allowed from the card at all: its name is
    /// a plain name the header shows whole (`isName`), it does not change a file, and
    /// it is not an MCP tool. Two MCP servers of one name from different places are
    /// different code behind the same tool name, and the card does not show where a
    /// server came from. Checked by the helper, the listener and the broker alike.
    public static func isAllowableTool(_ tool: String) -> Bool {
        isName(tool, limit: cardToolColumns) && !fileChangeTools.contains(tool) && !tool.hasPrefix("mcp__")
    }

    /// Letters, digits, `_` and `-` only, at most `limit` of them. A tool name or an
    /// input key in this form needs no escaping and cannot run into what is drawn
    /// beside it: no space, no bracket, no backslash.
    static func isName(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.unicodeScalars.count <= limit
            && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    // MARK: The card

    /// Everything the card shows about what will happen, and nothing else. Made only
    /// by `card`, so a card always fits its rows and is in the one encoding.
    public struct Card: Sendable, Hashable {
        /// The tool's name, drawn first in the header (`isAllowableTool`).
        public let tool: String
        /// The call's input, one field per key: a label row with the key, then the
        /// rows of its value. Keys in a fixed order; `harmlessKeys` left out.
        public let input: [CardRow]
        /// The folder the call runs in.
        public let folder: [CardRow]
        /// The rules "Always allow" adds, a line each, and where they are saved, in
        /// words. Nil when Claude offered none the card can show.
        public let rules: [CardRow]?
        public let place: String?
    }

    /// One row as the card draws it.
    public struct CardRow: Sendable, Hashable {
        public enum Kind: Sendable, Hashable {
            /// A field's label: an input key, with the kind of value when it is not
            /// text, such as `timeout (number)`.
            case label
            /// The first row of a value.
            case line
            /// The same value going on: drawn with a mark in the gutter.
            case continued
        }

        public let kind: Kind
        public let text: String
    }

    /// One value as card rows, in the card's one encoding:
    /// - Plain visible ASCII (`!` to `~`) is drawn as it is, except `\`.
    /// - `\` is `\\`, a line break `\n`, a tab `\t`, a carriage return `\r`.
    /// - Every other character is `\u{` its hex code `}`: `é` is `\u{E9}`.
    /// - A space is a space, except where it could not be seen: first or last in the
    ///   value, or first or last in a row. There it is `\u{20}`.
    /// - `cardColumns` characters to a row; a row that is not the first goes on from
    ///   the one above (`continued`), so every row but the last is full.
    /// So every row is visible ASCII with no space at either end, the rows put
    /// together read back to exactly one value, and two values never draw alike.
    public static func lineRows(_ value: String) -> [CardRow] {
        let scalars = Array(value.unicodeScalars)
        var rows = [""]
        for (offset, scalar) in scalars.enumerated() {
            let column = rows[rows.count - 1].count % cardColumns
            let edge = column == 0 || column == cardColumns - 1 || offset == scalars.count - 1
            for character in escaped(scalar, atEdge: edge) {
                if rows[rows.count - 1].count == cardColumns { rows.append("") }
                rows[rows.count - 1].append(character)
            }
        }
        return rows.enumerated().map { CardRow(kind: $0.offset == 0 ? .line : .continued, text: $0.element) }
    }

    private static func escaped(_ scalar: Unicode.Scalar, atEdge: Bool) -> String {
        switch scalar.value {
        case 0x5C: #"\\"#
        case 0x0A: #"\n"#
        case 0x09: #"\t"#
        case 0x0D: #"\r"#
        case 0x20: atEdge ? #"\u{20}"# : " "
        case 0x21...0x7E: String(scalar)
        default: #"\u{"# + String(scalar.value, radix: 16, uppercase: true) + "}"
        }
    }

    /// The card for a request as the helper builds it (`approvalRequest`), or nil when
    /// any of it cannot be shown whole: the tool is not allowable, the input is not an
    /// object, a key is not a plain name, or the input, folder or rules need more rows
    /// than the card has. The folder must be an absolute path. The helper, the
    /// listener and the tests all build the card here and nowhere else.
    public static func card(_ request: [String: Any]) -> Card? {
        guard let tool = request["tool"] as? String, isAllowableTool(tool),
              let toolInput = request["input"] as? [String: Any],
              let input = inputRows(tool: tool, input: toolInput), input.count <= cardInputRows,
              let folder = request["folder"] as? String, folder.hasPrefix("/") else { return nil }
        let folderRows = lineRows(folder)
        guard folderRows.count <= cardFolderRows else { return nil }
        let suggestion = (request["suggestion"] as? [String: Any])?["entry"] as? [String: Any]
        let rules = suggestion.flatMap(ruleRows)
        return Card(tool: tool, input: input, folder: folderRows, rules: rules?.rows, place: rules?.place)
    }

    /// Per tool, the input keys reviewed to change nothing about what happens, which
    /// the card leaves out. Each with its reason:
    /// - Bash, PowerShell `description`: Claude's own label for the command, shown in
    ///   Claude's prompt, never run or passed to the shell.
    /// Every other key of every tool is on the card, each as its own field.
    static let harmlessKeys: [String: Set<String>] = [
        "Bash": ["description"],
        "PowerShell": ["description"]
    ]

    /// Every key of the input but the harmless ones, sorted, each as a label row and
    /// its value's rows. A text value is drawn as it is; any other value as compact
    /// JSON with sorted keys, its label saying what kind it is, so the text "5" and
    /// the number 5 never draw alike.
    private static func inputRows(tool: String, input: [String: Any]) -> [CardRow]? {
        let harmless = harmlessKeys[tool] ?? []
        var rows: [CardRow] = []
        for key in input.keys.sorted() where !harmless.contains(key) {
            guard isName(key, limit: cardColumns), let value = input[key] else { return nil }
            if let text = value as? String {
                rows.append(CardRow(kind: .label, text: key))
                rows += lineRows(text)
                continue
            }
            guard let json = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else { return nil }
            let label = "\(key) (\(kindName(value)))"
            guard label.count <= cardColumns else { return nil }
            rows.append(CardRow(kind: .label, text: label))
            rows += lineRows(String(decoding: json, as: UTF8.self))
        }
        return rows
    }

    private static func kindName(_ value: Any) -> String {
        switch value {
        case let number as NSNumber: CFGetTypeID(number) == CFBooleanGetTypeID() ? "true/false" : "number"
        case is [Any]: "list"
        case is [String: Any]: "object"
        default: "null"
        }
    }

    /// The rules one suggestion adds, as card rows, and where they are saved, or nil
    /// when "Always allow" may not return it. It must only add allow rules, at a
    /// destination the card can name, with every key in it, outer and inner, one the
    /// card shows: `type` and `behavior` (the only values allowed are what the button
    /// says, "add" and "allow"), `destination` (the words above the rules), `rules`,
    /// and in each rule `toolName` and `ruleContent`. A rule is `Tool(content)`, or
    /// `Tool` with no content, in the card's encoding, its own line; the tool is a
    /// plain name, so where the content starts cannot be mistaken.
    static func ruleRows(_ entry: [String: Any]) -> (rows: [CardRow], place: String)? {
        guard Set(entry.keys).isSubset(of: ["type", "behavior", "destination", "rules"]),
              entry["type"] as? String == "addRules", entry["behavior"] as? String == "allow",
              let place = (entry["destination"] as? String).flatMap(destinationWords),
              let rules = entry["rules"] as? [Any], !rules.isEmpty else { return nil }
        var rows: [CardRow] = []
        for rule in rules {
            guard let rule = rule as? [String: Any], Set(rule.keys).isSubset(of: ["toolName", "ruleContent"]),
                  let tool = rule["toolName"] as? String, isName(tool, limit: cardToolColumns) else { return nil }
            switch rule["ruleContent"] {
            case nil: rows += lineRows(tool)
            case let content as String: rows += lineRows("\(tool)(\(content))")
            default: return nil
            }
        }
        return rows.count <= cardRuleRows ? (rows, place) : nil
    }

    /// Where a rule is saved, in words short enough for one card row.
    static func destinationWords(_ destination: String) -> String? {
        switch destination {
        case "session": "Until this session ends."
        case "localSettings": "Saved for this project, only for you."
        case "projectSettings": "Saved for this project, for everyone."
        case "userSettings": "Saved for all your projects."
        default: nil
        }
    }

    /// The one suggestion "Always allow" may return: the first in Claude's list the
    /// card can show (`ruleRows`). Nil when there is none, and then the button is
    /// left out. A suggestion that changes the permission mode or adds folders is
    /// never offered.
    static func offeredSuggestion(_ value: Any?) -> (index: Int, entry: [String: Any])? {
        guard let list = value as? [Any] else { return nil }
        for (index, item) in list.enumerated() {
            if let entry = item as? [String: Any], ruleRows(entry) != nil { return (index, entry) }
        }
        return nil
    }

    public enum Decision: String, Sendable, CaseIterable {
        case allow
        case deny
        case always
        /// No decision: Claude Code asks in its own window.
        case none
    }

    public enum RequestKind: String, Sendable {
        case permission
        /// `AskUserQuestion`.
        case question
        /// `ExitPlanMode`.
        case plan
    }

    /// The helper's arguments, past its own path, in the one form the answering
    /// entry is written with: `hook --answer --home <folder>`. Only this form waits
    /// and answers; any other order, spelling or extra word is the observe-only hook.
    public static func isAnswerArguments(_ arguments: [String]) -> Bool {
        arguments.count == 4 && arguments[0] == Kind.hook.rawValue && arguments[1] == "--answer"
            && arguments[2] == "--home" && !arguments[3].isEmpty
    }

    /// The wait the helper uses: `answerWait`, or less when the test variable says so
    /// and this helper reads test variables at all (`socketPath(environment:placement:)`).
    public static func answerWait(environment: [String: String], placement: Placement, readsTestVariables: Bool = readsTestVariables) -> TimeInterval {
        guard case .unbundled = placement, readsTestVariables,
              let text = environment[answerWaitEnvironment], let value = Double(text), value.isFinite, value >= 0 else { return answerWait }
        return min(value, answerWait)
    }

    // MARK: The request

    /// The request object for one PermissionRequest input: the tool, its input but
    /// the harmless keys, the folder it runs in, and the one suggestion Always allow
    /// may return. `complete` is true only for a permission whose card can be made
    /// (`card`) and whose other fields are all reviewed (`contextIsShown`). The app
    /// then offers Allow: a person sees all of what they approve, at once, without
    /// scrolling.
    public static func approvalRequest(input: [String: Any]) -> [String: Any] {
        let tool = input["tool_name"] as? String ?? ""
        let kind: RequestKind = tool == "AskUserQuestion" ? .question : tool == "ExitPlanMode" ? .plan : .permission
        var request: [String: Any] = ["kind": kind.rawValue, "tool": tool, "folder": input["cwd"] as? String ?? ""]
        if let toolInput = input["tool_input"] as? [String: Any] {
            let harmless = harmlessKeys[tool] ?? []
            request["input"] = toolInput.filter { !harmless.contains($0.key) }
        }
        if let offered = offeredSuggestion(input["permission_suggestions"]) {
            request["suggestion"] = ["index": offered.index, "entry": offered.entry]
        }
        request["complete"] = kind == .permission && contextIsShown(input) && card(request) != nil
        return request
    }

    /// Every top-level field of a PermissionRequest input that the hooks reference
    /// documents, each checked for whether it can change what an allow does:
    /// - `tool_name`, `tool_input`, `cwd`: what runs and where. All on the card.
    /// - `permission_suggestions`: only the one offered suggestion is ever returned,
    ///   and its rules and destination are on the card. Allow once returns none.
    /// - `session_id`, `transcript_path`, `prompt_id`, `hook_event_name`: which
    ///   conversation and turn asked, and the event. They name the request; the answer
    ///   is bound to the session in the broker. They change nothing an allow does.
    /// - `permission_mode`: the mode decides whether Claude asks at all, not what an
    ///   allowed call does. The same call allowed in any mode runs the same way, and a
    ///   suggestion that changes the mode is never offered.
    /// - `agent_id`, `agent_type`: which subagent or teammate asked. The call itself,
    ///   its folder included, is on the card and does the same whoever asked.
    /// - `effort`, `scratchpad_dir`: the model's effort level and where Claude keeps
    ///   its own temporary files. Neither is passed to the call.
    /// - `model`, `context_window`: which model asked and how full its context is.
    ///   Claude Code 2.1.351 sends both, though the reference does not list them.
    ///   Neither is passed to the call, and without them here no request from that
    ///   version could be held at all.
    /// Left out on purpose: `mcp_server`, which says where an MCP server's definition
    /// came from; MCP tools are never allowable (`isAllowableTool`). Any field not in
    /// this list could change what an allow does, as far as this build knows.
    static let requestFields: Set<String> = [
        "tool_name", "tool_input", "cwd", "permission_suggestions",
        "session_id", "transcript_path", "prompt_id", "hook_event_name",
        "permission_mode", "agent_id", "agent_type", "effort", "scratchpad_dir",
        "model", "context_window"
    ]

    /// Whether everything in the request beyond the call itself is either on the card
    /// or known not to change what an allow does: only `requestFields`.
    static func contextIsShown(_ input: [String: Any]) -> Bool {
        input.keys.allSatisfy(requestFields.contains)
    }

    // MARK: Messages

    /// The line the helper sends for a request that waits for an answer, or nil when
    /// it would be too long.
    public static func requestEnvelope(home: String, sentAt: Date, id: String, fields: [String: Any], request: [String: Any]) -> Data? {
        let object: [String: Any] = [
            "v": protocolVersion,
            "kind": Kind.hook.rawValue,
            "home": String(home.prefix(1_024)),
            "sentAt": sentAt.timeIntervalSince1970,
            "reply": true,
            "id": id,
            "fields": fields,
            "request": request
        ]
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        data.append(0x0A)
        return data.count <= maximumMessageBytes ? data : nil
    }

    /// The line the app sends back.
    public static func replyLine(id: String, decision: Decision, suggestion: Int? = nil) -> Data {
        var object: [String: Any] = ["v": protocolVersion, "id": id, "decision": decision.rawValue]
        if decision == .always, let suggestion { object["suggestion"] = suggestion }
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    /// The decision in one reply line, or nil when the line is not a current reply to
    /// request `id`. An `always` must name a suggestion.
    public static func parseReply(_ line: Data, id: String) -> (decision: Decision, suggestion: Int?)? {
        guard line.count <= maximumReplyBytes,
              let root = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let version = root["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), exactInteger(version) == protocolVersion,
              root["id"] as? String == id,
              let decision = (root["decision"] as? String).flatMap(Decision.init(rawValue:)) else { return nil }
        var suggestion: Int?
        if let number = root["suggestion"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           let index = exactInteger(number), (0..<1_000).contains(index) {
            suggestion = index
        }
        if decision == .always, suggestion == nil { return nil }
        return (decision, suggestion)
    }

    /// A JSON number as an `Int` only when it is one exactly: no fraction, not a
    /// boolean, and in range. `intValue` would turn 1.5 into 1 and a huge number into
    /// whatever the conversion gives, so a number from the socket is read this way.
    public static func exactInteger(_ number: NSNumber) -> Int? {
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    // MARK: What the helper prints

    public static let allowOutput = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8 + [0x0A])
    public static let denyOutput = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this from AgentNotch."}}}"#.utf8 + [0x0A])
    static let alwaysPrefix = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow","updatedPermissions":["#.utf8)
    static let alwaysSuffix = Data("]}}}".utf8 + [0x0A])

    /// Exactly what the helper prints for a reply to the request it sent, or nil for
    /// no decision. Nil as well for an allow of a request that is not `complete`, an
    /// allow of a question or plan, and an `always` that does not name the suggestion
    /// the helper offered.
    public static func decisionOutput(_ decision: Decision, suggestion: Int?, request: [String: Any], input: [String: Any]) -> Data? {
        let allowable = request["kind"] as? String == RequestKind.permission.rawValue && request["complete"] as? Bool == true
            && isAllowableTool(input["tool_name"] as? String ?? "")
        switch decision {
        case .none:
            return nil
        case .deny:
            return denyOutput
        case .allow:
            return allowable ? allowOutput : nil
        case .always:
            guard allowable, let suggestion,
                  let offered = offeredSuggestion(input["permission_suggestions"]), offered.index == suggestion,
                  JSONSerialization.isValidJSONObject(offered.entry),
                  let data = try? JSONSerialization.data(withJSONObject: offered.entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
            return alwaysPrefix + data + alwaysSuffix
        }
    }

    // MARK: Asking

    /// Sends one request and waits for one line back, until `deadline`. Nil when nobody
    /// is listening, no line comes in time, the app hangs up, or the line is longer
    /// than `maximumReplyBytes`. The write side stays open while it waits, because the
    /// app reads a hang-up as the request ending, as when Claude Code stops the hook.
    /// Nothing is written, and so nothing read, unless the process listening runs
    /// `peer`, the app.
    public static func ask(_ data: Data, to path: String, peer: String, deadline: Date) -> Data? {
        guard let fd = connectAndWrite(data, to: path, peer: peer, timeout: sendTimeout) else { return nil }
        defer { close(fd) }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 512)
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            let ready = poll(&poller, 1, Int32(min(max(remaining * 1_000, 1), 1_000)))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { continue }
            guard ready > 0 else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            guard count > 0 else { return nil }
            reply.append(buffer, count: count)
            if let newline = reply.firstIndex(of: 0x0A) {
                let line = reply[reply.startIndex..<newline]
                return line.count <= maximumReplyBytes ? Data(line) : nil
            }
            guard reply.count <= maximumReplyBytes else { return nil }
        }
    }
}
