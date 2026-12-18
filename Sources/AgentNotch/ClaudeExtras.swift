import AgentNotchBridgeKit
import AgentNotchCore
import Foundation

/// The opt-in Claude sources: the bridge socket that the status line and lifecycle
/// events report to, the permission prompts held for the notch when answering is on,
/// the background session listing, and the check that what is installed still points
/// at a helper that exists. With every setting off this opens nothing, runs nothing and
/// reads no login's settings.
@MainActor
final class ClaudeExtras: ObservableObject {
    let hub = SessionEvidenceHub()
    /// Background sessions from the last listing, every login together.
    @Published private(set) var listed: [AgentSession] = []
    /// What each Claude login's settings hold of ours, by folder.
    @Published private(set) var installed: [String: ClaudeIntegration.Installed] = [:]
    /// Why the socket could not be opened, in plain words.
    @Published private(set) var listenerProblem: String?
    /// The last time each login's status line or events were heard, for Settings.
    @Published private(set) var heard: [String: [Bridge.Kind: Date]] = [:]
    /// Permission prompts waiting for an answer from the notch, oldest first. In
    /// memory only, and each gone as soon as its request ends.
    @Published private(set) var approvalRequests: [ApprovalRequest] = []
    /// Sessions that asked a question or showed a plan while answering was on, by
    /// session id: only the kind and when, so the waiting notice can say what to go
    /// to Claude for. Never the question or the plan.
    private var asking: [String: (kind: Bridge.RequestKind, at: Date)] = [:]
    /// Called when something new arrived that a scan should pick up.
    var onChange: (() -> Void)?
    /// Where the person is looking relative to a session, by its id and login folder.
    /// Unset, every request counts as not known and is left to Claude.
    var front: ((_ sessionID: String, _ home: String) async -> ApprovalGate.Front)?
    /// The logins answering is on for this moment, the record read from disk at each
    /// call (`SettingsKeeper.answeringNow`). A request is held, and an answer sent,
    /// only by this; unset, nothing is. What is only shown goes by the copy the sources
    /// were last brought in line with (`AnsweringLogins`).
    var currentAnswering: (() -> Set<AnsweringRecord.Entry>)? {
        get { logins.current }
        set { logins.current = newValue }
    }
    let approvals = ApprovalBroker()

    private var listener: BridgeListener?
    private var listTask: Task<Void, Never>?
    private var accounts: [ProviderAccount] = []
    private var settings = IntegrationSettings()
    private var logins = AnsweringLogins()
    private var answeringLogins: Set<AnsweringRecord.Entry> { logins.shown }
    private var pendingChange = false
    /// Whether `installed` has been read since the settings last changed, so the card
    /// does not flag entries as gone before anyone has looked.
    private var checked = false

    /// How often background sessions are listed. Each listing starts the CLI once per
    /// login, which costs about a second of CPU, so it is slow on purpose.
    static let listInterval: TimeInterval = 30

