import AgentNotchBridgeKit
import Foundation

/// Every choice a user can make without changing source. Stored as JSON at
/// `~/Library/Application Support/AgentNotch/settings.json`. Every field has a
/// default, so a file from an older build, or a hand-edited one with keys
/// missing, still loads.
public struct AppSettings: Codable, Sendable, Equatable {
    public var providers: [String: ProviderSettings] = [:]
    public var notch = NotchSettings()
    public var notices = NoticeSettings()
    public var apps = AppsSettings()
    public var models = ModelSettings()
    public var advanced = StateThresholds()
    /// Sources that change a vendor's files or run a vendor's CLI. All off.
    public var integrations = IntegrationSettings()
    /// Keeping the Mac awake and outage badges. All off.
    public var extras = ExtrasSettings()
    /// Set once the first-launch callout that points at the notch has been dismissed.
    public var welcomeShown = false

    public init() {}

    public func provider(_ id: String) -> ProviderSettings {
        providers[id] ?? ProviderSettings()
    }

    public mutating func update(_ id: String, _ change: (inout ProviderSettings) -> Void) {
        var settings = provider(id)
        change(&settings)
        providers[id] = settings
    }

    /// Whether a provider's ring, card and sessions are shown. An explicit choice
    /// wins; until one is made, a provider is tracked when its tool is on this Mac,
    /// so a provider added in a later build does not put an empty ring on every
    /// notch and a tool that is installed is picked up with no setting at all.
    public func isEnabled(_ plugin: any ProviderPlugin, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        providers[plugin.id]?.enabled ?? plugin.isAvailable(home: home)
    }

    /// Providers whose usage is not asked for with the tool's own sign-in: Claude,
    /// until `integrations.claudeUsageRequest` is turned on.
    public var usageRequestsOff: Set<String> {
        integrations.claudeUsageRequest ? [] : ["claude"]
    }

    enum CodingKeys: String, CodingKey { case providers, notch, notices, apps, models, advanced, integrations, extras, welcomeShown }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        providers = try c.decodeIfPresent([String: ProviderSettings].self, forKey: .providers) ?? [:]
        notch = try c.decodeIfPresent(NotchSettings.self, forKey: .notch) ?? NotchSettings()
        notices = try c.decodeIfPresent(NoticeSettings.self, forKey: .notices) ?? NoticeSettings()
        apps = try c.decodeIfPresent(AppsSettings.self, forKey: .apps) ?? AppsSettings()
        models = try c.decodeIfPresent(ModelSettings.self, forKey: .models) ?? ModelSettings()
        advanced = try c.decodeIfPresent(StateThresholds.self, forKey: .advanced) ?? StateThresholds()
        integrations = (try? c.decodeIfPresent(IntegrationSettings.self, forKey: .integrations)) ?? IntegrationSettings()
        extras = (try? c.decodeIfPresent(ExtrasSettings.self, forKey: .extras)) ?? ExtrasSettings()
        welcomeShown = try c.decodeIfPresent(Bool.self, forKey: .welcomeShown) ?? false
    }
}

public struct ProviderSettings: Codable, Sendable, Equatable {
    /// Nil until the person decides; `AppSettings.isEnabled` then asks the provider
    /// whether its tool is installed.
    public var enabled: Bool?
    /// Which session sources are shown. `unknown` covers SDK runs and entry points
    /// this build does not recognise; off by default because those are rarely
    /// something a person is waiting on.
    public var sources: Set<SessionSource> = [.editor, .terminal]
    /// Account home directories beyond the ones discovery finds on its own.
    public var extraHomes: [String] = []
    /// Display name per account id (a home path). Missing entries use the
    /// provider's own name for the account.
    public var accountNames: [String: String] = [:]
    /// Account ids that stay out of the notch and cards.
    public var hiddenAccounts: Set<String> = []

    public init() {}

    enum CodingKeys: String, CodingKey { case enabled, sources, extraHomes, accountNames, hiddenAccounts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled)
        // A misspelt value falls back to its default rather than rejecting the whole
        // file, which would reset every other setting on the next save.
        sources = (try? c.decodeIfPresent(Set<SessionSource>.self, forKey: .sources)) ?? [.editor, .terminal]
        extraHomes = try c.decodeIfPresent([String].self, forKey: .extraHomes) ?? []
        accountNames = try c.decodeIfPresent([String: String].self, forKey: .accountNames) ?? [:]
        hiddenAccounts = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenAccounts) ?? []
    }
}

