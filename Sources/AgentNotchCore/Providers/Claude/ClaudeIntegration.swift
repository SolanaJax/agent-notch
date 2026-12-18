import AgentNotchBridgeKit
import Foundation

/// Adds AgentNotch's status line, lifecycle events and answering entry to one Claude
/// Code login's `settings.json`, and takes them out again. Nothing here runs unless the person
/// turns a part on in Settings and agrees to the change it shows.
///
/// The rules, each of which the self-test checks on temporary folders:
/// - A file that is not strict JSON, or has an unexpected shape where we would write,
///   is refused and left alone. Claude Code refuses such a file too, and guessing
///   what was meant could lose someone's settings.
/// - Everything that is not ours keeps its place and spelling (`OrderedJSON`).
/// - Someone else's status line is wrapped, not replaced: our helper runs it with the
///   same input and prints its output, and the original is kept inside our command so
///   removing ours puts it back even if the backup is gone.
/// - Our entries are recognised by the helper's name in their command, and changed or
///   removed only while they are exactly what we wrote for this login. One edited by
///   hand, or written for another login sharing the file, makes us refuse and say why.
/// - A status line's own options (padding and the like) as they are now are what
///   comes back when ours is taken out, not as they were when it went in.
/// - Before the first change, a copy of the file is kept beside it, under a name no
///   earlier copy has. Removing the last of ours puts back a copy that matches, byte
///   for byte, when nothing else changed meanwhile.
/// - Every written command does nothing and exits 0 when the helper is missing: the
///   app moved or deleted must never break or slow Claude Code.
public enum ClaudeIntegration {
    public enum Part: String, Sendable, CaseIterable, Hashable {
        case statusLine
        case hooks
        /// A separate PermissionRequest entry that waits for an answer from the notch.
        /// The only part that can decide anything, so it is its own switch and never
        /// comes with `hooks`.
        case answering
    }

    /// The lifecycle events installed, all observe-only. Tool-level events are left
    /// out on purpose: they fire on every tool call and would put tool input, which
    /// can hold file contents, one step from the app.
    public static let baseEvents = [
        "SessionStart", "UserPromptSubmit", "PermissionRequest", "Notification", "SubagentStart", "SubagentStop",
        "PreCompact", "PostCompact", "Stop", "StopFailure", "SessionEnd"
    ]
    /// Added only where the installed version is known to have it: an event a version
    /// does not know makes it show a warning in every interactive session.
    public static let interruptEvent = "Interrupt"
    public static let interruptVersion = Version(2, 1, 335)
    /// `StopFailure`, the newest of the base set, arrived in 2.1.78.
    public static let minimumHookVersion = Version(2, 1, 78)
    public static let backupSuffix = ".agentnotch-backup"
    /// A hook's own limit. The helper gives up on input after two seconds and on the
    /// app after a fraction of one, so this is a backstop only.
    static let hookTimeout = 10
    /// The answering entry's own limit, twice the helper's hard wait
    /// (`Bridge.answerWait`), so the helper always gives up first and Claude Code
    /// never has to stop it. Claude Code shows its prompt either way.
    public static let answerHookTimeout = Int(Bridge.answerWait) * 2
    static let answerEvent = "PermissionRequest"
    static let helperName = "agentnotch-bridge"

    // MARK: Version

    public struct Version: Sendable, Comparable, Hashable, CustomStringConvertible {
        public let parts: [Int]

        public init(_ major: Int, _ minor: Int, _ patch: Int) {
            parts = [major, minor, patch]
        }

        /// From `claude --version`, such as "2.1.284 (Claude Code)".
        public init?(_ text: String) {
            guard let token = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).first(where: { $0.first?.isNumber == true }) else { return nil }
            let numbers = token.split(separator: ".").prefix(3).map { Int($0.prefix { $0.isNumber }) }
            guard numbers.count == 3, numbers.allSatisfy({ $0 != nil }) else { return nil }
            parts = numbers.compactMap { $0 }
        }

        public static func < (lhs: Version, rhs: Version) -> Bool {
            lhs.parts.lexicographicallyPrecedes(rhs.parts)
        }