    /// The helper inside the app bundle, or beside the executable when run from a
    /// build folder.
    static var bridgePath: String {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            return bundle.appendingPathComponent("Contents/Helpers/agentnotch-bridge").path
        }
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return executable.deletingLastPathComponent().appendingPathComponent("agentnotch-bridge").path
    }

    init() {
        Task { [weak self, approvals] in
            await approvals.observe { requests in
                Task { @MainActor in self?.approvalRequests = requests }
            }
        }
    }

    /// Brings the sources in line with the settings, the logins answering is on for,
    /// and the logins the last scan found.
    func sync(_ settings: IntegrationSettings, answering: Set<AnsweringRecord.Entry>, accounts: [ProviderAccount]) {
        let claude = accounts.filter { $0.providerID == "claude" }
        let settingsChanged = settings != self.settings || answering != answeringLogins
        let accountsChanged = claude.map(\.home.path) != self.accounts.map(\.home.path)
        if answering != answeringLogins { asking = [:] }
        // A prompt whose grant is gone, or whose folder is no longer the one granted,
        // keeps no card waiting. Asked at every sync, not only when the set differs:
        // Swift's == takes two spellings of one path as one entry, and a folder can be
        // replaced on disk with the record unchanged.
        let keeping = logins.sync(answering)
        Task { [approvals] in await approvals.release(keeping: keeping) }
        self.settings = settings
        self.accounts = claude
        // At every sync, not only when the lists change: an entry that is a link may
        // lead elsewhere since.
        Task { [hub] in await hub.take(from: settings) }
        keepHeard()
        syncListener()
        syncListing()
        if settingsChanged || accountsChanged { checkInstalled() }
    }

    /// Problems worth a word on the card: an installed part whose helper is gone, as
    /// after the app moved, or one turned on here that is no longer in the file.
    var problems: [String] {
        guard checked else { return [] }
        return accounts.compactMap { account in
            let home = account.home.path
            let found = installed[home] ?? ClaudeIntegration.Installed()
            if found.any, found.helpersMissing {
                return "\(account.name): AgentNotch's helper is missing, so its entries in settings.json do nothing. Repair them in Settings, Extras."
            }
            let removed = ClaudeIntegration.Part.allCases.filter { isOn($0, home: home) && found.state($0) == .off }
            if !removed.isEmpty {
                return "\(account.name): AgentNotch's entries were taken out of settings.json. Turn them on again in Settings, Extras."
            }
            return nil
        }
    }

    private func isOn(_ part: ClaudeIntegration.Part, home: String) -> Bool {
        part == .answering ? AnsweringRecord.lists(answeringLogins, home: home) : settings.isOn(part, home: home)
    }

    // MARK: Socket

    private func syncListener() {
        guard settings.listens || !answeringLogins.isEmpty else {
            if let listener {
                listener.stop()
                self.listener = nil
                listenerProblem = nil
                heard = [:]
                Task { [hub] in await hub.reset() }
            }
            return
        }
        guard listener == nil else { return }
        // Only the helper inside this app's own bundle is listened to, and only it can
        // be answered.
        let listener = BridgeListener(peer: Self.bridgePath, handler: { [weak self, hub] message in
            Task {
                await hub.ingest(message)
                await MainActor.run { self?.arrived(message) }
            }
        }, requests: { [weak self] request, reply in
            Task { @MainActor in
                guard let self else {
                    reply.send(.none)
                    return
                }
                self.received(request, reply: reply)
            }
        })
        do {
            try listener.start()
            self.listener = listener
            listenerProblem = nil
        } catch {
            listenerProblem = Self.describe(error)
            Log.sessions.error("bridge socket did not open: \(String(describing: error), privacy: .public)")
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? BridgeListener.StartError {
        case .pathTooLong: "The app's folder path is too long for its socket."
        case .pathTaken: "A file is in the way of the app's socket."
        case .inUse: "Another copy of AgentNotch is already listening."
        default: "The app's socket could not be opened."
        }
    }

    /// A status line redraws often while a reply streams in; one scan a moment later
    /// covers every message that came in meanwhile.
    /// Only a login in that kind's list is heard (`SessionEvidenceStore.takes`, as the
    /// hub goes by). The question or plan label is answering's, by its own record.
    private func arrived(_ message: BridgeMessage) {
        if SessionEvidenceStore.takes(message, from: settings) {
            heard[Bridge.loginFolder(message.home), default: [:]][message.kind] = .now
        }
        if let ask = logins.goToClaude(message) {
            let now = Date.now
            asking = asking.filter { now.timeIntervalSince($0.value.at) < Self.askingLifetime }
            asking[ask.sessionID] = (ask.kind, now)
        }
        guard !pendingChange else { return }
        pendingChange = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.pendingChange = false
            self?.onChange?()
        }
    }

    // MARK: Answering

    /// Long enough for a waiting notice queued behind others to still name the
    /// question; short enough that a later, unrelated wait is not labelled with it.
    static let askingLifetime: TimeInterval = 5 * 60

    /// What a waiting session is asking for, when it was a question or a plan.
    func asking(for session: AgentSession) -> Bridge.RequestKind? {
        guard session.providerID == "claude", session.id.hasPrefix("claude:") else { return nil }
        guard let entry = asking[String(session.id.dropFirst("claude:".count))],
              Date.now.timeIntervalSince(entry.at) < Self.askingLifetime else { return nil }
        return entry.kind
    }

    /// Holds a permission prompt for the card, or lets it go to Claude at once: when
    /// answering is off for its login, its window is or may be in front, or the card
    /// could not show all of it.
    private func received(_ request: BridgeRequest, reply: BridgeReply) {
        let approval = ApprovalRequest(request, receivedAt: .now)
        Task { [weak self, approvals] in
            let place = await self?.front?(approval.sessionID, approval.home) ?? .unknown
            // Read after the front check, which can take a moment, so a switch turned
            // off meanwhile is seen.
            guard let answering = self?.logins.deciding,
                  let grant = ApprovalGate.grant(for: approval, answering: answering, front: place) else {
                reply.send(.none)
                return
            }
            await approvals.hold(approval, reply: reply, grant: grant)
        }
    }

    /// Sends a button's answer, bound to the request the card showed, and to the grant
    /// it was held under as the record is at the click.
    func answer(_ answer: ApprovalBroker.Answer, for request: ApprovalRequest) {
        let answering = logins.deciding
        Task { [approvals] in
            await approvals.answer(answer, id: request.id, home: request.home, sessionID: request.sessionID, answering: answering)
        }
    }

    func lastHeard(home: String, kind: Bridge.Kind) -> Date? {
        heard[Bridge.loginFolder(home)]?[kind]
    }

    /// What was heard from a login its list no longer has is forgotten.
    private func keepHeard() {
        let lists = SessionEvidenceStore.resolved(settings)
        var kept = heard
        for (folder, kinds) in heard {
            let taken = kinds.filter { SessionEvidenceStore.takes($0.key, folder: folder, statusLine: lists.statusLine, hooks: lists.hooks) }
            kept[folder] = taken.isEmpty ? nil : taken
        }
        if kept != heard { heard = kept }
    }

    var isListening: Bool { listener?.isRunning == true }

    // MARK: Background sessions

    private func syncListing() {
        guard settings.claudeBackgroundSessions else {
            listTask?.cancel()
            listTask = nil
            if !listed.isEmpty { listed = [] }
            return
        }
        guard listTask == nil else { return }
        listTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.listOnce()
                try? await Task.sleep(for: .seconds(Self.listInterval))
            }
        }
    }

    private func listOnce() async {
        let accounts = self.accounts
        guard !accounts.isEmpty, let executable = await Task.detached(operation: { ClaudeAgentList.findExecutable() }).value else {
            if !listed.isEmpty { listed = [] }
            return
        }
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let found = await ClaudeAgentList.eachLogin(accounts) { account in
            guard let data = await ClaudeAgentList.run(executable, arguments: ["agents", "--json", "--all"], home: account.home, defaultHome: defaultHome) else { return [] }
            return ClaudeAgentList.parse(data, account: account.name, previous: self.listed)
        }
        guard let found, !Task.isCancelled, settings.claudeBackgroundSessions else { return }
        if found != listed {
            listed = found
            onChange?()
        }
    }

    // MARK: Installed check

    /// Reads each login's settings for our entries, off the main thread.
    func checkInstalled() {
        let homes = accounts.map(\.home)
        let anyOn = settings.listens || !answeringLogins.isEmpty
        // Nothing turned on: no login's settings are read at all.
        guard anyOn else {
            checked = false
            if !installed.isEmpty { installed = [:] }
            return
        }
        checked = false
        Task { [weak self] in
            let found = await Task.detached {
                Dictionary(homes.map { ($0.path, ClaudeIntegration.installed(home: $0)) }, uniquingKeysWith: { first, _ in first })
            }.value
            self?.checked = true
            self?.installed = found
        }
    }

    /// Reads one login's settings now, for Settings to show after a change.
    /// What the Extras tab read off the main thread, kept for the rest of the app.
    func noteInstalled(_ found: [String: ClaudeIntegration.Installed]) {
        installed.merge(found) { _, new in new }
    }
}
