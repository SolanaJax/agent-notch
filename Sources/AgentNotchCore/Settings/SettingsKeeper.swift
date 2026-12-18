import AgentNotchBridgeKit
import Foundation

/// The settings as the app holds them, kept in step with the settings file and the
/// answering record. The app window edits `settings` through `edit`, and saves after a
/// short pause; both files are read again when either changes on disk.
///
/// The rules, each checked by the self-test on a temporary folder:
/// - settings.json is the source of truth for every setting it holds. A save goes only
///   over the file as last read (`SettingsStore.save(_:over:)`). When the file changed
///   on disk since, it is read again and its values win. What the app held and had not
///   saved is dropped, and `notice` says so when it was a change made in the window.
/// - Turning a switch on is saved at once or does not happen (`turnOn`): settings.json
///   is read as it is on disk then, the on put on top and the file written right then,
///   over that read. When that write fails the switch is off again and `notice` says
///   why. So an on never waits in memory, and no later edit of the file can meet one.
///   A login's Turn on or Repair is done only when the file holds the login's folder to
///   the letter, written or read in that call, with every other entry naming that
///   folder taken out; refused, the list is the file's again (`turnOn(_:folder:)`).
/// - The one exception to the file winning is a switch the owner turned off in the app
///   and that is not saved yet: Turn off of the status line or the events for one
///   login, a login taken out by Reset, or the keep-awake, outage, background-session
///   or automatic-ending switch turned off. Each is put back on top of the file's
///   values, one entry at a time, and saved.
/// - A waiting off for a login keeps the folder and the exact list entries it was for,
///   taken at the action, and from then on is compared to the letter only, never
///   looked up on disk again, so a link pointed elsewhere meanwhile cannot move it.
/// - Such an off waits only until the file agrees with it: it is dropped the moment a
///   read of the file shows it, and all of them once a save goes through or finds
///   nothing to write. After that a hand edit of the file stands.
/// - Answering permission prompts is kept in one place only, the answering record
///   (`AnsweringRecord`). It is on for a login only while the record reads and lists
///   it, read from disk again at each use (`answeringNow`); the copy held here is for
///   Settings to show. An entry is one folder on disk, its path and its device and file
///   number at the confirmed Turn on (`AnsweringRecord.Entry`). While the record cannot be read nothing is answered, and
///   nothing but "Start a new record" (`startNewRecord`) replaces the file. Only a
///   Turn on the owner confirmed adds a login (`finished(_:ticket:)`), and Stop
///   answering or Turn off takes it out, each over the record as it is on disk then.
///   Nothing in settings.json has any say.
/// - A stop is in effect in memory at once. Until a write of it is confirmed it waits
///   in `unwritten`, is tried again at the next write, reload and quit, and is named
///   in `unsavedChanges`. It takes out the record entries it named at the press, and
///   no other (`Stop`).
/// - Automatic ending runs only while every place says on, each read at that moment:
///   the setting here, settings.json read from disk, and the record read from disk,
///   which reads and does not say off, with no off waiting (`endsLingeringProcesses`).
///   Turning it off in Settings sets the record's field as well. Turning it on in
///   Settings writes an off in the record away, then saves the on in settings.json;
///   when either write fails, the switch goes back off, settings.json is as it was
///   (off, unless it said on while only the record held ending off, which still holds
///   it), and `notice` says why. While the record cannot be read, the on is saved in
///   settings.json alone and nothing waits: the record decides once it reads.
/// - "Start a new record" leaves everything off, whatever waited before.
/// - At quit (`flush`), every difference between what Settings showed and what a
///   restart will read is named, when the owner changed anything in the window since
///   settings.json was last taken in (`unsavedChanges`).
@MainActor
public final class SettingsKeeper {
    /// A switch flipped in the app and kept in settings.json: one login of the status
    /// line or events list, or one on/off extra. A login is fixed at the action: the
    /// folder it was for, and every list entry that named that folder then
    /// (`loginSwitch`). From then on it is compared to the letter only, with no lookup
    /// on disk, so a link pointed elsewhere later cannot move it to another login.
    private enum Switch: Equatable {
        case login(ClaudeIntegration.Part, folder: String, names: [String])
        case toggle(WritableKeyPath<AppSettings, Bool>)

        /// Every on/off setting that starts or allows something; each is under `turnOn`.
        @MainActor static let toggles: [Switch] = [
            .toggle(\.extras.keepAwake),
            .toggle(\.extras.outageBadges),
            .toggle(\.apps.endLingeringProcesses),
            .toggle(\.integrations.claudeBackgroundSessions),
            .toggle(\.integrations.claudeUsageRequest)
        ]

        /// The same switch: for a login, the same list and the same folder, to the
        /// letter. Not a list entry in common: a link spelling named one folder at one
        /// action and can name another at the next, and a switch for the second must not
        /// take the place of an off waiting for the first.
        func same(_ other: Switch) -> Bool {
            guard case .login(let part, let folder, _) = self, case .login(let otherPart, let otherFolder, _) = other else { return self == other }
            return part == otherPart && folder.isExactly(otherFolder)
        }

        /// The switch as a refusal names it.
        @MainActor var name: String {
            switch self {
            case .login(let part, let folder, _): "\(part == .statusLine ? "The Claude status line" : "Claude events") for \(folder)"
            case .toggle(let path): Self.names[path] ?? "This switch"
            }
        }

        @MainActor private static let names: [WritableKeyPath<AppSettings, Bool>: String] = [
            \.extras.keepAwake: "Keep-awake",
            \.extras.outageBadges: "Outage badges",
            \.apps.endLingeringProcesses: "Automatic ending",
            \.integrations.claudeBackgroundSessions: "Claude background sessions",
            \.integrations.claudeUsageRequest: "The Claude usage request"
        ]

