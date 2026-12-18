import AgentNotchBridgeKit
import Darwin
import Foundation

/// One message from `agentnotch-bridge`, as the app keeps it: the allowlisted fields
/// only, each a string, a number or a boolean.
public struct BridgeMessage: Sendable, Hashable {
    public let kind: Bridge.Kind
    /// The login's config directory the installed command named.
    public let home: String
    /// When Claude Code ran the bridge, by the bridge's clock.
    public let sentAt: Date
    public let fields: [String: Field]

    public enum Field: Sendable, Hashable {
        case text(String)
        case number(Double)
        case flag(Bool)
    }

    public init(kind: Bridge.Kind, home: String, sentAt: Date, fields: [String: Field]) {
        self.kind = kind
        self.home = home
        self.sentAt = sentAt
        self.fields = fields
    }

    public func text(_ key: String) -> String? {
        if case .text(let value) = fields[key], !value.isEmpty { return value }
        return nil
    }

    public func number(_ key: String) -> Double? {
        if case .number(let value) = fields[key], value.isFinite { return value }
        return nil
    }

    /// One line from the socket, or nil for anything that is not a current message.
    /// Fields outside the allowlist are dropped here as well as in the bridge, so a
    /// message written by something else cannot carry more than the bridge would.
    public static func decode(_ data: Data) -> BridgeMessage? {
        guard data.count <= Bridge.maximumMessageBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = root["v"] as? NSNumber, Bridge.exactInteger(version) == Bridge.protocolVersion,
              let kind = (root["kind"] as? String).flatMap(Bridge.Kind.init(rawValue:)),
              let home = root["home"] as? String, !home.isEmpty,
              let sentAt = (root["sentAt"] as? NSNumber)?.doubleValue, sentAt.isFinite,
              let raw = root["fields"] as? [String: Any] else { return nil }
        let allowed = Set(kind == .hook ? Bridge.hookFields + Bridge.hookCountedFields : Bridge.statusLineFields)
        var fields: [String: Field] = [:]
        for (key, value) in raw where allowed.contains(key) {
            switch value {
            case let text as String: fields[key] = .text(String(text.prefix(200)))
            case let number as NSNumber:
                fields[key] = CFGetTypeID(number) == CFBooleanGetTypeID() ? .flag(number.boolValue) : .number(number.doubleValue)
            default: continue
            }
        }
        return BridgeMessage(kind: kind, home: home, sentAt: Date(timeIntervalSince1970: sentAt), fields: fields)
    }
}

/// A permission request from the answering hook, which waits on its connection for
/// one reply, and the card it makes.
public struct BridgeRequest: Sendable, Hashable {
    public let id: String
    public let message: BridgeMessage
    public let kind: Bridge.RequestKind
    public let tool: String
    /// What the card shows, built here from the request by `Bridge.card`, the same
    /// function the helper decided with, so nothing the helper sent is drawn as it
    /// came. Nil when the request is not a whole permission request or the card
    /// cannot be made: such a request is never offered an Allow.
    public let card: Bridge.Card?
    /// The place in Claude's list of the suggestion "Always allow" returns, as the
    /// helper offered it. Nil when the card shows no rules.
    public let suggestionIndex: Int?

    public init(id: String, message: BridgeMessage, kind: Bridge.RequestKind, tool: String, card: Bridge.Card?, suggestionIndex: Int?) {
        self.id = id
        self.message = message
        self.kind = kind
        self.tool = tool
        self.card = card
        self.suggestionIndex = suggestionIndex
    }

    /// One line from the socket, or nil for anything that is not a well-formed request.
    public static func decode(_ data: Data) -> BridgeRequest? {
        guard let message = BridgeMessage.decode(data), message.kind == .hook,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["reply"] as? Bool == true,
              let id = root["id"] as? String, (1...64).contains(id.count), id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
              let request = root["request"] as? [String: Any],
              let kind = (request["kind"] as? String).flatMap(Bridge.RequestKind.init(rawValue:)),
              let tool = request["tool"] as? String else { return nil }
        // What only the helper can see, the request's other fields, is the helper's to
        // check (`complete`); everything drawn is checked again here.
        let card = kind == .permission && request["complete"] as? Bool == true ? Bridge.card(request) : nil
        var index: Int?
        if card?.rules != nil, let number = (request["suggestion"] as? [String: Any])?["index"] as? NSNumber,
           let offered = Bridge.exactInteger(number), (0..<1_000).contains(offered) {
            index = offered
        }
        return BridgeRequest(id: id, message: message, kind: kind, tool: String(tool.prefix(Bridge.cardToolColumns)), card: card, suggestionIndex: index)
    }
}

