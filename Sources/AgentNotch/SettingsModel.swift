import AgentNotchCore
import AppKit
import Combine
import ServiceManagement

/// The settings as the UI edits them, written to disk shortly after each change
/// and reloaded when the file changes on disk. The rules for both, and for stopping
/// answering, are `SettingsKeeper`'s, in the core where the self-test checks them.
@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            guard settings != keeper.settings else { return }
            keeper.edit(settings)
            sync()
            scheduleSave()
        }
    }
    /// The two override files, read when their stamp changes rather than on every
    /// scan; each scan used to decode both from disk on the main thread.
    private var fileContextWindows: [String: Int] = [:]
    private var fileKnownApps: [KnownApp] = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginItemError: String?
    /// Why the settings, or the answering record, could not be saved or read.
    @Published private(set) var problem: String?
    /// The file was changed elsewhere and the last change made here was not saved.
    @Published private(set) var notice: String?
    /// The logins answering is on for, as Settings shows them (`SettingsKeeper.answering`).
    @Published private(set) var answering: Set<AnsweringRecord.Entry> = []
    /// The answering record cannot be read, so nothing is answered until it reads
    /// again or "Start a new record" is pressed.
    @Published private(set) var recordUnreadable = false

    let keeper: SettingsKeeper
    var store: SettingsStore { keeper.store }
    private var lastStamp: String
    private var saveTask: Task<Void, Never>?

    init(store: SettingsStore = SettingsStore()) {
        // First launch, no file yet: a Dock on the left means the notch goes right, so
        // the two do not share an edge.
        keeper = SettingsKeeper(store: store) { settings, firstLaunch in
            if firstLaunch, UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") == "left" {
                settings.notch.placement = .right
            }
        }
        settings = keeper.settings
        lastStamp = store.stamp()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        reloadOverrideFiles()
        sync()
    }

    var plugins: [any ProviderPlugin] { ProviderRegistry.builtIn }
    var contextWindows: [String: Int] { SettingsStore.modelContextWindows(file: fileContextWindows, settings: settings) }
    var knownApps: [KnownApp] { SettingsStore.knownApps(file: fileKnownApps, settings: settings) }

    private func reloadOverrideFiles() {
        fileContextWindows = store.fileModelContextWindows()
        fileKnownApps = store.fileKnownApps()
    }

    /// Picks up a hand edit of the JSON files. Called on the scan timer, every 20
    /// seconds. The app's own saves move the stamp too and are read back here once,
    /// so an override file edited at the moment of a save is not missed. The answering
    /// record is read on every call whatever the stamp says, so Settings shows it as it
    /// is; what acts on it reads it again itself (`SettingsKeeper.answeringNow`).
    func reloadIfChanged() {
        guard store.stamp() != lastStamp else {
            keeper.reloadRecord()
            sync()
            if keeper.needsSave { scheduleSave() }
            return
        }
        reloadFromDisk()
    }

    /// "Reload from disk": every file read again, whether or not its stamp moved.
    func reloadFromDisk() {
        lastStamp = store.stamp()
        reloadOverrideFiles()
        keeper.reload()
        sync()
        if keeper.needsSave { scheduleSave() }
    }

    /// The keeper's state, for the window.
    private func sync() {
        if settings != keeper.settings { settings = keeper.settings }
        if problem != keeper.problem { problem = keeper.problem }
        if notice != keeper.notice { notice = keeper.notice }
        if answering != keeper.answering { answering = keeper.answering }
        if recordUnreadable == keeper.recordReadable { recordUnreadable = !keeper.recordReadable }
    }

    /// A change the app makes on its own (the width mirrored from the Dock, the
    /// welcome flag): saved like any other, but dropped without a word when the file
    /// changed elsewhere.
    func setAutomatically(_ change: (inout AppSettings) -> Void) {
        var next = keeper.settings
        change(&next)
        guard next != keeper.settings else { return }
        keeper.edit(next, automatic: true)
        sync()
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    private func saveNow(evenUnchanged: Bool = false) {
        saveTask?.cancel()
        saveTask = nil
        if !keeper.save(evenUnchanged: evenUnchanged) { NSLog("AgentNotch: could not save settings: \(keeper.problem ?? "unknown")") }
        sync()
    }

    /// Writes a change still waiting for its pause, and tries again what could not be
    /// written before, as the app quits.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        keeper.flush()
        sync()
    }

    /// Whether automatic ending runs now (`SettingsKeeper.endsLingeringProcesses`):
    /// the setting here, settings.json and the answering record, both read from disk
    /// now, all say on.
    var endsLingeringProcesses: Bool { keeper.endsLingeringProcesses }

    /// The logins answering is on for this moment, the record read from disk now
    /// (`SettingsKeeper.answeringNow`).
    var answeringNow: Set<AnsweringRecord.Entry> { keeper.answeringNow }

    /// What quitting now would lose (`SettingsKeeper.unsavedChanges`).
    var unsavedChanges: [String] { keeper.unsavedChanges }

    /// "Reset all settings", over the file as it is now (`SettingsKeeper.reset`).
    func reset() {
        keeper.reset()
        sync()
        if keeper.needsSave { scheduleSave() }
    }

    /// "Stop answering" and "Turn off" for a login: at once in memory, then written to
    /// the answering record (`SettingsKeeper.stopAnswering`). Nil when written;
    /// otherwise what happened.
    @discardableResult
    func stopAnswering(home: String) -> String? {
        let outcome = keeper.stopAnswering(home: home)
        sync()
        return outcome
    }

    /// "Stop answering" on a leftover entry that matches no login: that one entry taken
    /// out (`SettingsKeeper.takeOut`). Nil when written; otherwise what happened.
    @discardableResult
    func takeOut(_ entry: AnsweringRecord.Entry) -> String? {
        let outcome = keeper.takeOut(entry)
        sync()
        return outcome
    }

    /// Taken when a Turn on starts (`AnsweringStops.ticket`).
    var answeringTicket: Int { keeper.stops.ticket }

    /// What a Turn on, Repair or Turn off that changed nothing in the login's settings
    /// means for the app (`SettingsKeeper.finished`). Nil when done; otherwise why not.
    func finished(_ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, login: ClaudeIntegration.Login, ticket: Int) -> String? {
        let outcome = keeper.finished(part, action, login: login, ticket: ticket)
        sync()
        if keeper.needsSave { scheduleSave() }
        return outcome
    }

    /// What a change confirmed in the sheet and made means for the app; the only way
    /// answering is turned on (`SettingsKeeper.finished(_:ticket:)`).
    func finished(_ applied: ClaudeIntegration.Applied, ticket: Int) -> String? {
        let outcome = keeper.finished(applied, ticket: ticket)
        sync()
        if keeper.needsSave { scheduleSave() }
        return outcome
    }

    /// "Start a new record" (`SettingsKeeper.startNewRecord`). Nil when done.
    @discardableResult
    func startNewRecord() -> String? {
        let outcome = keeper.startNewRecord()
        sync()
        if keeper.needsSave { scheduleSave() }
        return outcome
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginItemError = nil
        } catch {
            // Running from `swift run` or a stray binary has no bundle to register.
            loginItemError = "Could not change the login item: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func revealSettingsFile() {
        if !FileManager.default.fileExists(atPath: store.settingsURL.path) { saveNow(evenUnchanged: true) }
        NSWorkspace.shared.activateFileViewerSelecting([store.settingsURL])
    }
}