        func value(in settings: AppSettings) -> Bool {
            switch self {
            case .login(let part, _, let names): settings.integrations.logins(part).contains { entry in names.contains { $0.isExactly(entry) } }
            case .toggle(let path): settings[keyPath: path]
            }
        }

        /// On adds the folder unless an entry it names is there; off takes out every
        /// entry it names. To the letter, so nothing is looked up on disk.
        func apply(_ on: Bool, to settings: inout AppSettings) {
            switch self {
            case .login(let part, let folder, let names):
                var entries = settings.integrations.logins(part)
                if on {
                    if !value(in: settings) { entries.insert(folder) }
                } else {
                    entries = entries.filter { entry in !names.contains { $0.isExactly(entry) } }
                }
                settings.integrations.setLogins(part, entries)
            case .toggle(let path):
                settings[keyPath: path] = on
            }
        }
    }

    /// The login lists settings.json keeps.
    private static let listParts: [ClaudeIntegration.Part] = [.statusLine, .hooks]

    /// One Stop answering, as it was at the press: the folder the home led to then, by
    /// its own path and its device and file number. It takes out the entries with that
    /// path, whatever folder they name, and those granted for that folder, wherever their
    /// path points now, looked up on disk never again, so a link pointed elsewhere or
    /// taken away before the write cannot move it to another login, or make it look done.
    /// The home as clicked is not one of them when it is a link: an entry spelled as the
    /// link, for another folder, is that folder's leftover, with its own row (`takeOut`).
    private struct Stop: Equatable {
        let home: String
        /// The folder's own path, or the home as given when it led to no folder.
        let path: String
        /// The folder at the press; nil when there was none.
        let identity: [UInt64]?

        init(home: String) {
            self.home = home
            identity = Bridge.folderIdentity(home)
            path = identity == nil ? home : Bridge.loginFolder(home)
        }

        /// By the entry's path to the letter, so an entry whose folder is gone or was
        /// replaced is still taken out; and by the folder, whatever path it was granted
        /// under, so the folder moved back there is not answered again.
        func takesOut(_ entry: AnsweringRecord.Entry) -> Bool {
            path.isExactly(entry.folder) || entry.identity == identity
        }
    }

    /// What was turned off here and is not written to the answering record yet. It is
    /// in effect in memory at once, and goes into the record with its next write.
    /// Nothing that turns something on ever waits here.
    private struct Unwritten: Equatable {
        /// Logins stopped, each as it was at the press.
        var stops: [Stop] = []
        /// Leftover entries taken out, each exactly as Settings listed it
        /// (`takeOut(_:)`).
        var entries: [AnsweringRecord.Entry] = []
        /// Every login stopped, by Reset.
        var everyLogin = false
        /// Automatic ending turned off in Settings.
        var endingOff = false

        var isEmpty: Bool { stops.isEmpty && entries.isEmpty && !everyLogin && !endingOff }

        func apply(to record: inout AnsweringRecord) {
            if everyLogin { record.answering = [] }
            for stop in stops { record.answering = record.answering.filter { !stop.takesOut($0) } }
            record.answering = record.answering.filter { entry in !entries.contains { $0.isExactly(entry) } }
            if endingOff { record.endingOff = true }
        }

        /// What `record` already holds is done: from then on the file alone decides,
        /// so a later hand edit of it stands.
        mutating func drop(doneIn record: AnsweringRecord) {
            stops = stops.filter { stop in record.answering.contains(where: stop.takesOut) }
            entries = entries.filter { entry in record.answering.contains { $0.isExactly(entry) } }
            everyLogin = everyLogin && !record.answering.isEmpty
            endingOff = endingOff && !record.endingOff
        }
    }

    /// What the owner changed in the window since settings.json was last read with
    /// other contents, or written: each switch turned off, and whether anything else
    /// was edited. Reset counts as an edit. An off still waiting to be saved stays
    /// touched through a read. An on is never here: it is written at the flip or
    /// refused (`turnOn`).
    private struct Touched {
        var switches: [Switch] = []
        var other = false

        var any: Bool { !switches.isEmpty || other }
    }

    public let store: SettingsStore
    /// The settings in use.
    public private(set) var settings: AppSettings
    /// The file as last read or written.
    private var saved: AppSettings
    private var revision: SettingsStore.Revision
    /// Switches turned off since the last save and not yet in the file, oldest first.
    /// Only offs wait: an on is in the file before it is in `settings` (`turnOn`).
    private var pending: [Switch] = []
    private var touched = Touched()
    /// The answering record as last read or written; nil while it cannot be read.
    private var record: AnsweringRecord?
    private var unwritten = Unwritten()
    /// Stop presses, for a Turn on still on its way (`AnsweringStops`).
    public let stops = AnsweringStops()
    /// Set when the file was changed elsewhere and a change made in the window was
    /// dropped for it, or when a switch could not be turned on and why. Cleared by the
    /// next change in the window.
    public private(set) var notice: String?
    /// The settings lines of `unsavedChanges`, worked out by the last `flush`.
    private var quitLines: [String] = []
    private var recordProblem: String?
    private var saveProblem: String?

    static let changedElsewhere = "settings.json was changed outside AgentNotch, so it was read again. Your last change here was not saved."

    /// `adjust` changes the settings as read before anything else sees them, without
    /// counting as an edit; it is told whether there was a file at all.
    public init(store: SettingsStore, adjust: (inout AppSettings, _ firstLaunch: Bool) -> Void = { _, _ in }) {
        self.store = store
        let read = store.read()
        var loaded = read.settings ?? AppSettings()
        adjust(&loaded, read.revision == SettingsStore.Revision(state: .missing))
        revision = read.revision
        saved = loaded
        settings = loaded
        if read.settings == nil { saveProblem = Self.unreadable(read.revision) }
        let (record, recordRevision) = store.readAnsweringRecordRevision()
        self.record = record
        if record == nil { recordProblem = Self.recordUnreadable(recordRevision) }
        keepEndingOff()
    }