/// The open connection of one request: the only way to answer it. It answers at most
/// once, and never after the connection has ended, so a late click can never write to
/// a socket that has since been reused.
public final class BridgeReply: @unchecked Sendable {
    public let id: String
    private let fd: Int32
    private let lock = NSLock()
    private var answered = false
    private var ended = false
    private var endActions: [@Sendable () -> Void] = []

    init(fd: Int32, id: String) {
        self.fd = fd
        self.id = id
    }

    /// Still waiting: not answered, and the helper still on the line.
    public var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return !answered && !ended
    }

    /// Writes the one reply. False when already answered or ended, or the write fails.
    @discardableResult
    public func send(_ decision: Bridge.Decision, suggestion: Int? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !answered, !ended else { return false }
        answered = true
        let line = Bridge.replyLine(id: id, decision: decision, suggestion: suggestion)
        var written = 0
        while written < line.count {
            let count = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: written), line.count - written) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            written += count
        }
        return true
    }

    /// Runs `action` once the request is over, at once if it already is.
    public func whenEnded(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            action()
            return
        }
        endActions.append(action)
        lock.unlock()
    }

    /// Waits until the reply is written, the helper hangs up, the request is ended
    /// from this side, or `deadline` passes.
    func wait(until deadline: Date) {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var scratch = [UInt8](repeating: 0, count: 256)
        while Date() < deadline, isOpen {
            let ready = poll(&poller, 1, 100)
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { continue }
            guard ready > 0 else { return }
            let count = Darwin.read(fd, &scratch, scratch.count)
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            // A hang-up: the helper gave up, or Claude Code stopped it because the
            // prompt was answered in Claude or its own limit passed.
            if count <= 0 { return }
        }
    }

    /// Ends the request for good. Before the socket is closed, so no answer can follow.
    func end() {
        lock.lock()
        guard !ended else {
            lock.unlock()
            return
        }
        ended = true
        let actions = endActions
        endActions = []
        lock.unlock()
        actions.forEach { $0() }
    }
}