/// Where the notch lives. A screen edge, or the menu bar as one status item per
/// provider.
public enum NotchPlacement: String, Codable, Sendable, CaseIterable {
    case left
    case right
    /// A bar hanging from the top of the screen, rings side by side. On a Mac with a
    /// notch of its own the bar grows out of that notch rather than sitting under it.
    case top
    case menuBar

    /// A slab on a screen edge, as opposed to items in the menu bar.
    public var isEdge: Bool { self != .menuBar }
    /// The rings run across the screen rather than down it.
    public var isHorizontal: Bool { self == .top }
}

public struct NotchSettings: Codable, Sendable, Equatable {
    public var placement: NotchPlacement = .left
    /// 0 is the top of the screen, 1 the bottom, 0.5 centred. Edge placements only.
    public var verticalPosition: Double = 0.5
    /// Size the notch from the Dock, so the two edges match. Off, `width` is used.
    public var followDock = true
    public var width: Double = 62
    /// Start pinned: the notch stays on screen instead of hiding when the pointer
    /// leaves. In the menu bar, the open card stays until clicked away.
    public var alwaysVisible = false
    /// Show the session-window percentage beside each menu bar ring.
    public var menuBarPercentage = true

    public init() {}

    enum CodingKeys: String, CodingKey { case placement, verticalPosition, followDock, width, alwaysVisible, menuBarPercentage }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        placement = (try? c.decodeIfPresent(NotchPlacement.self, forKey: .placement)) ?? .left
        verticalPosition = min(max(try c.decodeIfPresent(Double.self, forKey: .verticalPosition) ?? 0.5, 0), 1)
        followDock = try c.decodeIfPresent(Bool.self, forKey: .followDock) ?? true
        width = min(max(try c.decodeIfPresent(Double.self, forKey: .width) ?? 62, 40), 120)
        alwaysVisible = try c.decodeIfPresent(Bool.self, forKey: .alwaysVisible) ?? false
        menuBarPercentage = try c.decodeIfPresent(Bool.self, forKey: .menuBarPercentage) ?? true
    }
}

public struct NoticeSettings: Codable, Sendable, Equatable {
    public var finished = true
    public var waiting = true
    public var finishedSeconds: Double = 7
    public var waitingSeconds: Double = 15
    public var sound = false
    /// Names of installed sounds, as `soundNames(in:)` lists them. A name with no
    /// sound behind it plays nothing.
    public var finishedSound = "Glass"
    /// Also played with a permission card.
    public var waitingSound = "Tink"
    /// Spend and run-out notices.
    public var alertSound = "Sosumi"
    /// Spend alerts stay until dismissed, so they have no duration.
    public var spend = true
    /// A quota window heading to run out before it resets. At most once a window,
    /// so it is on by default.
    public var runOut = true

    public init() {}

    enum CodingKeys: String, CodingKey { case finished, waiting, finishedSeconds, waitingSeconds, sound, finishedSound, waitingSound, alertSound, spend, runOut }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        finished = try c.decodeIfPresent(Bool.self, forKey: .finished) ?? true
        waiting = try c.decodeIfPresent(Bool.self, forKey: .waiting) ?? true
        finishedSeconds = min(max(try c.decodeIfPresent(Double.self, forKey: .finishedSeconds) ?? 7, 2), 60)
        waitingSeconds = min(max(try c.decodeIfPresent(Double.self, forKey: .waitingSeconds) ?? 15, 2), 120)
        sound = try c.decodeIfPresent(Bool.self, forKey: .sound) ?? false
        finishedSound = try c.decodeIfPresent(String.self, forKey: .finishedSound) ?? "Glass"
        waitingSound = try c.decodeIfPresent(String.self, forKey: .waitingSound) ?? "Tink"
        alertSound = try c.decodeIfPresent(String.self, forKey: .alertSound) ?? "Sosumi"
        spend = try c.decodeIfPresent(Bool.self, forKey: .spend) ?? true
        runOut = try c.decodeIfPresent(Bool.self, forKey: .runOut) ?? true
    }

    /// The sounds in these folders by the name `NSSound(named:)` takes, each once.
    public static func soundNames(in folders: [URL]) -> [String] {
        let kinds: Set<String> = ["aiff", "aif", "wav", "caf", "mp3", "m4a"]
        let files = folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [] }
        let names = files.filter { kinds.contains($0.pathExtension.lowercased()) }.map { $0.deletingPathExtension().lastPathComponent }

        return Set(names).sorted()
    }
}