    /// Whether `settings` differ from the file as last read or written.
    public var needsSave: Bool { settings != saved }

    /// The logins answering is on for as Settings shows them: the record as last read
    /// or written, less every stop made here and not written yet. None while the
    /// record cannot be read. Nothing acts on this copy (`answeringNow`).
    public var answering: Set<AnsweringRecord.Entry> { current?.answering ?? [] }

    /// The logins answering is on for this moment: the record read from disk now,
    /// less every stop made here and not written yet. None when that read cannot read
    /// it. What the broker goes by when it holds a prompt and when it sends an answer.
    public var answeringNow: Set<AnsweringRecord.Entry> {
        guard var now = store.readAnsweringRecord() else { return [] }
        unwritten.apply(to: &now)
        return now.answering
    }

    /// Whether automatic ending runs now: the setting here on, settings.json read from
    /// disk now readable and on, the record read from disk now readable and not saying
    /// off, and no off from Settings waiting to be written. Asked where it is used,
    /// before each step that can end a process. Only reads: nothing held here changes,
    /// and with no on ever waiting (`turnOn`) there is nothing for a read to remember.
    /// A hand edit of either file to off counts at the very next use.
    public var endsLingeringProcesses: Bool {
        guard settings.apps.endLingeringProcesses, !unwritten.endingOff,
              store.read().settings?.apps.endLingeringProcesses == true,
              let now = store.readAnsweringRecord(), !now.endingOff else { return false }
        return true
    }

    /// The record as last read or written, with what waits to be written on top; nil
    /// while it cannot be read.
    private var current: AnsweringRecord? {
        guard var current = record else { return nil }
        unwritten.apply(to: &current)
        return current
    }

    /// Whether the app answers for the login at `home` now (`answeringNow`,
    /// `AnsweringRecord.lists`).
    public func answers(home: String) -> Bool {
        AnsweringRecord.lists(answeringNow, home: home)
    }

    /// Whether the answering record could be read the last time it was.
    public var recordReadable: Bool { record != nil }

    /// Why the last save, or the last write or read of the answering record, failed, in
    /// plain words, led by "Your last change was not saved." while something is still
    /// waiting to be written. Nil once both have gone through, or a clean read showed
    /// nothing left to save.
    public var problem: String? {
        let reasons = [recordProblem, saveProblem].compactMap { $0 }
        guard !reasons.isEmpty else { return nil }
        let waiting = (saveProblem != nil && needsSave) || !unwritten.isEmpty
        return ((waiting ? ["Your last change was not saved."] : []) + reasons).joined(separator: " ")
    }

    /// What a restart now would lose, one line each: the settings lines the last
    /// `flush` found (`linesLost`), then every stop made here that no write of the
    /// record has confirmed. The app asks before it quits with any.
    public var unsavedChanges: [String] {
        var lost = quitLines
        func add(_ line: String) { if !lost.contains(line) { lost.append(line) } }
        if unwritten.everyLogin { add("Answering permission prompts: stopped for every login, but after a restart it could answer again") }
        for login in unwritten.stops.map(\.home).sorted() {
            add("Answering permission prompts for \(login): stopped, but after a restart it could answer again")
        }
        for folder in unwritten.entries.map(\.folder).sorted() {
            add("Answering permission prompts for the leftover entry \(folder): taken out, but after a restart it could answer again")
        }
        return lost
    }

    /// The settings a restart would read differently from `shown`, what Settings showed
    /// as the quit began, when the owner changed anything in the window since
    /// settings.json was last taken in (`touched`), or an off for automatic ending
    /// waits for the record. Each switch and each login list entry by name with the
    /// value shown, and one line for every other setting. A restart reads settings.json
    /// as it is after the quit's read and save (`saved`), and automatic ending off
    /// while the record says off. When settings.json could not be read, what it holds
    /// is not known, so everything the owner touched is named.
    private func linesLost(shown: AppSettings, touched: Touched, fileKnown: Bool) -> [String] {
        guard touched.any || unwritten.endingOff else { return [] }
        var lost: [String] = []
        func add(_ line: String) { if !lost.contains(line) { lost.append(line) } }
        func state(_ on: Bool) -> String { on ? "on" : "off" }
        func wasTouched(_ change: Switch) -> Bool { touched.switches.contains { $0.same(change) } }
        let toggles: [(WritableKeyPath<AppSettings, Bool>, String)] = [
            (\.extras.keepAwake, "Keep the Mac awake while a session is working"),
            (\.extras.outageBadges, "Show outages on the cards"),
            (\.integrations.claudeBackgroundSessions, "Show Claude background sessions"),
            (\.integrations.claudeUsageRequest, "Ask Anthropic for Claude usage")
        ]
        for (path, name) in toggles where fileKnown ? saved[keyPath: path] != shown[keyPath: path] : wasTouched(.toggle(path)) {
            add("\(name): \(state(shown[keyPath: path]))")
        }
        let ending = \AppSettings.apps.endLingeringProcesses
        let endingUnknown = !fileKnown && (wasTouched(.toggle(ending)) || unwritten.endingOff)
        let endingInFile = endingUnknown ? !shown[keyPath: ending] : saved[keyPath: ending]
        if (endingInFile && record?.endingOff != true) != shown[keyPath: ending] {
            add("End Claude processes left behind by an editor: \(state(shown[keyPath: ending]))")
        }
        for (part, name) in [(ClaudeIntegration.Part.statusLine, "Claude status line"), (.hooks, "Claude events")] {
            let now = shown.integrations.logins(part)
            if fileKnown {
                for entry in now.symmetricDifference(saved.integrations.logins(part)).sorted() { add("\(name) for \(entry): \(state(now.contains(entry)))") }
            } else {
                for case .login(part, let folder, let names) in touched.switches {
                    add("\(name) for \(folder): \(state(Switch.login(part, folder: folder, names: names).value(in: shown)))")
                }
            }
        }
        if fileKnown ? Self.withoutSwitches(shown) != Self.withoutSwitches(saved) : touched.other { add("Other changes made in Settings") }
        return lost
    }

