import AgentNotchCore
import AppKit
import Combine
import ServiceManagement

/// The settings as the UI edits them, written to disk shortly after each change
/// and reloaded when the file changes on disk.
@MainActor
final class SettingsModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet { if settings != lastSaved { scheduleSave() } }
    }
    /// The two override files, read when their stamp changes rather than on every
    /// scan; each scan used to decode both from disk on the main thread.
    private var fileContextWindows: [String: Int] = [:]
    private var fileKnownApps: [KnownApp] = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginItemError: String?

    let store: SettingsStore
    private var lastSaved: AppSettings
    private var lastStamp: String
    private var saveTask: Task<Void, Never>?

    init(store: SettingsStore = SettingsStore()) {
        self.store = store
        var loaded = store.load()
        // First launch, no file yet: a Dock on the left means the notch goes right, so
        // the two do not share an edge.
        if !FileManager.default.fileExists(atPath: store.settingsURL.path),
           UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") == "left" {
            loaded.notch.placement = .right
        }
        settings = loaded
        lastSaved = loaded
        lastStamp = store.stamp()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        reloadOverrideFiles()
    }

    var plugins: [any ProviderPlugin] { ProviderRegistry.builtIn }
    var contextWindows: [String: Int] { SettingsStore.modelContextWindows(file: fileContextWindows, settings: settings) }
    var knownApps: [KnownApp] { SettingsStore.knownApps(file: fileKnownApps, settings: settings) }

    private func reloadOverrideFiles() {
        fileContextWindows = store.fileModelContextWindows()
        fileKnownApps = store.fileKnownApps()
    }

    /// Picks up a hand edit of the JSON files. Called on the scan timer.
    func reloadIfChanged() {
        let stamp = store.stamp()
        guard stamp != lastStamp else { return }
        lastStamp = stamp
        reloadOverrideFiles()
        guard let loaded = store.loadIfValid() else {
            NSLog("AgentNotch: settings.json does not parse; keeping the current settings")
            return
        }
        guard loaded != settings else { return }
        lastSaved = loaded
        settings = loaded
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            do {
                try store.save(settings)
                lastSaved = settings
                lastStamp = store.stamp()
            } catch {
                NSLog("AgentNotch: could not save settings: \(error)")
            }
        }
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
        if !FileManager.default.fileExists(atPath: store.settingsURL.path) { try? store.save(settings) }
        NSWorkspace.shared.activateFileViewerSelecting([store.settingsURL])
    }
}