public struct AppsSettings: Codable, Sendable, Equatable {
    /// Editors and terminals beyond the bundled list.
    public var additional: [KnownApp] = []
    /// Where a terminal session with no reachable window is sent: a tmux or ssh
    /// session has no GUI ancestor, so the best the app can do is activate this.
    public var defaultTerminalBundleID: String?
    /// Select the exact terminal tab by tty where the terminal supports it. Costs one
    /// Automation permission prompt per terminal app the first time.
    public var selectTerminalTabs = true
    /// End an editor's agent process that was left running for a conversation its
    /// window no longer shows, once it has been quiet for `lingeringQuiet`. Off
    /// unless chosen, because it stops a process this app did not start.
    public var endLingeringProcesses = false

    public init() {}

    enum CodingKeys: String, CodingKey { case additional, defaultTerminalBundleID, selectTerminalTabs, endLingeringProcesses }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        additional = (try? c.decodeIfPresent([KnownApp].self, forKey: .additional)) ?? []
        defaultTerminalBundleID = try c.decodeIfPresent(String.self, forKey: .defaultTerminalBundleID)
        selectTerminalTabs = try c.decodeIfPresent(Bool.self, forKey: .selectTerminalTabs) ?? true
        endLingeringProcesses = try c.decodeIfPresent(Bool.self, forKey: .endLingeringProcesses) ?? false
    }
}

/// Better sources than the files on disk, each off until a person turns it on, each
/// listed in SECURITY.md with what it writes and runs. With all of them off the app
/// opens no socket, runs no CLI, reads no Claude sign-in and writes nothing outside
/// its own folder.
///
/// Logins are kept by folder. An entry is saved as `Bridge.loginFolder` spells the
/// folder when it is turned on, and is compared only at the moment of use, with both
/// sides looked up on disk as they are then (`Bridge.sameLogin`): a folder that has
/// since become a link, or stopped being one, is still the same login, and a saved
/// folder that is not there any more is no login at all. Turning a login off takes
/// out every entry that is the same folder now, or the same path to the letter
/// (`Bridge.namesLogin`), so an entry whose folder is gone can still be taken out.
///
/// Answering permission prompts is not kept here but in its own record
/// (`AnsweringRecord`); a `claudeAnswering` key in the file is ignored.
public struct IntegrationSettings: Codable, Sendable, Equatable {
    /// Claude login homes whose status line hands its numbers to the app. Turned on
    /// by installing it from Settings, which edits that login's `settings.json`.
    ///
    /// Both lists are made one spelling per path where they are taken in: when the file
    /// is read (`init(from:)`) and at the owner's Turn on (`set`, as
    /// `Bridge.loginFolder` spells it). Not on every assignment: a waiting switch put
    /// back on top of the file (`SettingsKeeper`) works on the entries as text only, and
    /// spelling them again would look on disk.
    public var claudeStatusLine: Set<String> = []
    /// Claude login homes whose lifecycle events reach the app, observed only.
    public var claudeHooks: Set<String> = []
    /// Lists Claude background sessions by running `claude agents --json --all` for
    /// each login on a slow timer.
    public var claudeBackgroundSessions = false
    /// Asks Anthropic's usage endpoint for each Claude login's limits, with the
    /// sign-in token Claude Code stored. Off unless chosen: Anthropic says that
    /// sign-in is for Claude Code and its own apps, so whether to use it here is the
    /// owner's call. Off, no Claude token is read or kept, no request is sent, and the
    /// limits come from the status line.
    public var claudeUsageRequest = false

    public init() {}

    /// Spellings of one path made one: the home folder sign expanded, and `.`, `..` and
    /// extra slashes taken out. Links are left as they are: whether an entry is a login
    /// is asked only at the moment of use, so a saved entry never changes with the disk.
    /// Foundation still asks the disk whether a path without a leading `/private` is
    /// there, so this runs only where the lists are taken in.
    static func logins(_ homes: Set<String>) -> Set<String> {
        Set(homes.map(standardized))
    }

    static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// Whether `logins` holds the login at `home`, as the disk is now.
    public static func holds(_ logins: Set<String>, home: String) -> Bool {
        logins.contains { Bridge.sameLogin($0, home) }
    }

    /// Whether the status line or the events need the app's socket open.
    public var listens: Bool { !claudeStatusLine.isEmpty || !claudeHooks.isEmpty }

    /// The logins of the status line or the events. Answering is not kept here
    /// (`AnsweringRecord`), so it has none.
    public func logins(_ part: ClaudeIntegration.Part) -> Set<String> {
        switch part {
        case .statusLine: claudeStatusLine
        case .hooks: claudeHooks
        case .answering: []
        }
    }