    // MARK: Edits

    /// An edit from the app. `automatic` is a change the app makes on its own, such
    /// as the width mirrored from the Dock: saved like any other, but dropped without
    /// a word when the file changed elsewhere. An edit can take a login out of the
    /// status line or events list, as "Reset all settings" does, but never put one in:
    /// only a finished Turn on does that (`finished`). A switch turned on is saved at
    /// once or refused (`turnOn`); every other change waits for the next save. Turning
    /// automatic ending off or on also goes to the answering record at once. Returns
    /// the settings as kept.
    @discardableResult
    public func edit(_ new: AppSettings, automatic: Bool = false) -> AppSettings {
        var kept = new
        kept.integrations.claudeStatusLine = settings.integrations.claudeStatusLine
        kept.integrations.claudeHooks = settings.integrations.claudeHooks
        for part in Self.listParts {
            let wanted = new.integrations.logins(part)
            for entry in settings.integrations.logins(part) where !wanted.contains(where: { $0.isExactly(entry) }) {
                let change = Switch.login(part, folder: entry, names: [entry])
                change.apply(false, to: &kept)
                noteOff(change)
            }
        }
        let ons = Switch.toggles.filter { $0.value(in: kept) && !$0.value(in: settings) }
        for on in ons { on.apply(false, to: &kept) }
        guard kept != settings || !ons.isEmpty else { return settings }
        let endingOff = !automatic && settings.apps.endLingeringProcesses && !kept.apps.endLingeringProcesses
        if !automatic {
            for toggle in Switch.toggles where toggle.value(in: kept) != toggle.value(in: settings) { noteOff(toggle) }
            touched.other = touched.other || Self.withoutSwitches(kept) != Self.withoutSwitches(settings)
            notice = nil
        }
        settings = kept
        if endingOff {
            unwritten.endingOff = true
            writeRecord()
        }
        keepEndingOff()
        for on in ons {
            let reason = on == .toggle(\.apps.endLingeringProcesses) ? turnEndingOn() : turnOn(on)
            if let reason { refused("\(on.name) could not be turned on: \(reason)") }
        }
        return settings
    }

    /// The owner's flip of `change` to on: settings.json read as it is on disk now, its
    /// values taking the place of what was held (`takeFromDisk`), the on put on top, and
    /// the file written right then over that very read. Nil when the file now says on;
    /// otherwise the switch is off in memory, nothing of it waits, and the reason is
    /// given in plain words. When the file changed between the read and the write it is
    /// read again and the on put over that, three times at most, so another writer's
    /// values are kept or the flip is refused, never written over. For the four toggles;
    /// a login list has its own (`turnOn(_:folder:)`).
    private func turnOn(_ change: Switch) -> String? {
        for _ in 0..<3 {
            change.apply(false, to: &settings)
            guard takeFromDisk() else { return Self.lowered(Self.unreadable(revision)) }
            // An off of it still waiting stays until the on lands: a refused on leaves
            // the switch as the owner last left it.
            guard !change.value(in: saved) else {
                pending.removeAll { $0.same(change) }
                change.apply(true, to: &settings)
                return nil
            }
            change.apply(true, to: &settings)
            do {
                revision = try store.save(settings, over: revision)
                saved = settings
                pending = []
                touched = Touched()
                saveProblem = nil
                return nil
            } catch SettingsStore.SaveError.changedOnDisk {
                continue
            } catch {
                change.apply(false, to: &settings)
                return Self.notWritten(error)
            }
        }
        change.apply(false, to: &settings)
        return Self.keptChanging
    }

    private static let keptChanging = "settings.json kept changing on disk, so it was left alone."

    /// A Turn on or Repair of the status line or events for the login folder `folder`,
    /// done only when settings.json on disk holds that folder to the letter, written or
    /// read in this very call. The file is read as it is now (`takeFromDisk`), and the
    /// list it should hold worked out from it: the folder in, and every other entry that
    /// names that folder now, another spelling or a link, out, since the owner's action
    /// is for that folder. Written over that read when the file differs, three tries at
    /// most as for any on. When it is done, an off waiting for the folder is retired; when
    /// it is not, that off is retired too and the list here is the file's again, so
    /// nothing of either waits. Nil when done; otherwise why not.
    private func turnOn(_ part: ClaudeIntegration.Part, folder: String) -> String? {
        for _ in 0..<3 {
            guard takeFromDisk() else { return refuse(part, folder: folder, Self.lowered(Self.unreadable(revision))) }
            let inFile = saved.integrations.logins(part)
            let wanted = Self.turnedOn(inFile, folder: folder)
            guard !Self.sameEntries(inFile, wanted) else {
                settleOffs(part, folder: folder)
                return nil
            }
            var next = settings
            next.integrations.setLogins(part, Self.turnedOn(settings.integrations.logins(part), folder: folder))
            do {
                revision = try store.save(next, over: revision)
                settings = next
                saved = next
                pending = []
                touched = Touched()
                saveProblem = nil
                return nil
            } catch SettingsStore.SaveError.changedOnDisk {
                continue
            } catch {
                return refuse(part, folder: folder, Self.notWritten(error))
            }
        }
        return refuse(part, folder: folder, Self.keptChanging)
    }

    /// A list as a Turn on for `folder` leaves it: every entry that names the folder now,
    /// or that Swift counts as equal to it, taken out, and the folder put in as given.
    private static func turnedOn(_ entries: Set<String>, folder: String) -> Set<String> {
        var next = entries.filter { !Bridge.namesLogin($0, folder) && $0 != folder }
        next.insert(folder)
        return next
    }

