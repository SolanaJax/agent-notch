import AgentNotchCore
import AppKit
import ApplicationServices

/// A running application, reduced to the fields window enumeration needs. The app
/// list is read on the main actor, where AppKit wants it; the AX IPC that follows
/// runs on a worker thread with these refs.
struct HostAppRef: Sendable, Hashable {
    let processIdentifier: pid_t
    let bundleIdentifier: String
    let applicationName: String
}

/// Finds and raises the window a session runs in.
///
/// Strategies, in order: the window the scan already matched by document or title;
/// the terminal tab whose tty is the agent process's, where the terminal can be
/// scripted; the application that owns the agent process, found by walking parent
/// pids, which works for any editor or terminal without a list; and for a terminal
/// session with no reachable window, the default terminal from settings.
enum WorkspaceFocuser {
    /// Thread-safe by contract, so the scan path can ask off the main actor.
    static func accessibilityAllowed(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Running applications on the known-apps list, as refs safe for a worker thread.
    @MainActor
    static func appRefs(knownApps: [KnownApp]) -> [HostAppRef] {
        let known = Set(knownApps.map(\.bundleID))
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier, known.contains(id) else { return nil }
            return HostAppRef(processIdentifier: app.processIdentifier, bundleIdentifier: id, applicationName: app.localizedName ?? id)
        }
    }

    /// A live snapshot of open windows. Each AX read is a blocking IPC round-trip
    /// into the application, so callers run this off the main actor.
    static func openWindows(apps: [HostAppRef]) -> [HostWindow] {
        apps.flatMap { app -> [HostWindow] in
            windows(of: app.processIdentifier).compactMap { window in
                let snapshot = snapshot(for: window, app: app)
                return snapshot.title.isEmpty ? nil : snapshot
            }
        }
    }

    /// What a click managed to do. Raising the exact window needs Accessibility;
    /// everything else only brings an application forward, which is invisible when
    /// that application is already frontmost.
    enum Outcome { case raisedWindow, activatedApplication, nothing }