    public func isOn(_ part: ClaudeIntegration.Part, home: String) -> Bool {
        Self.holds(logins(part), home: home)
    }

    /// The status line or the events on or off for a login. Answering is not kept here
    /// (`AnsweringRecord`), so it is left alone.
    public mutating func set(_ part: ClaudeIntegration.Part, home: String, on: Bool) {
        var entries = logins(part)
        if on {
            guard !isOn(part, home: home) else { return }
            entries.insert(Bridge.loginFolder(home))
        } else {
            entries = entries.filter { !Bridge.namesLogin($0, home) }
        }
        setLogins(part, entries)
    }

    /// The status line or events list replaced by `entries`, as given, as text: nothing
    /// is spelled again or looked up on disk. Answering is not kept here
    /// (`AnsweringRecord`), so it is left alone.
    public mutating func setLogins(_ part: ClaudeIntegration.Part, _ entries: Set<String>) {
        switch part {
        case .statusLine: claudeStatusLine = entries
        case .hooks: claudeHooks = entries
        case .answering: break
        }
    }

    enum CodingKeys: String, CodingKey { case claudeStatusLine, claudeHooks, claudeBackgroundSessions, claudeUsageRequest }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claudeStatusLine = Self.logins(Self.folders(c, .claudeStatusLine))
        claudeHooks = Self.logins(Self.folders(c, .claudeHooks))
        claudeBackgroundSessions = (try? c.decodeIfPresent(Bool.self, forKey: .claudeBackgroundSessions)) ?? false
        claudeUsageRequest = (try? c.decodeIfPresent(Bool.self, forKey: .claudeUsageRequest)) ?? false
    }

    /// The folders of a login list as the file gives them. A member that is not text,
    /// such as a `null` left by a hand edit, is skipped: were it to empty the whole
    /// list, the next save would write that, and the logins beside it would be gone.
    /// A value that is no list at all reads as none.
    private static func folders(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Set<String> {
        guard var list = try? c.nestedUnkeyedContainer(forKey: key) else { return [] }
        var found = Set<String>()
        while !list.isAtEnd {
            if (try? list.decodeNil()) == true { continue }
            if let folder = try? list.decode(String.self) {
                found.insert(folder)
                continue
            }
            guard (try? list.decode(NotText.self)) != nil else { break }
        }
        return found
    }

    /// Reads past one list member of any other kind.
    private struct NotText: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

/// "Stop answering" against a Turn on still on its way. A Turn on waits on
/// `claude --version`, a preview and a file write; a stop pressed meanwhile must not be
/// undone when it finishes. Each stop raises `count`, a Turn on takes the count when it
/// starts (`ticket`), and it may turn answering on only while the count is still that.
/// Kept for the life of the app, so no reload can reset it.
@MainActor
public final class AnsweringStops {
    public private(set) var count = 0

    public init() {}

    public var ticket: Int { count }

    public func stop() {
        count += 1
    }

    /// Whether a Turn on that began at `ticket` may still turn answering on.
    public func mayTurnOn(_ ticket: Int) -> Bool {
        ticket == count
    }
}

/// Small opt-in extras that are not a vendor source: each off until chosen.
public struct ExtrasSettings: Codable, Sendable, Equatable {
    /// Hold off idle sleep while a session is working. The display may still sleep.
    public var keepAwake = false
    /// Ask each tracked provider's public status page for outages, on a slow timer.
    /// A request to a new address, so off by default.
    public var outageBadges = false

    public init() {}

    enum CodingKeys: String, CodingKey { case keepAwake, outageBadges }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepAwake = (try? c.decodeIfPresent(Bool.self, forKey: .keepAwake)) ?? false
        outageBadges = (try? c.decodeIfPresent(Bool.self, forKey: .outageBadges)) ?? false
    }
}

public struct ModelSettings: Codable, Sendable, Equatable {
    /// Model id substring to context window size, applied over the bundled table.
    public var contextWindows: [String: Int] = [:]

    public init() {}

    enum CodingKeys: String, CodingKey { case contextWindows }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contextWindows = try c.decodeIfPresent([String: Int].self, forKey: .contextWindows) ?? [:]
    }
}