    /// The same entries, each to the letter: Swift's `==` on a set takes two spellings
    /// of one name as one.
    private static func sameEntries(_ a: Set<String>, _ b: Set<String>) -> Bool {
        a.count == b.count && a.allSatisfy { entry in b.contains { $0.isExactly(entry) } }
    }

    /// A Turn on for `folder` refused: an off waiting for that folder is retired with it,
    /// and the list here is the file's as last read, less the offs of other logins still
    /// waiting, so nothing of the on or of that off is left in memory only.
    private func refuse(_ part: ClaudeIntegration.Part, folder: String, _ reason: String) -> String {
        settleOffs(part, folder: folder, keepingOthers: true)
        return reason
    }

    /// The waiting offs of `part` after the owner's last word on `folder`: those made
    /// for that folder retired; unless `keepingOthers`, the folder's own spelling taken
    /// out of every other one, so none of them takes it out later. Then the list here is
    /// the file's as last read with the offs still waiting put back on top.
    private func settleOffs(_ part: ClaudeIntegration.Part, folder: String, keepingOthers: Bool = false) {
        func settled(_ change: Switch) -> Switch? {
            guard case .login(let listPart, let pinned, let names) = change, listPart == part else { return change }
            guard !pinned.isExactly(folder) else { return nil }
            return keepingOthers ? change : .login(part, folder: pinned, names: names.filter { !$0.isExactly(folder) })
        }
        pending = pending.compactMap(settled)
        touched.switches = touched.switches.compactMap(settled)
        var next = saved
        for change in pending { change.apply(false, to: &next) }
        settings.integrations.setLogins(part, next.integrations.logins(part))
    }

    /// A reason as the second half of a sentence.
    private static func lowered(_ text: String) -> String {
        text.prefix(1).lowercased() + text.dropFirst()
    }

    /// Why settings.json was not written, in plain words, starting lower case.
    private static func notWritten(_ error: Error) -> String {
        switch error {
        case SettingsStore.SaveError.tooLarge: "with this change settings.json would be larger than \(SettingsStore.largestFileWords), the most AgentNotch reads, so it was left as it was."
        case SettingsStore.SaveError.existingFileUnreadable: lowered(unreadableText)
        default: "settings.json could not be written (\(error.localizedDescription))."
        }
    }

    /// Automatic ending turned on in Settings: the record's off, as it is on disk now,
    /// written away first, then the on saved in settings.json (`turnOn`). When the
    /// record says off and cannot be written, nothing changes anywhere. When
    /// settings.json cannot be written, it still says off, and the record's off is put
    /// back if it can be; if not, nothing new waits, since settings.json saying off
    /// holds ending off. So a failure never writes settings.json. While the
    /// record cannot be read, settings.json alone decides here; the record holds ending
    /// off until it reads, and an off in it then turns the switch off. Nil when on;
    /// otherwise why not.
    private func turnEndingOn() -> String? {
        let offWaiting = unwritten.endingOff
        let offInRecord = store.readAnsweringRecord()?.endingOff == true
        unwritten.endingOff = false
        if !writeRecord(clearingEndingOff: true), record?.endingOff == true {
            unwritten.endingOff = offWaiting
            return recordProblem.map(Self.lowered) ?? "the answering record could not be written."
        }
        guard let reason = turnOn(.toggle(\.apps.endLingeringProcesses)) else { return nil }
        if offInRecord || offWaiting {
            unwritten.endingOff = true
            if !writeRecord() { unwritten.endingOff = offWaiting }
        }
        return reason
    }

    /// `notice` says why a switch is off, after the word that window changes were
    /// dropped when the read before it found the file changed outside.
    private func refused(_ line: String) {
        notice = notice == Self.changedElsewhere ? "\(Self.changedElsewhere) \(line)" : line
    }

    /// "Reset all settings": every setting back to its default, over settings.json as
    /// it is now, and every login taken out of the answering record with automatic
    /// ending held off, over the record as it is now.
    public func reset() {
        _ = takeFromDisk()
        edit(AppSettings())
        touched.other = true
        stops.stop()
        unwritten = Unwritten(everyLogin: true, endingOff: true)
        writeRecord()
        keepEndingOff()
    }

    /// "Stop answering" or "Turn off" for the login at `home`: every entry with the path
    /// of the folder it leads to now, or granted for that folder, fixed at the press
    /// (`Stop`). Off in memory at once, then written to the record.
    /// Nil when written; otherwise what happened, in plain words.
    @discardableResult
    public func stopAnswering(home: String) -> String? {
        stops.stop()
        unwritten.stops.append(Stop(home: home))
        guard !writeRecord() else { return nil }
        return "AgentNotch stopped answering for this login until it quits, but could not write that down, so after a restart it could answer again. \(recordProblem ?? "") Press Stop answering again once this is fixed."
    }

    /// "Stop answering" on a leftover entry Settings lists as matching no login
    /// (`AnsweringRecord.unmatched`): that one entry taken out, by its path to the letter
    /// and its device and file number, with nothing looked up on disk, so no other entry
    /// goes with it, whatever its path leads to now. Over the record as it is on disk
    /// now; until written it waits like a stop. Nil when written; otherwise what
    /// happened, in plain words.
    @discardableResult
    public func takeOut(_ entry: AnsweringRecord.Entry) -> String? {
        stops.stop()
        unwritten.entries.append(entry)
        guard !writeRecord() else { return nil }
        return "AgentNotch stopped answering for this entry until it quits, but could not write that down, so after a restart it could answer again. \(recordProblem ?? "") Press Stop answering again once this is fixed."
    }

    /// What a finished Repair or Turn off, or a Turn on of the status line or events,
    /// means for the app, when its plan changed nothing in the login's settings.json
    /// and so needed no confirmation. `login` is the login as the change was worked out
    /// for it (`ClaudeIntegration.Plan.login`). Nil when done; otherwise why not, and
    /// for a list the login is as settings.json holds it (`turnOn(_:folder:)`). Turn on
    /// for answering is refused here: it needs the confirmed change
    /// (`finished(_:ticket:)`).
    @discardableResult
    public func finished(_ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, login: ClaudeIntegration.Login, ticket: Int) -> String? {
        settle(part, action, login: login, wrote: nil, ticket: ticket)
    }

