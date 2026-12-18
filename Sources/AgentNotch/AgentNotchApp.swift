import AppKit
import SwiftUI

@main
struct AgentNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The scene exists only so the app has one; the real window is
        // SettingsWindowController. Dropping the standard menu item stops ⌘, from
        // opening this empty one while the settings window is key.
        Settings { EmptyView() }
            .notShownAtLaunch()
            .commands { CommandGroup(replacing: .appSettings) {} }
    }
}

private extension Scene {
    /// Newer macOS shows an app's first scene when the app starts, which here is the
    /// empty stand-in. Where the system has no such setting it does not do that either.
    func notShownAtLaunch() -> some Scene {
        if #available(macOS 15.0, *) {
            return defaultLaunchBehavior(.suppressed)
        }

        return self
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let overlay = OverlayController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A settings change still waiting is written, or tried again, before the app goes.
    /// What still could not be saved is named, and the owner chooses whether to quit.
    /// Only a normal quit comes here; a crash or a forced quit does not.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let model = overlay.settingsModel
        model.flush()
        let unsaved = model.unsavedChanges
        guard !unsaved.isEmpty else { return .terminateNow }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Some changes are not saved"
        let list = unsaved.map { "- \($0)" }.joined(separator: "\n")
        alert.informativeText = "AgentNotch could not save these, so they will be lost when it quits:\n\(list)\n\n\(model.problem ?? "")"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit anyway").hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    /// A change still waiting for its short pause is written before the app goes, not
    /// lost.
    func applicationWillTerminate(_ notification: Notification) {
        overlay.settingsModel.flush()
    }

    /// Opening the app again while it runs shows Settings. With every provider off
    /// in menu bar mode there is no status item and no notch, so the app had no
    /// control left on screen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        overlay.showSettings()
        // False: AppKit's own answer to a reopen is to show a window of the app's
        // scene, which is the empty stand-in above, beside the real settings window.
        return false
    }
}