        public var description: String { parts.map(String.init).joined(separator: ".") }
    }

    /// The events installed for a version. Nil when the version is known to be too
    /// old for the set; an unknown version gets the base set, which every version
    /// since 2.1.78 knows.
    public static func events(for version: Version?) -> [String]? {
        guard let version else { return baseEvents }
        guard version >= minimumHookVersion else { return nil }
        return version >= interruptVersion ? baseEvents + [interruptEvent] : baseEvents
    }

    // MARK: Errors

    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// Not strict JSON: comments, trailing commas, a half-written file.
        case notJSON
        /// A key written twice in one object, anywhere in the file.
        case duplicateKey(String)
        case notAnObject
        /// A key we would write to holds something unexpected, such as `hooks` that
        /// is not an object of lists.
        case unexpectedShape(String)
        case versionTooOld(Version)
        /// The file, or the backup the change puts back, changed between showing
        /// the change and making it.
        case changedSincePreview
        case unreadable(String)
        case unwritable(String)
        /// An entry of ours was changed by hand since it was written; the key named.
        case editedByHand(String)
        /// The file is also another login's settings, or holds our entries for one.
        case sharedFile(String)
        /// The group around one of our hook entries was changed: a matcher or other
        /// condition, another command, a second copy, or a move to another event. The
        /// event named.
        case groupChanged(String)
        /// The copies kept beside the file are numbered so high that no name is left
        /// for a new one, so nothing was written.
        case noBackupName
        /// The login's path leads to another folder than when the change was shown.
        case loginChanged
        /// The login's settings.json is not the very entry the change was shown for: a
        /// link put in its place or pointed elsewhere, another file, other permissions,
        /// or other bytes.
        case settingsChanged
        /// With the change, settings.json would be larger than AgentNotch reads
        /// (`SettingsStore.largestFile`), so nothing was written.
        case tooLarge

        public var description: String {
            switch self {
            case .notJSON: "settings.json is not plain JSON (it may have comments or a typo), so it was left alone"
            case .duplicateKey(let key): "\"\(key)\" is written twice in the same place in settings.json. Claude Code only reads the last one, so AgentNotch cannot tell which one a change would affect, and left the file alone. Remove one of them by hand."
            case .notAnObject: "settings.json does not hold a settings object, so it was left alone"
            case .unexpectedShape(let key): "\"\(key)\" in settings.json is not in the expected shape, so it was left alone"
            case .versionTooOld(let version): "Claude Code \(version) is too old for this; \(ClaudeIntegration.minimumHookVersion) or newer is needed"
            case .changedSincePreview: "settings.json, or the copy of it AgentNotch would put back, changed since the change was shown; nothing was written. Try again."
            case .unreadable(let reason): "settings.json could not be read: \(reason)"
            case .unwritable(let reason): "settings.json could not be written: \(reason)"
            case .editedByHand(let key): "AgentNotch's entry in \"\(key)\" in settings.json was changed by hand, so nothing was changed. Take it out or put it back by hand."
            case .sharedFile(let other): "This settings.json is also the settings of another login (\(other)), so it was left alone: AgentNotch tells logins apart by their own settings file."
            case .noBackupName: "The copies of settings.json kept beside it use up every number, so no new copy could be named and nothing was changed. Remove or rename the copy with the highest number."
            case .groupChanged(let event): "AgentNotch's entry under \"\(event)\" in settings.json was changed by hand (a condition or another command was added to it, it was copied, or it was moved), so nothing was changed. Take it out or put it back by hand."
            case .loginChanged: "This login folder changed while the sheet was open. Nothing was changed. Try again."
            case .settingsChanged: "settings.json for this login changed while the sheet was open. Nothing was changed. Try again."
            case .tooLarge: "With this change settings.json would be larger than \(SettingsStore.largestFileWords), the most AgentNotch reads, so nothing was changed and no copy was made."
            }
        }
    }

    // MARK: Plan

    /// One change to one file, worked out but not made. `apply` makes it.
    public struct Plan: Sendable, Equatable {
        public let part: Part
        /// The button it was worked out for: Turn on, Repair or Turn off.
        public let action: Installed.Action
        /// The file written: `settings.json`, or what it links to, as found when the
        /// change was worked out.
        public let fileURL: URL
        /// The stamp of the login's settings.json and what it leads to when the change
        /// was worked out (`SettingsStore.stamp(of:)`). `apply` takes it again.
        let fileStamp: String
        /// The file as read, nil when there was none.
        public let original: Data?
        /// What it will hold; nil deletes it. Equal to `original` when nothing changes.
        public let updated: Data?
        public let backupURL: URL
        /// Write `original` to `backupURL` first.
        public let writesBackup: Bool
        /// Remove the backup after: it was put back.
        public let removesBackup: Bool
        /// The backup's bytes as read for the plan, when it is the one put back.
        /// Checked again before it is used and before it is removed, so a copy that
        /// changed since the preview is never taken out.
        public let restoredBackup: Data?
        /// The change in plain words and exact JSON, for the person to read first.
        public let preview: String
        /// The login folder as it was when the change was worked out.
        public let login: Login

        public var changesNothing: Bool { original == updated && !removesBackup }

        /// Turn on for answering: confirming it lets the app answer for `login.folder`.
        public var grantsAnswering: Bool { part == .answering && action == .turnOn }

        /// Whether the owner must see the preview and confirm it before `apply`: every
        /// change to the file, and every Turn on for answering, also one that finds the
        /// entry already there.
        public var needsConfirmation: Bool { !changesNothing || grantsAnswering }
    }

    /// A planned change made by `apply`, the only thing that makes one. What the app
    /// needs to turn answering on (`SettingsKeeper.finished(_:ticket:)`): a login is
    /// granted only after its plan, which named the folder, was confirmed and applied.
    public struct Applied: Sendable {
        public let part: Part
        public let action: Installed.Action
        public let login: Login
        /// Whether the login's settings.json was written.
        public let wrote: Bool
    }

    /// A login as a change was worked out for it: the home as given, the folder it led
    /// to then (`Bridge.loginFolder`), and which folder on disk that was (device and
    /// file number). Compared again before the change is made and before answering is
    /// granted or stopped, so a link pointed elsewhere while the sheet was open changes
    /// nothing.
    public struct Login: Sendable, Equatable {
        public let home: String
        public let folder: String
        let identity: [UInt64]?

        public init(home: String) {
            self.home = home
            folder = Bridge.loginFolder(home)
            identity = Bridge.folderIdentity(folder)
        }

        /// Whether the home still leads to the same folder, spelled the same.
        public var unchanged: Bool { Login(home: home) == self }

        public static func == (a: Login, b: Login) -> Bool {
            a.home.isExactly(b.home) && a.folder.isExactly(b.folder) && a.identity == b.identity
        }
    }

    public static func settingsURL(home: URL) -> URL {
        home.appendingPathComponent("settings.json")
    }

    /// The change that turns `part` on for the login at `home`, pointing at the
    /// helper at `bridge`. Run again it repairs: an entry pointing at an old helper
    /// path is rewritten, and an entry already right changes nothing.
    /// `otherHomes` are the app's other logins of this provider: a file that is also
    /// one of theirs, through a link, is refused, since an entry written for one login
    /// would run, and report as that login, in the other's sessions.
    public static func installPlan(_ part: Part, home: URL, bridge: String, version: Version?, otherHomes: [URL] = [], action: Installed.Action = .turnOn) throws -> Plan {
        try installPlan(part, login: Login(home: home.path), bridge: bridge, version: version, otherHomes: otherHomes, action: action)
    }

    /// `installPlan` for the login as it was taken at the click, before anything was
    /// awaited. Refused with `loginChanged` when its path leads elsewhere by now, so a
    /// link pointed at another login meanwhile is never planned for, or granted.
    public static func installPlan(_ part: Part, login: Login, bridge: String, version: Version?, otherHomes: [URL] = [], action: Installed.Action = .turnOn) throws -> Plan {
        guard login.unchanged else { throw Refusal.loginChanged }
        let home = URL(fileURLWithPath: login.home)
        let file = try read(home: URL(fileURLWithPath: login.folder))
        try refuseShared(file, home: home, otherHomes: otherHomes)
        let root = file.root
        var updated: OrderedJSON
        var lines: [String] = []
        switch part {
        case .statusLine:
            let current = root["statusLine"]
            // A status line there must be one AgentNotch can wrap and put back as it
            // was: an object with a command to run. Anything else, such as one with no
            // command or an empty one, would not survive the round trip.
            if let current, current.objectPairs == nil || (current["command"]?.stringValue ?? "").isEmpty { throw Refusal.unexpectedShape("statusLine") }
            if let type = current?["type"], type.stringValue?.isExactly("command") != true { throw Refusal.unexpectedShape("statusLine") }
            // Ours already: checked to be as written, then the copy it carries is
            // wrapped again exactly as it is, so a repair never wraps ourselves and
            // running it twice writes the same command twice.
            let wrapped = try current.flatMap { entry in
                guard isOurs(entry) else { return entry }
                _ = try ourStatusLine(entry, home: home)
                return wrappedStatusLine(in: entry)
            }
            // Every option of the entry as it is now, ours or not, with or without a
            // line wrapped inside: padding or a refresh interval added to ours since it
            // was written is the person's latest word, and a repair keeps it.
            let line = statusLineEntry(bridge: bridge, home: home.path, wrapping: wrapped, options: current)
            updated = root.setting("statusLine", to: line)
            if let wrapped, let command = wrapped["command"]?.stringValue {
                lines.append("Your current status line stays: AgentNotch's helper runs it with the same input and shows its output.")
                lines.append("Current command: \(command)")
            }
            lines.append("Sets \"statusLine\" to:")
            lines.append(line.rendered())
        case .hooks:
            guard let events = events(for: version) else { throw Refusal.versionTooOld(version!) }
            let hooks = try hooksObject(root)
            try checkOurHooks(hooks, home: home, matching: isObserver)
            let handler = hookHandler(bridge: bridge, home: home.path)
            let ours = ourHandlers(in: hooks)
            let alreadyRight = sameNames(ourHookEvents(in: hooks), events)
                && ours.count == events.count && ours.allSatisfy { asWritten($0, handler) }
            updated = alreadyRight ? root : root.setting("hooks", to: addingHooks(handler, events: events, to: hooks))
            lines.append("Adds one entry to each of these events in \"hooks\": \(events.joined(separator: ", ")).")
            if version == nil {
                lines.append("The Claude Code version could not be checked, so only events every version since \(minimumHookVersion) knows are added.")
            }
            lines.append("Each entry is:")
            lines.append(OrderedJSON.object([("hooks", .array([handler]))]).rendered())
            lines.append("It only reports the event to AgentNotch. It never answers or blocks anything.")
        case .answering:
            guard events(for: version) != nil else { throw Refusal.versionTooOld(version!) }
            let hooks = try hooksObject(root)
            try checkOurHooks(hooks, home: home, matching: mayAnswer)
            let handler = answerHandler(bridge: bridge, home: home.path)
            let ours = ourHandlers(in: hooks, matching: mayAnswer)
            let alreadyRight = sameNames(ourHookEvents(in: hooks, matching: mayAnswer), [answerEvent]) && ours.count == 1 && asWritten(ours[0], handler)
            updated = alreadyRight ? root : root.setting("hooks", to: addingHooks(handler, events: [answerEvent], to: hooks, matching: mayAnswer))
            lines.append("Adds one entry to \"\(answerEvent)\" in \"hooks\":")
            lines.append(OrderedJSON.object([("hooks", .array([handler]))]).rendered())
            lines.append("When Claude asks permission and its window is not in front, the request is shown in the notch: the tool, the command, address or search, and the folder it runs in. Allow, Always allow and Deny there answer Claude for you. Anything else, or no answer within \(Int(Bridge.answerWait)) seconds, gives no answer, and Claude Code goes on as it would without AgentNotch.")
        }
        return try plan(part, action, file: file, login: login, updated: updated, removing: false, summary: lines)
    }

    /// The change that turns `part` off: exactly our entries go, and a status line
    /// we wrapped comes back. Changes nothing when none of ours is there.
    /// Refused, with nothing changed, when an entry of ours was edited by hand or
    /// written for another login: what to keep of it is the person's call.
    public static func uninstallPlan(_ part: Part, home: URL) throws -> Plan {
        try uninstallPlan(part, login: Login(home: home.path))
    }

    /// `uninstallPlan` for the login as it was taken at the click (see `installPlan`).
    public static func uninstallPlan(_ part: Part, login: Login) throws -> Plan {
        guard login.unchanged else { throw Refusal.loginChanged }
        let home = URL(fileURLWithPath: login.home)
        let file = try read(home: URL(fileURLWithPath: login.folder))
        let root = file.root
        var updated = root
        var lines: [String] = []
        switch part {
        case .statusLine:
            if let current = root["statusLine"], isOurs(current) {
                let wrapped = try ourStatusLine(current, home: home)
                updated = root.setting("statusLine", to: wrapped)
                lines.append(wrapped.map { "Puts back your status line:\n\($0.rendered())" } ?? "Removes AgentNotch's status line.")
            }
        case .hooks:
            let hooks = try hooksObject(root)
            try checkOurHooks(hooks, home: home, matching: isObserver)
            let found = ourHookEvents(in: hooks)
            if !found.isEmpty {
                let remaining = removingOurHooks(from: hooks)
                // Nothing left: the key goes, as it was before ours was added.
                updated = root.setting("hooks", to: remaining.objectPairs?.isEmpty == true ? nil : remaining)
                lines.append("Removes AgentNotch's entry from these events in \"hooks\": \(found.joined(separator: ", ")). Nothing else in \"hooks\" changes.")
            }
        case .answering:
            let hooks = try hooksObject(root)
            try checkOurHooks(hooks, home: home, matching: mayAnswer)
            if !ourHookEvents(in: hooks, matching: mayAnswer).isEmpty {
                let remaining = removingOurHooks(from: hooks, matching: mayAnswer)
                updated = root.setting("hooks", to: remaining.objectPairs?.isEmpty == true ? nil : remaining)
                lines.append("Removes AgentNotch's answering entry from \"\(answerEvent)\" in \"hooks\". Nothing else in \"hooks\" changes.")
            }
        }
        return try plan(part, .turnOff, file: file, login: login, updated: updated, removing: true, summary: lines)
    }

    /// Makes a planned change the owner confirmed (`Plan.needsConfirmation`), after
    /// checking the login still leads to the folder it was worked out for, and its
    /// settings.json is still the very entry it was: the same place once links are
    /// followed, the same stamp for the entry and what it leads to, and the same bytes,
    /// or still not there. Only then is a backup or the file written, to the file found
    /// when the change was worked out, so a link stays a link. The new file is written
    /// beside the old one and moved over it, so a crash leaves one or the other, never
    /// half of each. Its permissions are kept. A file that was not there is created
    /// only where nothing has appeared since. What it writes was checked to be small
    /// enough to read back when the plan was made (`Refusal.tooLarge`).
    @discardableResult
    public static func apply(_ plan: Plan, fileManager: FileManager = .default) throws -> Applied {
        guard plan.login.unchanged else { throw Refusal.loginChanged }
        let entry = settingsURL(home: URL(fileURLWithPath: plan.login.folder))
        let expected = SettingsStore.Revision(state: plan.original.map { .bytes($0) } ?? .missing)
        guard entry.resolvingSymlinksInPath() == plan.fileURL, SettingsStore.stamp(of: entry) == plan.fileStamp,
              SettingsStore.revision(of: plan.fileURL) == expected else { throw Refusal.settingsChanged }
        let applied = Applied(part: plan.part, action: plan.action, login: plan.login, wrote: !plan.changesNothing)
        guard !plan.changesNothing else { return applied }
        if plan.removesBackup, SettingsStore.contents(of: plan.backupURL) != plan.restoredBackup { throw Refusal.changedSincePreview }
        do {
            if plan.writesBackup, let original = plan.original {
                // Never over an earlier copy: that one may be the only record of the
                // file as it was before an earlier install.
                try original.write(to: plan.backupURL, options: .withoutOverwriting)
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plan.backupURL.path)
            }
            if let updated = plan.updated {
                let permissions = (try? fileManager.attributesOfItem(atPath: plan.fileURL.path))?[.posixPermissions]
                try fileManager.createDirectory(at: plan.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if plan.original == nil {
                    try create(updated, at: plan.fileURL)
                } else {
                    try updated.write(to: plan.fileURL, options: .atomic)
                }
                if let permissions { try? fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: plan.fileURL.path) }
            } else if plan.original != nil {
                try fileManager.removeItem(at: plan.fileURL)
            }
            // Read once more right before: a copy changed since the check above is
            // someone's, and stays.
            if plan.removesBackup, SettingsStore.contents(of: plan.backupURL) == plan.restoredBackup {
                try? fileManager.removeItem(at: plan.backupURL)
            }
            return applied
        } catch let refusal as Refusal {
            throw refusal
        } catch {
            throw Refusal.unwritable(error.localizedDescription)
        }
    }

    /// A new file where there was none: written whole beside it, then moved in with a
    /// rename that fails rather than replace anything that appeared there meanwhile.
    private static func create(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).agentnotch-\(UUID().uuidString)")
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard SettingsStore.renameExclusive(temporary, to: url) == 0 else {
            throw errno == EEXIST ? Refusal.changedSincePreview : Refusal.unwritable(String(cString: strerror(errno)))
        }
    }

    // MARK: Status

    /// What of ours a login's settings hold, for Settings and the launch check. Each
    /// part is told on its own: an entry of ours that is there counts as there even
    /// when it was changed by hand, since Claude Code still runs it, and the reason it
    /// cannot be changed from here is that part's own `problems` entry. One part's
    /// trouble never makes another part, or itself, read as off.
    public struct Installed: Sendable, Equatable {
        /// Our status line is there, as written or not.
        public var statusLine = false
        /// Events with an observe-only entry of ours, as written or not.
        public var hookEvents: [String] = []
        /// An answering entry of ours is there, as written or not.
        public var answering = false
        /// Every helper path our entries name.
        public var helperPaths: Set<String> = []
        /// Set when the file could not be read as settings at all. Then nothing is
        /// known about any part, which is not the same as off.
        public var problem: String?
        /// Why a part that is there cannot be changed from here, by part.
        public var problems: [Part: String] = [:]
        /// Some helper our entries name is not there to run, as found when the file
        /// was read, so the app can show it without touching the disk while drawing.
        public var helpersMissing = false

        public init() {}

        /// Whether anything can be said about `part`: false when the file could not
        /// be read, so the part may or may not be there.
        public var isKnown: Bool { problem == nil }

        /// What Settings says about one part.
        public enum PartState: Sendable, Equatable {
            case off
            /// There, exactly as written for this login.
            case on
            /// There, but not as written: Claude Code still runs it, and it cannot be
            /// changed from here, for the reason given.
            case changed(String)
            /// Whether it is there cannot be told, for the reason given. Never "off".
            case unknown(String)
        }

        public func state(_ part: Part) -> PartState {
            if let problem { return .unknown(problem) }
            switch (has(part), problems[part]) {
            case (true, nil): return .on
            case (true, let why?): return .changed(why)
            case (false, let why?): return .unknown(why)
            case (false, nil): return .off
            }
        }

        /// A button Settings shows for one part.
        public enum Action: Sendable, Hashable {
            case turnOn
            case repair
            case turnOff
            /// Turns the app's own answering off for the login, at once, without
            /// touching settings.json.
            case stopAnswering
        }

        /// The buttons for one part. `answeringOn` is whether the answering record lists
        /// this login: while it does, "Stop answering" is always there, whatever
        /// settings.json holds or however it reads, since the record is what lets an
        /// entry decide anything, wherever the entry is. An answering entry the record
        /// does not list gets Turn on, never Repair: Repair only mends the entry in
        /// settings.json and never changes the record.
        public func actions(for part: Part, answeringOn: Bool, needsRepair: Bool) -> [Action] {
            var actions: [Action]
            switch state(part) {
            case .off: actions = [.turnOn]
            case .on where part == .answering && !answeringOn: actions = [.turnOn, .turnOff]
            case .on: actions = needsRepair ? [.repair, .turnOff] : [.turnOff]
            case .changed, .unknown: actions = []
            }
            if part == .answering, answeringOn { actions.append(.stopAnswering) }
            return actions
        }

        public var hooks: Bool { !hookEvents.isEmpty }
        public var any: Bool { statusLine || hooks || answering }

        /// Whether every helper our entries name is there to run. When one is not,
        /// the entries do nothing until they are repaired.
        public func helpersPresent(fileManager: FileManager = .default) -> Bool {
            helperPaths.allSatisfy { fileManager.isExecutableFile(atPath: $0) }
        }

        public func has(_ part: Part) -> Bool {
            switch part {
            case .statusLine: statusLine
            case .hooks: hooks
            case .answering: answering
            }
        }
    }

    public static func installed(home: URL) -> Installed {
        var result = Installed()
        let file: SettingsFile
        do {
            file = try read(home: home)
        } catch {
            result.problem = (error as? Refusal)?.description ?? error.localizedDescription
            return result
        }
        func describe(_ error: Error) -> String { (error as? Refusal)?.description ?? error.localizedDescription }
        // Each part on its own. An entry of ours that is not exactly as written for
        // this login, a hand edit or another login's, is still there and still run by
        // Claude Code, so it counts as there, with why it cannot be changed.
        if let line = file.root["statusLine"], isOurs(line) {
            result.statusLine = true
            if let path = line["command"]?.stringValue.flatMap(helperPath) { result.helperPaths.insert(path) }
            do { _ = try ourStatusLine(line, home: home) } catch { result.problems[.statusLine] = describe(error) }
        }
        do {
            let hooks = try hooksObject(file.root)
            result.hookEvents = ourHookEvents(in: hooks)
            // Any entry that could run the helper as the answering hook counts, however
            // it is spelt: an answering entry must never read as off.
            result.answering = !ourHookEvents(in: hooks, matching: mayAnswer).isEmpty
            for handler in ourHandlers(in: hooks, matching: isOurs) {
                if let path = handler["command"]?.stringValue.flatMap(helperPath) { result.helperPaths.insert(path) }
            }
            for (part, ours) in [(Part.hooks, isObserver as (OrderedJSON) -> Bool), (.answering, mayAnswer)] {
                do { try checkOurHooks(hooks, home: home, matching: ours) } catch { result.problems[part] = describe(error) }
            }
        } catch {
            // "hooks" itself is not in a shape to look inside: whether either hook
            // part is there cannot be told.
            result.problems[.hooks] = describe(error)
            result.problems[.answering] = describe(error)
        }
        result.helpersMissing = !result.helpersPresent()
        return result
    }

    // MARK: Commands

    /// `test -x` first so a missing helper is silence and exit 0, and `exit 0` last so
    /// nothing the helper does can block or fail the event.
    public static func hookCommand(bridge: String, home: String) -> String {
        "test -x \(quoted(bridge)) && \(quoted(bridge)) hook --home \(quoted(home)); exit 0"
    }

    /// The same shape as `hookCommand`, so a missing helper is silence and exit 0,
    /// which Claude Code reads as no decision. The helper's output passes through:
    /// it prints a decision only when the person picked one in the notch.
    public static func answerCommand(bridge: String, home: String) -> String {
        "test -x \(quoted(bridge)) && \(quoted(bridge)) hook --answer --home \(quoted(home)); exit 0"
    }

    /// With a status line to wrap, a missing helper falls through to the original on
    /// the next line, so the person's own status line keeps working. Without one, a
    /// missing helper prints nothing and exits 0. The original's settings object
    /// rides along in base64, which needs no quoting and survives any command.
    public static func statusLineCommand(bridge: String, home: String, wrapping original: OrderedJSON?) -> String {
        let helper = "test -x \(quoted(bridge)) && exec \(quoted(bridge)) statusline --home \(quoted(home))"
        guard let original, let command = original["command"]?.stringValue else { return helper + "; exit 0" }
        let packed = Data(original.rendered().utf8).base64EncodedString()
        return "\(helper) --wrap \(packed)\n\(command)"
    }

    /// Our status line entry. Its options, such as padding or a refresh interval, are
    /// those of `options`, the entry being replaced, or of the wrapped line when there
    /// is none: they still apply to what is printed.
    static func statusLineEntry(bridge: String, home: String, wrapping original: OrderedJSON?, options: OrderedJSON? = nil) -> OrderedJSON {
        var pairs: [(key: String, value: OrderedJSON)] = [
            ("type", .string("command")),
            ("command", .string(statusLineCommand(bridge: bridge, home: home, wrapping: original)))
        ]
        for pair in (options ?? original)?.objectPairs ?? [] where !pair.key.isExactly("type") && !pair.key.isExactly("command") {
            pairs.append(pair)
        }
        return .object(pairs)
    }

    static func hookHandler(bridge: String, home: String) -> OrderedJSON {
        .object([
            ("type", .string("command")),
            ("command", .string(hookCommand(bridge: bridge, home: home))),
            // In the background: Claude Code does not wait for it at all.
            ("async", .bool(true)),
            ("timeout", .number(String(hookTimeout)))
        ])
    }

    /// Not in the background: Claude Code waits for its answer, up to its timeout.
    static func answerHandler(bridge: String, home: String) -> OrderedJSON {
        .object([
            ("type", .string("command")),
            ("command", .string(answerCommand(bridge: bridge, home: home))),
            ("timeout", .number(String(answerHookTimeout)))
        ])
    }

    /// Single quotes, with any single quote inside written as `'\''`. By Unicode
    /// scalar, as the shell reads it: a quote with a combining mark after it is one
    /// character to Swift's text search, which would leave it unescaped.
    static func quoted(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("'")
        for scalar in text.unicodeScalars {
            if scalar == "'" { out.append(contentsOf: "'\\''".unicodeScalars) } else { out.append(scalar) }
        }
        out.append("'")
        return String(out)
    }

    /// The helper path a command of ours names after `test -x `.
    static func helperPath(in command: String) -> String? {
        quotedValue(after: "test -x '", in: command)
    }

    /// The login folder a command of ours names after `--home `.
    static func homeArgument(in command: String) -> String? {
        quotedValue(after: "--home '", in: command)
    }

    /// The single-quoted word that starts right after `marker`, unquoted. By Unicode
    /// scalar, as the shell reads it (see `quoted`).
    private static func quotedValue(after marker: String, in command: String) -> String? {
        let scalars = Array(command.unicodeScalars), wanted = Array(marker.unicodeScalars)
        guard scalars.count >= wanted.count,
              let start = (0...(scalars.count - wanted.count)).first(where: { scalars[$0..<$0 + wanted.count].elementsEqual(wanted) }) else { return nil }
        var value = String.UnicodeScalarView()
        var index = start + wanted.count
        let escape = Array("\\''".unicodeScalars)
        while index < scalars.count {
            guard scalars[index] == "'" else {
                value.append(scalars[index])
                index += 1
                continue
            }
            guard scalars[(index + 1)...].starts(with: escape) else { return String(value) }
            value.append("'")
            index += 1 + escape.count
        }
        return nil
    }

    /// One login folder: the same folder now, or the same path to the letter
    /// (`Bridge.namesLogin`), as the helper itself tells its own login.
    private static func sameFolder(_ a: String, _ b: String) -> Bool {
        Bridge.namesLogin(a, b)
    }

    /// The same names, in any order, each compared to the letter.
    private static func sameNames(_ a: [String], _ b: [String]) -> Bool {
        a.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) } == b.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// An entry of ours as we write it: the same keys and values, in any order. Claude
    /// Code writes settings.json itself whenever a setting is changed from inside it,
    /// and puts the keys of a hook in its own order (2.1.284 moved `timeout` ahead of
    /// `async`); read to the letter, every entry of ours then counted as changed by
    /// hand and could no longer be turned off or repaired here. A key written twice
    /// never gets this far: the file is refused when it is read (`duplicateKey`).
    static func asWritten(_ entry: OrderedJSON, _ written: OrderedJSON) -> Bool {
        entry.sameContent(as: written)
    }

    /// Why an entry that carries our helper's name is not one we may change for this
    /// login, or nil when it is exactly what we write for `home`, at whatever helper
    /// path it names. `generated` rebuilds our entry from that path and a home.
    private static func mismatch(_ entry: OrderedJSON, home: URL, key: String, generated: (String, String) -> OrderedJSON?) -> Refusal? {
        guard let command = entry["command"]?.stringValue,
              let path = helperPath(in: command),
              let named = homeArgument(in: command) else { return .editedByHand(key) }
        guard let written = generated(path, named), asWritten(entry, written) else { return .editedByHand(key) }
        return sameFolder(named, home.path) ? nil : .sharedFile(named)
    }

    /// Every group holding a handler of ours that `ours` picks is exactly the group
    /// we write, at an event we write it to, for `home`: a group of its own with no
    /// matcher or other condition, that one handler as written, and once per event.
    /// Taking out or replacing a group someone narrowed, widened or added to would
    /// undo their change, so anything else is refused.
    private static func checkOurHooks(_ hooks: OrderedJSON, home: URL, matching ours: (OrderedJSON) -> Bool) throws {
        for event in hooks.objectPairs ?? [] {
            var found = 0
            for group in event.value.arrayValue ?? [] {
                let all = handlers(of: group)
                guard let handler = all.first(where: ours) else { continue }
                let events = mayAnswer(handler) ? [answerEvent] : baseEvents + [interruptEvent]
                found += 1
                let onlyHooks = group.objectPairs.map { $0.count == 1 && $0[0].key.isExactly("hooks") } ?? false
                guard onlyHooks, all.count == 1, events.contains(where: { $0.isExactly(event.key) }), found == 1 else {
                    throw Refusal.groupChanged(event.key)
                }
                let refusal = mismatch(handler, home: home, key: "hooks") { path, named in
                    mayAnswer(handler) ? answerHandler(bridge: path, home: named) : hookHandler(bridge: path, home: named)
                }
                if let refusal { throw refusal }
            }
        }
    }

    /// Our status line, checked to be exactly as written for `home`, and the person's
    /// own line it wraps, if any, with the options our entry has now: an option
    /// changed on ours since is the person's latest word on it. Our command is the
    /// only part compared, since the options are theirs to change.
    static func ourStatusLine(_ entry: OrderedJSON, home: URL) throws -> OrderedJSON? {
        let wrapped = wrappedStatusLine(in: entry)
        let refusal = mismatch(entry, home: home, key: "statusLine") { path, named in
            guard entry["type"]?.stringValue?.isExactly("command") == true else { return nil }
            return entry.setting("command", to: .string(statusLineCommand(bridge: path, home: named, wrapping: wrapped)))
        }
        if let refusal { throw refusal }
        guard let wrapped else { return nil }
        var pairs = (wrapped.objectPairs ?? []).filter { $0.key.isExactly("type") || $0.key.isExactly("command") }
        for pair in entry.objectPairs ?? [] where !pair.key.isExactly("type") && !pair.key.isExactly("command") {
            pairs.append(pair)
        }
        return .object(pairs)
    }

    /// A file that is also another login's settings, or that holds entries of ours
    /// written for another login, is refused.
    private static func refuseShared(_ file: SettingsFile, home: URL, otherHomes: [URL]) throws {
        let real = file.url.standardizedFileURL.path
        // Another account row, even one that is this folder through a link: a file two
        // rows share is refused either way, which is the safe side.
        for other in otherHomes where !other.standardizedFileURL.path.isExactly(home.standardizedFileURL.path) {
            if settingsURL(home: other).resolvingSymlinksInPath().standardizedFileURL.path == real { throw Refusal.sharedFile(other.path) }
        }
        let commands = ([file.root["statusLine"]].compactMap { $0 } + ((try? hooksObject(file.root)).map { ourHandlers(in: $0, matching: isOurs) } ?? []))
            .filter(isOurs)
            .compactMap { $0["command"]?.stringValue }
        if let named = commands.compactMap(homeArgument).first(where: { !sameFolder($0, home.path) }) { throw Refusal.sharedFile(named) }
    }

    static func isOurs(_ entry: OrderedJSON) -> Bool {
        guard let command = entry["command"]?.stringValue else { return false }
        return command.containsExactly("\(helperName)' statusline ") || command.containsExactly("\(helperName)' hook ")
    }

    /// An entry that could run our helper as the answering hook, however it is spelt:
    /// it names the helper and `--answer`, with quotes and backslashes taken out, so
    /// `'--ans''wer'` or `--ans\wer` count too. Wider than what the helper itself
    /// answers for (`Bridge.isAnswerArguments`, the one form the installer writes),
    /// on purpose: what is found here reads as on or changed, never as off, and it is
    /// changed or taken out only once `checkOurHooks` finds it is exactly our entry.
    /// A command that builds the words some other way, such as from a variable, is
    /// not found; the app's own answering switch, which Settings always offers to
    /// turn off, still keeps such an entry from deciding anything.
    static func mayAnswer(_ entry: OrderedJSON) -> Bool {
        guard let command = entry["command"]?.stringValue else { return false }
        // By Unicode scalar, as the shell reads it: a quote with a combining mark
        // after it is still a quote to the shell, though Swift sees one character.
        var plain = String.UnicodeScalarView()
        plain.append(contentsOf: command.unicodeScalars.filter { $0 != "'" && $0 != "\"" && $0 != "\\" })
        return String(plain).containsExactly(helperName) && String(plain).containsExactly("--answer")
    }

    /// Our observe-only entries: ours, and none that could answer.
    static func isObserver(_ entry: OrderedJSON) -> Bool {
        isOurs(entry) && !mayAnswer(entry)
    }

    /// The status line we wrapped, from the copy inside our command.
    static func wrappedStatusLine(in entry: OrderedJSON) -> OrderedJSON? {
        guard let command = entry["command"]?.stringValue,
              let marker = command.range(of: " --wrap ") else { return nil }
        let packed = command[marker.upperBound...].prefix { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(packed)), let original = try? OrderedJSON.parse(data),
              original.objectPairs != nil else { return nil }
        return original
    }

    // MARK: Hooks

    private static func hooksObject(_ root: OrderedJSON) throws -> OrderedJSON {
        guard let hooks = root["hooks"] else { return .object([]) }
        guard let events = hooks.objectPairs else { throw Refusal.unexpectedShape("hooks") }
        for event in events {
            guard let groups = event.value.arrayValue else { throw Refusal.unexpectedShape("hooks") }
            for group in groups {
                guard group.objectPairs != nil else { throw Refusal.unexpectedShape("hooks") }
                if let handlers = group["hooks"], handlers.arrayValue == nil { throw Refusal.unexpectedShape("hooks") }
            }
        }
        return hooks
    }

    private static func handlers(of group: OrderedJSON) -> [OrderedJSON] {
        group["hooks"]?.arrayValue ?? []
    }

    /// The events holding one of our handlers. By default the observe-only ones, so
    /// the lifecycle part never counts, moves or removes the answering entry.
    static func ourHookEvents(in hooks: OrderedJSON, matching ours: (OrderedJSON) -> Bool = isObserver) -> [String] {
        (hooks.objectPairs ?? []).filter { event in
            (event.value.arrayValue ?? []).contains { handlers(of: $0).contains(where: ours) }
        }.map(\.key)
    }

    private static func ourHandlers(in hooks: OrderedJSON, matching ours: (OrderedJSON) -> Bool = isObserver) -> [OrderedJSON] {
        (hooks.objectPairs ?? []).flatMap { ($0.value.arrayValue ?? []).flatMap { handlers(of: $0).filter(ours) } }
    }

    /// Our handlers taken out. A group that held only ours goes; so does an event
    /// left with no groups by that. Anything that was already empty stays.
    static func removingOurHooks(from hooks: OrderedJSON, matching ours: (OrderedJSON) -> Bool = isObserver) -> OrderedJSON {
        var events: [(key: String, value: OrderedJSON)] = []
        for event in hooks.objectPairs ?? [] {
            let groups = event.value.arrayValue ?? []
            var kept: [OrderedJSON] = []
            for group in groups {
                let all = handlers(of: group)
                guard all.contains(where: ours) else { kept.append(group); continue }
                let others = all.filter { !ours($0) }
                if !others.isEmpty { kept.append(group.setting("hooks", to: .array(others))) }
            }
            if kept.isEmpty, !groups.isEmpty { continue }
            events.append((event.key, .array(kept)))
        }
        return .object(events)
    }

    /// Ours, in a group of its own at the end of each event's list, after taking out
    /// any of ours already there.
    static func addingHooks(_ handler: OrderedJSON, events: [String], to hooks: OrderedJSON, matching ours: (OrderedJSON) -> Bool = isObserver) -> OrderedJSON {
        var result = removingOurHooks(from: hooks, matching: ours)
        let group = OrderedJSON.object([("hooks", .array([handler]))])
        for event in events {
            let groups = result[event]?.arrayValue ?? []
            result = result.setting(event, to: .array(groups + [group]))
        }
        return result
    }

    // MARK: File

    private struct SettingsFile {
        let url: URL
        /// `SettingsStore.stamp(of:)` of the login's settings.json, taken before the read.
        let stamp: String
        let data: Data?
        let root: OrderedJSON
    }

    /// Reads the login's settings, following a link to the real file so the link
    /// survives the write. No file, or one with only whitespace, reads as `{}`. No file
    /// means the system says there is none (`SettingsStore.revision(of:)`); one that is
    /// there but cannot be read, a link that leads nowhere, something that is not a
    /// file, or a file larger than `SettingsStore.largestFile` is refused, never taken
    /// for missing and written over, and never read in part.
    private static func read(home: URL) throws -> SettingsFile {
        let entry = settingsURL(home: home)
        let stamp = SettingsStore.stamp(of: entry)
        let url = entry.resolvingSymlinksInPath()
        let data: Data
        switch SettingsStore.revision(of: url).state {
        case .missing: return SettingsFile(url: url, stamp: stamp, data: nil, root: .object([]))
        case .unreadable: throw Refusal.unreadable("it is there, but it may not be opened, it is a link that leads nowhere, or it is not a plain file")
        case .tooLarge: throw Refusal.unreadable("it is larger than \(SettingsStore.largestFileWords), the most AgentNotch reads")
        case .bytes(let bytes): data = bytes
        }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return SettingsFile(url: url, stamp: stamp, data: data, root: .object([])) }
        let root: OrderedJSON
        do {
            root = try OrderedJSON.parse(data)
        } catch let error as OrderedJSON.ParseError {
            throw error.duplicateKey.map(Refusal.duplicateKey) ?? Refusal.notJSON
        }
        guard root.objectPairs != nil else { throw Refusal.notAnObject }
        return SettingsFile(url: url, stamp: stamp, data: data, root: root)
    }

    /// The copies kept beside a settings file, oldest name first: the plain name,
    /// then `-2`, `-3` and so on, each made by an install that found the others.
    /// Every one in the folder, so a copy removed from the middle of the run hides
    /// none after it.
    static func backups(of file: URL) -> [URL] {
        backupNumbers(of: file).map { backupURL(of: file, number: $0) }
    }

    /// The name after the newest copy, so a newer copy always has a higher number,
    /// even where an older one was removed. Nil when the newest is numbered so high
    /// that no number follows it: a file name chooses the number, so the addition is
    /// checked rather than allowed to trap.
    static func freeBackupURL(for file: URL) -> URL? {
        let (next, overflow) = (backupNumbers(of: file).last ?? 0).addingReportingOverflow(1)
        return overflow ? nil : backupURL(of: file, number: next)
    }

    /// The numbers of the copies there, ascending; the plain name counts as 1.
    private static func backupNumbers(of file: URL) -> [Int] {
        let base = file.lastPathComponent + backupSuffix
        let names = (try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)) ?? []
        return names.compactMap { name -> Int? in
            if name == base { return 1 }
            guard name.hasPrefix(base + "-"), let number = Int(name.dropFirst(base.count + 1)), number >= 2,
                  String(number) == name.dropFirst(base.count + 1) else { return nil }
            return number
        }.sorted()
    }

    private static func backupURL(of file: URL, number: Int) -> URL {
        URL(fileURLWithPath: file.path + backupSuffix + (number == 1 ? "" : "-\(number)"))
    }

    private static func plan(_ part: Part, _ action: Installed.Action, file: SettingsFile, login: Login, updated root: OrderedJSON, removing: Bool, summary: [String]) throws -> Plan {
        // The plain name stands in where no copy is written: `apply` uses the backup
        // name only to write a copy or to put one back.
        let plainBackup = backupURL(of: file.url, number: 1)
        // The folder answering will be on for, first, as the sheet must show it.
        let granted = part == .answering && action == .turnOn ? ["AgentNotch will answer permission prompts for the login folder \(login.folder)."] : []
        guard root != file.root else {
            let preview = (granted + [granted.isEmpty ? "Nothing to change." : "Its settings.json already has the answering entry, so nothing in it changes."]).joined(separator: "\n")
            return Plan(part: part, action: action, fileURL: file.url, fileStamp: file.stamp, original: file.data, updated: file.data, backupURL: plainBackup, writesBackup: false, removesBackup: false, restoredBackup: nil, preview: preview, login: login)
        }
        var backupURL = plainBackup
        var updated: Data? = Data((root.rendered() + "\n").utf8)
        // Refused before any copy is made: the app could not read back what it wrote.
        if let updated, !SettingsStore.fits(updated) { throw Refusal.tooLarge }
        var writesBackup = false
        var removesBackup = false
        var restoredBackup: Data?
        var lines = granted + ["File: \(file.url.path)"]
        let hadOurs = file.data != nil && installedIn(file.root)
        if !removing, !hadOurs, file.data != nil {
            guard let free = freeBackupURL(for: file.url) else { throw Refusal.noBackupName }
            backupURL = free
            writesBackup = true
            lines.append("A copy of the file as it is now is kept at \(backupURL.path).")
        }
        // The last of ours gone and nothing else changed since: a kept copy with the
        // same content is the file exactly as it was, so it goes back as it was,
        // spacing and all. The newest such copy is the one used. Empty hook lists do
        // not count: taking ours out cannot tell `"Stop": []` or `"hooks": {}` that
        // were there before from ones ours left, so it drops them, and Claude Code
        // reads both the same as no hooks at all.
        if removing, !installedIn(root) {
            for url in backups(of: file.url).reversed() {
                guard let backup = SettingsStore.contents(of: url) else { continue }
                let backupRoot = backup.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) ? .object([]) : try? OrderedJSON.parse(backup)
                guard let backupRoot, withoutEmptyHooks(backupRoot).sameContent(as: withoutEmptyHooks(root)) else { continue }
                updated = backup
                removesBackup = true
                restoredBackup = backup
                backupURL = url
                lines.append("Puts back the copy kept at \(url.path) and removes it.")
                break
            }
        }
        return Plan(part: part, action: action, fileURL: file.url, fileStamp: file.stamp, original: file.data, updated: updated, backupURL: backupURL, writesBackup: writesBackup, removesBackup: removesBackup, restoredBackup: restoredBackup, preview: (lines + summary).joined(separator: "\n"), login: login)
    }

    /// The settings with every event that has no groups taken out of `hooks`, and
    /// `hooks` itself when that leaves it empty. Anything not in the expected shape is
    /// left as it is.
    static func withoutEmptyHooks(_ root: OrderedJSON) -> OrderedJSON {
        guard let events = root["hooks"]?.objectPairs else { return root }
        let kept = events.filter { $0.value.arrayValue?.isEmpty != true }
        return root.setting("hooks", to: kept.isEmpty ? nil : .object(kept))
    }

    private static func installedIn(_ root: OrderedJSON) -> Bool {
        if let line = root["statusLine"], isOurs(line) { return true }
        guard let hooks = try? hooksObject(root) else { return false }
        return !ourHookEvents(in: hooks, matching: isOurs).isEmpty
    }
}