    /// What a change the owner confirmed and `ClaudeIntegration.apply` made means for
    /// the app. Nil when done; otherwise what was and was not changed.
    /// - Status line and events: the login on or off in that list of settings.json; an
    ///   on done only once the file holds its folder (`turnOn(_:folder:)`).
    /// - Answering, Turn on: the folder the sheet named, spelled as then, added to the
    ///   answering record as it is on disk now, unless the login now leads to another
    ///   folder, a stop came in since it began at `ticket` (`AnsweringStops`), or the
    ///   record cannot be read or written.
    /// - Answering, Repair: nothing. It only mended the entry in the login's
    ///   settings.json, and never changes the record.
    /// - Answering, Turn off: that folder stopped, as Stop answering, unless the login
    ///   now leads to another folder.
    @discardableResult
    public func finished(_ applied: ClaudeIntegration.Applied, ticket: Int) -> String? {
        settle(applied.part, applied.action, login: applied.login, wrote: applied.wrote, ticket: ticket)
    }

    /// `wrote` is nil when no confirmed change was made, and then answering is never
    /// turned on.
    private func settle(_ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, login: ClaudeIntegration.Login, wrote: Bool?, ticket: Int) -> String? {
        guard part == .answering else {
            guard action == .turnOn || action == .repair else {
                // The file as it is on disk now says whether this off is saved already:
                // one restored or edited since it was last read may list the login again,
                // and the off must then wait to be written, not count as done.
                _ = takeFromDisk()
                let change = loginSwitch(part, folder: login.folder)
                change.apply(false, to: &settings)
                noteOff(change)
                return nil
            }
            guard let reason = turnOn(part, folder: login.folder) else { return nil }
            let refused = "\(Switch.login(part, folder: login.folder, names: []).name) could not be turned on: \(reason)"
            guard wrote == true else { return refused }
            let written = "\(refused) Its entry was written to settings.json in \(login.folder)"
            // The row offers Repair for an entry of ours the list here does not hold
            // (`ClaudeIntegration.Installed.actions`).
            guard settings.integrations.isOn(part, home: login.folder) else {
                return "\(written), but AgentNotch does not use it until you press Repair."
            }
            return "\(written). AgentNotch's own settings.json still lists this login under another spelling, so that entry is used."
        }
        guard action == .repair || login.unchanged else { return loginMoved(action, folder: login.folder, wrote: wrote == true) }
        // The entry was written to the login's settings.json, so a refusal from here on
        // says so first.
        let written = wrote == true
        switch action {
        case .repair:
            return nil
        case .turnOff, .stopAnswering:
            let stopped = stopAnswering(home: login.folder)
            return written ? stopped.map { "The answering entry was taken out of settings.json in \(login.folder). \($0)" } : stopped
        case .turnOn:
            guard wrote != nil else {
                return "Answering is turned on only once its change is confirmed in Settings, so nothing was changed."
            }
            let entryWritten = "The answering entry was written to settings.json in \(login.folder), but"
            // A login an earlier grant still answers for is not called off: the record
            // read now decides what the message says.
            let stillAnswers = "AgentNotch still answers for this login under its earlier Turn on."
            guard stops.mayTurnOn(ticket) else {
                if answers(home: login.folder) {
                    return "\(written ? "\(entryWritten) answering" : "Answering") was stopped while this change was on its way, so this Turn on was not taken. \(stillAnswers)"
                }
                return written
                    ? "\(entryWritten) answering was stopped while this change was on its way, so AgentNotch does not answer for it. Press Turn on again to answer from the notch."
                    : "Answering was stopped while this change was on its way, so AgentNotch is still not answering. Press Turn on again to answer from the notch."
            }
            guard let entry = AnsweringRecord.Entry(login) else { return loginMoved(action, folder: login.folder, wrote: written) }
            guard writeRecord(adding: entry) else {
                if answers(home: login.folder) {
                    return "\(written ? "\(entryWritten) AgentNotch" : "AgentNotch") could not write this Turn on into its answering record. \(stillAnswers) \(recordProblem ?? "")"
                }
                return written
                    ? "\(entryWritten) AgentNotch could not write it into its answering record, so it does not answer for it. \(recordProblem ?? "")"
                    : "AgentNotch could not turn answering on, so it is still not answering for this login. \(recordProblem ?? "")"
            }
            return nil
        }
    }

    /// The status line or events switch for the login folder `folder`, fixed now: the
    /// folder, and every entry of that list that names it now, in Settings, in the file
    /// as last read and in the file on disk now. Looked up on disk here, at the owner's
    /// action, and never again (`Switch`).
    private func loginSwitch(_ part: ClaudeIntegration.Part, folder: String) -> Switch {
        let lists = ([settings, saved] + [store.read().settings].compactMap { $0 }).map { $0.integrations.logins(part) }
        var names = [folder]
        for entry in lists.flatMap({ $0 }) where Bridge.namesLogin(entry, folder) && !names.contains(where: { $0.isExactly(entry) }) {
            names.append(entry)
        }
        return .login(part, folder: folder, names: names)
    }

    /// The login leads elsewhere by the time the app's side of a change is done: what
    /// was and was not changed, by the record read now. Nothing here changes.
    private func loginMoved(_ action: ClaudeIntegration.Installed.Action, folder: String, wrote: Bool) -> String {
        let changed = "This login folder changed while the change was being made."
        guard wrote else { return ClaudeIntegration.Refusal.loginChanged.description }
        guard action == .turnOn else { return "\(changed) The answering entry was taken out of settings.json in \(folder), and nothing else was stopped." }
        return answers(home: folder)
            ? "\(changed) The answering entry was written to settings.json in \(folder), but this Turn on was not taken. AgentNotch still answers for that folder under its earlier Turn on."
            : "\(changed) The answering entry was written to settings.json in \(folder), but AgentNotch does not answer for it. Try again."
    }