/// The app's end of the bridge: a Unix socket in the app's own folder, readable and
/// writable by this user only, taking one short message per connection.
///
/// Opened only while a status line, lifecycle or answering setting is on. Each
/// connection is read for at most `readTimeout`; one that sends more than
/// `Bridge.maximumMessageBytes`, sends something that does not decode, or comes from
/// another user is closed and counted, and nothing it sent is used. Nothing is written
/// back, except the one reply to a permission request, and only when the listener was
/// made with a request handler.
public final class BridgeListener: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public var accepted = 0
        public var oversized = 0
        public var malformed = 0
        public var foreign = 0
    }

    public enum StartError: Error, Equatable {
        case pathTooLong
        /// Something other than a socket sits at the path; it is left alone.
        case pathTaken
        /// Another copy of the app is listening there already.
        case inUse
        case system(Int32)
    }

    public static let readTimeout: TimeInterval = 0.5
    /// Requests waiting at once, at most. More than a few is not a person deciding;
    /// past this a request is let go with no decision at once.
    public static let maximumWaiting = 8

    public let path: String
    /// The program every connection must come from, the app's own helper. Nil only
    /// in tests of the message handling itself; then requests are never served.
    public let peer: String?
    private let handler: @Sendable (BridgeMessage) -> Void
    private let requests: (@Sendable (BridgeRequest, BridgeReply) -> Void)?
    private let lock = NSLock()
    private var listening: Int32 = -1
    private var source: DispatchSourceRead?
    private var counts = Stats()
    private var waiting: [ObjectIdentifier: BridgeReply] = [:]
    private let acceptQueue = DispatchQueue(label: "local.agentnotch.bridge.accept")

    /// `requests` is nil unless answering is on: without it a request is taken as an
    /// ordinary message and its connection closed, which the helper reads as no
    /// decision. A request is handed to it only from a connection made by `peer`.
    public init(path: String = Bridge.defaultSocketPath(), peer: String? = nil, handler: @escaping @Sendable (BridgeMessage) -> Void, requests: (@Sendable (BridgeRequest, BridgeReply) -> Void)? = nil) {
        self.path = path
        self.peer = peer
        self.handler = handler
        self.requests = requests
    }

    public var answers: Bool { requests != nil && peer != nil }

    deinit { stop() }

    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return listening >= 0
    }

    /// Whether something accepts connections at the address: a live socket, not one
    /// left behind.
    private static func answers(_ address: inout sockaddr_un) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    }

    public func start() throws {
        guard !isRunning else { return }
        guard var address = Bridge.socketAddress(path) else { throw StartError.pathTooLong }
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // A socket left by an earlier run that did not stop cleanly is replaced. Any
        // other file is someone's, and is never removed.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw StartError.pathTaken }
            guard !Self.answers(&address) else { throw StartError.inUse }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.system(errno) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw StartError.system(code)
        }
        // Connecting needs write permission on the socket file, which the usual umask
        // already withholds from everyone else; 0600 also takes away their read.
        // The peer's user id is checked on every connection besides.
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(path)
            throw StartError.system(code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        lock.lock()
        listening = fd
        self.source = source
        lock.unlock()
        source.resume()
    }

    /// Closes the socket and removes its file, if it is still the one this opened.
    /// Every request still waiting ends with no decision.
    public func stop() {
        lock.lock()
        let source = self.source
        let wasListening = listening >= 0
        self.source = nil
        listening = -1
        let held = Array(waiting.values)
        lock.unlock()
        held.forEach { $0.end() }
        guard wasListening else { return }
        source?.cancel()
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
    }

    private func acceptPending(_ fd: Int32) {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer { close(client) }
                self?.serve(client)
            }
        }
    }

    private func count(_ change: (inout Stats) -> Void) {
        lock.lock()
        change(&counts)
        lock.unlock()
    }

    private func serve(_ client: Int32) {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            count { $0.foreign += 1 }
            return
        }
        // Another program of this user is still not the helper: nothing it sends is
        // used, and a request from it gets no answer of any kind.
        if let peer, !Bridge.isPeer(client, peer) {
            count { $0.foreign += 1 }
            return
        }
        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // The accepted socket inherits the listening socket's non-blocking flag. Reads
        // wait instead, bounded by the timeout below: a helper still checking who
        // listens has not written yet, and an empty read would drop its message.
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var limit = timeval(tv_sec: 0, tv_usec: Int32(Self.readTimeout * 1_000_000))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let deadline = Date().addingTimeInterval(Self.readTimeout)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while Date() < deadline {
            let read = Darwin.read(client, &buffer, buffer.count)
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { break }
            data.append(buffer, count: read)
            if data.count > Bridge.maximumMessageBytes {
                count { $0.oversized += 1 }
                return
            }
            if data.contains(0x0A) { break }
        }
        // A connection that sends nothing, such as another copy checking whether the
        // socket is in use, is not a malformed message.
        guard !data.isEmpty else { return }
        let line = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first.map { Data($0) } ?? Data()
        guard let message = BridgeMessage.decode(line) else {
            count { $0.malformed += 1 }
            return
        }
        count { $0.accepted += 1 }
        handler(message)
        if let requests, peer != nil, let request = BridgeRequest.decode(line) {
            serve(request, on: client, requests)
        }
    }

    /// Hands a request to the app and keeps its connection open until it is answered,
    /// the helper hangs up, the listener stops, or the helper's own wait is over.
    private func serve(_ request: BridgeRequest, on client: Int32, _ requests: @Sendable (BridgeRequest, BridgeReply) -> Void) {
        let reply = BridgeReply(fd: client, id: request.id)
        lock.lock()
        let room = listening >= 0 && waiting.count < Self.maximumWaiting
        if room { waiting[ObjectIdentifier(reply)] = reply }
        lock.unlock()
        defer {
            lock.lock()
            waiting[ObjectIdentifier(reply)] = nil
            lock.unlock()
            reply.end()
        }
        guard room else {
            reply.send(.none)
            return
        }
        requests(request, reply)
        reply.wait(until: Date().addingTimeInterval(Bridge.answerWait + 1))
    }
}