    @MainActor
    @discardableResult
    static func focus(_ session: AgentSession, table: ProcessTable?, knownApps: [KnownApp], apps: AppsSettings) -> Outcome {
        if let window = session.window, raise(window) { return .raisedWindow }
        let process = table?.process(for: session)
        if let process, focusOwner(of: process, knownApps: knownApps, apps: apps) { return .activatedApplication }
        if session.source == .terminal, let bundleID = apps.defaultTerminalBundleID,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            activate(app)
            return .activatedApplication
        }
        if session.source == .editor {
            openEditorFallback(session.cwd, knownApps: knownApps)
            return .activatedApplication
        }
        return .nothing
    }

    /// Where the person is looking relative to a session. `.window` only when the scan
    /// matched the session's window and that window is the focused one of the app in
    /// front, which takes Accessibility. `.application` when the app the session runs
    /// in is in front but which window or tab is showing is not known. `.unknown` when
    /// nothing is in front, or the session has neither a matched window nor a process
    /// known for certain to be its own (`ApprovalGate.process`) to place it by. One
    /// short AX read of the frontmost app, with a quarter-second limit, off the main
    /// actor: it is blocking IPC into another app.
    @MainActor
    static func front(of session: AgentSession, process: AgentProcess?) async -> ApprovalGate.Front {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .unknown }
        let pid = app.processIdentifier
        let window = session.window
        return await Task.detached(priority: .userInitiated) { () -> ApprovalGate.Front in
            if let window, pid_t(window.processIdentifier) == pid {
                return focusedWindowIs(window, pid: pid) ? .window : .application
            }
            if let process {
                return ApprovalGate.front(ancestry: ProcessInfoReader.ancestry(of: process.pid), frontmost: pid)
            }
            // A matched window in another app could still be the wrong window when
            // the session's own process is not known for certain: it may run in the
            // app in front. With nothing certain to tell by, it is not known.
            return .unknown
        }.value
    }

    private static func focusedWindowIs(_ target: HostWindow, pid: pid_t) -> Bool {
        guard accessibilityAllowed() else { return false }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &result) == .success,
              let value = result, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let window = value as! AXUIElement
        return (stringAttribute(kAXTitleAttribute, of: window) ?? "") == target.title
            && stringAttribute(kAXDocumentAttribute, of: window) == target.documentURL
    }

    @MainActor
    private static func activate(_ app: NSRunningApplication) {
        app.activate()
    }

    /// Raises one specific window. Order matters: raising first, then claiming main
    /// and focus, then making the application frontmost, is what actually moves a
    /// window forward when its app is already active.
    @MainActor
    private static func raise(_ target: HostWindow) -> Bool {
        guard accessibilityAllowed() else { return false }
        let pid = pid_t(target.processIdentifier)
        let element = AXUIElementCreateApplication(pid)
        for window in windows(of: pid) {
            let title = stringAttribute(kAXTitleAttribute, of: window) ?? ""
            let document = stringAttribute(kAXDocumentAttribute, of: window)
            guard title == target.title, document == target.documentURL else { continue }
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if let app = NSRunningApplication(processIdentifier: pid) { activate(app) }
            var raised: CFTypeRef?
            let isMain = AXUIElementCopyAttributeValue(window, kAXMainAttribute as CFString, &raised) == .success && (raised as? Bool) == true
            return isMain
        }
        return false
    }

    /// The GUI application the agent process descends from. The VS Code extension's
    /// agent descends from Code, a terminal's from the terminal, so this needs no
    /// bundle-id list. A terminal that can be scripted also gets its exact tab.
    @MainActor
    private static func focusOwner(of process: AgentProcess, knownApps: [KnownApp], apps: AppsSettings) -> Bool {
        for pid in ProcessInfoReader.ancestors(of: process.pid) {
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { continue }
            let known = app.bundleIdentifier.flatMap { KnownApps.app(for: $0, in: knownApps) }
            if apps.selectTerminalTabs, known?.strategy == .tty, let tty = process.tty, let bundleID = app.bundleIdentifier,
               let script = tabSelectionScript(bundleID: bundleID, tty: tty) {
                // Off the main thread: the script walks every tab, blocks on the
                // Automation consent dialog the first time, and a busy terminal can
                // take seconds to answer. The app comes forward either way.
                // On a plain dispatch thread rather than the cooperative pool: the
                // wait can outlast the consent dialog, and the pool is core-count wide.
                DispatchQueue.global(qos: .userInitiated).async { runAppleScript(script) }
            }
            activate(app)
            return true
        }
        return false
    }

    /// A script that selects the tab whose tty matches, for terminals that expose
    /// it through Apple Events. Nil for terminals that do not.
    private static func tabSelectionScript(bundleID: String, tty: String) -> String? {
        switch bundleID {
        case "com.apple.Terminal":
            return """
            with timeout of 3 seconds
                tell application "Terminal"
                    repeat with w in windows
                        repeat with t in tabs of w
                            if tty of t is "\(tty)" then
                                set selected of t to true
                                set index of w to 1
                                return true
                            end if
                        end repeat
                    end repeat
                end tell
            end timeout
            return false
            """
        case "com.googlecode.iterm2":
            return """
            with timeout of 3 seconds
                tell application "iTerm2"
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                if tty of s is "\(tty)" then
                                    select t
                                    select s
                                    return true
                                end if
                            end repeat
                        end repeat
                    end repeat
                end tell
            end timeout
            return false
            """
        default:
            return nil
        }
    }

    /// Runs a script through `osascript`, which is safe off the main thread. The
    /// Automation prompt, if any, is attributed to this app as the responsible process.
    nonisolated private static func runAppleScript(_ script: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }

    private static func windows(of pid: pid_t) -> [AXUIElement] {
        let element = AXUIElementCreateApplication(pid)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &result) == .success,
              let windows = result as? [AXUIElement] else { return [] }
        return windows
    }

    private static func snapshot(for element: AXUIElement, app: HostAppRef) -> HostWindow {
        let title = stringAttribute(kAXTitleAttribute, of: element) ?? ""
        let documentURL = stringAttribute(kAXDocumentAttribute, of: element)
        return HostWindow(
            id: "\(app.bundleIdentifier):\(app.processIdentifier):\(title):\(documentURL ?? "")",
            applicationName: app.applicationName,
            bundleIdentifier: app.bundleIdentifier,
            processIdentifier: Int32(app.processIdentifier),
            title: title,
            documentURL: documentURL
        )
    }

    private static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result as? String
    }

    /// Opens the folder in a running editor that has a URL scheme, preferring one
    /// that is already running. Nothing is launched if no listed editor is running.
    @MainActor
    private static func openEditorFallback(_ cwd: String, knownApps: [KnownApp]) {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        guard let editor = knownApps.first(where: { $0.kind == .editor && $0.urlScheme != nil && running.contains($0.bundleID) }),
              let scheme = editor.urlScheme else { return }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "file"
        components.path = cwd
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}
