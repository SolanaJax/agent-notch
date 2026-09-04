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
            .commands { CommandGroup(replacing: .appSettings) {} }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let overlay = OverlayController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        overlay.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