/// How long each kind of silence may last before a session is judged finished or
/// lost. These are measurements, not preferences, so they live in the advanced
/// section of the settings file rather than the window. The defaults come from
/// real sessions on one machine; see docs/architecture.md for the samples.
public struct StateThresholds: Codable, Sendable, Equatable {
    /// A turn with nothing outstanding stays working this long after its last record.
    public var quietTurn: TimeInterval = 15 * 60
    /// An agent that has written nothing for this long is taken as gone. Measured
    /// over 262 subagent runs: median 6.7 minutes, longest 102, worst mid-run
    /// silence 28 minutes at the 99th percentile.
    public var agentSilence: TimeInterval = 45 * 60
    /// An open command output file holds the session this long after the main
    /// loop's last record.
    public var commandHold: TimeInterval = 60 * 60
    /// How far the main loop may run past a command's last output before that
    /// command is taken as abandoned.
    public var commandAbandoned: TimeInterval = 10 * 60
    /// An open call with no agent behind it means the loop is waiting on a person
    /// once it has been open this long. This applies to calls whose work shows in
    /// the process table as a running shell, where the table is the counter-evidence.
    /// Re-measured over 22,000 calls across a week: shell calls are answered in 2.8
    /// seconds at the median but run past a minute 1,064 times, so duration alone
    /// says nothing and the table does the work.
    public var attentionAfter: TimeInterval = 60
    /// The same, for a call whose work never reaches the process table: no shell to
    /// see, so nothing can contradict a long silence. Over the same week the longest
    /// such call that was not a prompt took 136 seconds, and every editing call that
    /// ran past three minutes was a prompt, so three minutes separates the two.
    public var attentionAfterQuiet: TimeInterval = 180
    /// How long a command counts as still running after its shell was last seen. A
    /// scan can land between a command's shell exiting and its result reaching the
    /// transcript, and without this hold that gap reads as a question.
    public var executingGrace: TimeInterval = 20
    /// If the transcript moved on this far past a call, the loop was not blocked by
    /// it: its result sits in the part of a long file the scan window skips.
    public var settledWindow: TimeInterval = 120
    /// How far back a call may have been issued and still count as open.
    public var pendingCallHorizon: TimeInterval = 3 * 60 * 60
    /// How long an idle session stays listed as open after its last record. Age is
    /// the only signal here: the Codex extension's server runs from `/`, so the
    /// process table can attribute no workspace to it and never reports it gone.
    public var openSessionHorizon: TimeInterval = 8 * 60 * 60
    /// How long a lingering editor process must have been quiet before it is ended,
    /// when that is turned on. Never under five minutes, so a conversation someone
    /// has just switched back to is in the editor's saved state before it could be.
    public var lingeringQuiet: TimeInterval = 15 * 60
    /// How often the usage endpoints are asked, at most.
    public var usageRefresh: TimeInterval = 300

    public init() {}

    enum CodingKeys: String, CodingKey {
        case quietTurn, agentSilence, commandHold, commandAbandoned, attentionAfter, attentionAfterQuiet, executingGrace, settledWindow, pendingCallHorizon, openSessionHorizon, lingeringQuiet, usageRefresh
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StateThresholds()
        quietTurn = try c.decodeIfPresent(TimeInterval.self, forKey: .quietTurn) ?? d.quietTurn
        agentSilence = try c.decodeIfPresent(TimeInterval.self, forKey: .agentSilence) ?? d.agentSilence
        commandHold = try c.decodeIfPresent(TimeInterval.self, forKey: .commandHold) ?? d.commandHold
        commandAbandoned = try c.decodeIfPresent(TimeInterval.self, forKey: .commandAbandoned) ?? d.commandAbandoned
        attentionAfter = try c.decodeIfPresent(TimeInterval.self, forKey: .attentionAfter) ?? d.attentionAfter
        attentionAfterQuiet = try c.decodeIfPresent(TimeInterval.self, forKey: .attentionAfterQuiet) ?? d.attentionAfterQuiet
        executingGrace = try c.decodeIfPresent(TimeInterval.self, forKey: .executingGrace) ?? d.executingGrace
        settledWindow = try c.decodeIfPresent(TimeInterval.self, forKey: .settledWindow) ?? d.settledWindow
        pendingCallHorizon = try c.decodeIfPresent(TimeInterval.self, forKey: .pendingCallHorizon) ?? d.pendingCallHorizon
        openSessionHorizon = try c.decodeIfPresent(TimeInterval.self, forKey: .openSessionHorizon) ?? d.openSessionHorizon
        lingeringQuiet = max(try c.decodeIfPresent(TimeInterval.self, forKey: .lingeringQuiet) ?? d.lingeringQuiet, 5 * 60)
        usageRefresh = max(try c.decodeIfPresent(TimeInterval.self, forKey: .usageRefresh) ?? d.usageRefresh, 60)
    }
}