    /// "Start a new record", the one way past a record that cannot be read: the file
    /// is kept beside it under a new name, and a new empty one is written with
    /// automatic ending off (`SettingsStore.startNewAnsweringRecord`). Everything is
    /// off after it, whatever waited before: what waited to be written is dropped, a
    /// Turn on on its way can no longer answer, and automatic ending is off in the
    /// settings too, to be saved. Nothing is answered until the next Turn on, and
    /// automatic ending stays off until it is turned on in Settings. A record that
    /// reads again by now is taken as it is. Nil when done; otherwise why not.
    public func startNewRecord() -> String? {
        if store.readAnsweringRecord() == nil {
            do {
                _ = try store.startNewAnsweringRecord()
            } catch {
                recordProblem = "\(Self.recordUnreadable(store.readAnsweringRecordRevision().revision)) A new record could not be started (\(error.localizedDescription))."
                return recordProblem
            }
            unwritten = Unwritten()
            stops.stop()
            settings.apps.endLingeringProcesses = false
            noteOff(.toggle(\.apps.endLingeringProcesses))
        }
        takeRecordFromDisk()
        keepEndingOff()
        return nil
    }

    /// Counts an off as touched, and keeps it until it is saved when the file does not
    /// hold it yet.
    private func noteOff(_ change: Switch) {
        if !touched.switches.contains(where: { $0.same(change) }) { touched.switches.append(change) }
        pending.removeAll { $0.same(change) }
        if change.value(in: saved) { pending.append(change) }
    }

    /// The settings less everything a switch holds, to tell whether an edit changed
    /// anything else.
    private static func withoutSwitches(_ settings: AppSettings) -> AppSettings {
        var plain = settings
        for toggle in Switch.toggles { toggle.apply(false, to: &plain) }
        plain.integrations.claudeStatusLine = []
        plain.integrations.claudeHooks = []
        return plain
    }

    /// Automatic ending is off in memory while the record says it is off, or an off
    /// from Settings waits to be written, whatever settings.json says: both are the
    /// owner's own switch, and the next save writes it to settings.json too. A record
    /// that cannot be read changes nothing here; `endsLingeringProcesses` holds it off.
    private func keepEndingOff() {
        if current?.endingOff == true || unwritten.endingOff { settings.apps.endLingeringProcesses = false }
    }

    // MARK: Answering record

    /// Reads the record as it is on disk now, puts what was turned off here and not
    /// written yet on top, then the one change asked for, and writes it if that
    /// changed anything, only over the record just read, so an entry the app did not
    /// know of stays. When the file changed between the read and the write, it is read
    /// again and the change made over that, three times at most; then the record as
    /// the other writer left it is held, unwritten to. A record that cannot be read is
    /// left alone. True when the file now holds it all; on false, what waits keeps
    /// waiting, and a Turn on, or a clearing of the record's off, is not done.
    @discardableResult
    private func writeRecord(adding entry: AnsweringRecord.Entry? = nil, clearingEndingOff: Bool = false) -> Bool {
        // A few rounds at most: only a record changing again between a read and the
        // write needs another.
        for _ in 0..<3 {
            let (read, revision) = store.readAnsweringRecordRevision()
            guard let read else {
                record = nil
                recordProblem = Self.recordUnreadable(revision)
                return false
            }
            var next = read
            unwritten.apply(to: &next)
            if let entry { next.add(entry) }
            if clearingEndingOff { next.endingOff = false }
            do {
                if next != read { try store.writeAnsweringRecord(next, over: revision) }
                record = next
                unwritten = Unwritten()
                recordProblem = nil
                return true
            } catch SettingsStore.SaveError.changedOnDisk {
                continue
            } catch {
                record = read
                unwritten.drop(doneIn: read)
                recordProblem = Self.recordUnwritable(error)
                return false
            }
        }
        // Another writer won every round: its record is the one to show, what waits
        // keeps waiting on top, and an off in it holds automatic ending off.
        holdRecordFromDisk()
        if record != nil { recordProblem = "The answering record kept changing on disk, so it was left alone for now." }
        keepEndingOff()
        return false
    }

    /// The record read again, after it changed on disk, and on every tick of the
    /// app's timer. What waits and the record now holds is done; the rest is written.
    private func takeRecordFromDisk() {
        holdRecordFromDisk()
        if record != nil, !unwritten.isEmpty { writeRecord() }
    }

    /// The record as it is on disk now taken as the one held, with no write.
    private func holdRecordFromDisk() {
        let (record, revision) = store.readAnsweringRecordRevision()
        self.record = record
        guard let record else {
            recordProblem = Self.recordUnreadable(revision)
            return
        }
        recordProblem = nil
        unwritten.drop(doneIn: record)
    }

    static let recordUnreadableText = "AgentNotch's answering record (answering.json) cannot be read, so it answers no permission prompts for any login and automatic ending does not run, whatever its setting. The file is left as it is. Press Start a new record to keep it aside under a new name and start again with everything off."

    /// Why the record cannot be read, naming the size limit when that is the reason.
    static func recordUnreadable(_ revision: SettingsStore.Revision) -> String {
        guard revision.tooLarge else { return recordUnreadableText }
        return recordUnreadableText.replacingOccurrences(of: "cannot be read,", with: "is larger than \(SettingsStore.largestFileWords), the most AgentNotch reads, so it cannot be read,")
    }

    static func recordUnwritable(_ error: Error) -> String {
        switch error {
        case SettingsStore.SaveError.tooLarge: "The answering record was not written: it would be larger than \(SettingsStore.largestFileWords), the most AgentNotch reads."
        case SettingsStore.SaveError.wouldNotReadBack: "The answering record was not written: AgentNotch could not have read it back."
        default: "The answering record could not be written (\(error.localizedDescription))."
        }
    }

    // MARK: Disk

    /// Saves now when anything changed, over the file as last read. When the file
    /// changed on disk since, it is read again instead (`takeFromDisk`), and only the
    /// offs flipped here are saved on top of it. False, with `problem` set, when it
    /// could not be written. `evenUnchanged` writes the file also when nothing changed,
    /// so there is one to show.
    @discardableResult
    public func save(evenUnchanged: Bool = false) -> Bool {
        // A few rounds at most: only a file changing again between a read and the
        // write needs another.
        for _ in 0..<3 {
            // Nothing written, so what the window changed still counts as touched: a
            // file changed outside since drops it, and says so.
            guard needsSave || evenUnchanged else {
                if !fileUnreadable { saveProblem = nil }
                pending = []
                return true
            }
            do {
                revision = try store.save(settings, over: revision)
                saved = settings
                pending = []
                touched = Touched()
                saveProblem = nil
                return true
            } catch SettingsStore.SaveError.changedOnDisk {
                guard takeFromDisk() else { return false }
            } catch SettingsStore.SaveError.existingFileUnreadable {
                // Taken in as a revision seen, like any other read (`takeFromDisk`).
                _ = takeFromDisk()
                return false
            } catch SettingsStore.SaveError.tooLarge {
                saveProblem = "settings.json was not saved: with this change it would be larger than \(SettingsStore.largestFileWords), the most AgentNotch reads, so the file was left as it was."
                return false
            } catch {
                saveProblem = "settings.json could not be written (\(error.localizedDescription))."
                return false
            }
        }
        saveProblem = "settings.json kept changing on disk, so it was left alone for now."
        return false
    }

    /// As the app quits: what Settings shows and what the owner touched are taken
    /// first, then both files are read again and what waits for either written, and
    /// then every difference a restart would read is worked out for `unsavedChanges`
    /// (`linesLost`).
    public func flush() {
        let shown = settings, owner = touched
        takeRecordFromDisk()
        let readable = takeFromDisk()
        keepEndingOff()
        if needsSave { save() }
        quitLines = linesLost(shown: shown, touched: owner, fileKnown: readable && !fileUnreadable)
    }

    /// Reads settings.json and the answering record again after either changed on
    /// disk. True when the settings or the logins answered for changed.
    @discardableResult
    public func reload() -> Bool {
        let before = (settings, answering)
        takeRecordFromDisk()
        _ = takeFromDisk()
        keepEndingOff()
        return settings != before.0 || answering != before.1
    }

    /// The answering record alone read again, as the app's timer does on every tick
    /// whatever the stamp says, so Settings shows the record as it is.
    public func reloadRecord() {
        takeRecordFromDisk()
        keepEndingOff()
    }

    /// The file's values for every setting, with the switches turned off here and not
    /// saved yet put back on top, less those the file now agrees with. Nothing changes
    /// when the file holds what was last read or written. Any other revision, also one
    /// that reads as the same settings or cannot be read at all, is a change, and each
    /// runs the second lock (`dropUnsavedOns`) before anything else. False when it
    /// cannot be read as settings: then the offs keep waiting, since the file cannot
    /// agree with them, and a save stays refused. A clean read clears an old "cannot be
    /// read", and a failed save once nothing is left to save.
    private func takeFromDisk() -> Bool {
        let read = store.read()
        let changed = read.revision != revision
        revision = read.revision
        if changed { dropUnsavedOns() }
        guard let disk = read.settings else {
            saveProblem = Self.unreadable(read.revision)
            return false
        }
        defer { if fileUnreadable || !needsSave { saveProblem = nil } }
        // Only its layout changed, such as the spacing, or `{}` written out with its
        // defaults: every edit made here stays.
        guard changed, disk != saved else { return true }
        saved = disk
        // An off the file already holds is done: from here on the file alone decides it,
        // so a later hand edit the other way stands.
        pending.removeAll { !$0.value(in: disk) }
        var next = disk
        for change in pending { change.apply(false, to: &next) }
        if touched.other { notice = Self.changedElsewhere }
        // The window now shows the file, but for the offs still put back on top.
        touched = Touched(switches: pending)
        settings = next
        keepEndingOff()
        return true
    }

    /// A second lock, which finds nothing while `turnOn` holds: every switch on here
    /// and off in `saved`, the file as last read or written, back to off, at every new
    /// revision. A list entry goes unless `saved` holds it to the letter. Other edits
    /// made here stay; `notice` says so.
    private func dropUnsavedOns() {
        var next = settings
        for toggle in Switch.toggles where toggle.value(in: settings) && !toggle.value(in: saved) {
            toggle.apply(false, to: &next)
        }
        for part in Self.listParts {
            let inFile = saved.integrations.logins(part)
            next.integrations.setLogins(part, settings.integrations.logins(part).filter { entry in inFile.contains { $0.isExactly(entry) } })
        }
        guard next != settings else { return }
        settings = next
        notice = Self.changedElsewhere
        keepEndingOff()
    }

    private static let unreadableText = "settings.json is there but cannot be read as settings (it may be half edited), so it was left alone."
    private static let tooLargeText = "settings.json is larger than \(SettingsStore.largestFileWords), the most AgentNotch reads, so it cannot be read and was left alone."

    /// Why settings.json cannot be read, naming the size limit when that is the reason.
    private static func unreadable(_ revision: SettingsStore.Revision) -> String {
        revision.tooLarge ? tooLargeText : unreadableText
    }

    /// Whether the last read found settings.json there but unreadable, so no save may
    /// go over it.
    private var fileUnreadable: Bool { saveProblem == Self.unreadableText || saveProblem == Self.tooLargeText }
}
