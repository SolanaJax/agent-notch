import AgentNotchCore
import AppKit
import SwiftUI

/// The settings window. The app is an accessory with non-activating panels, so this
/// is an ordinary window the app activates itself to show.
@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show(model: OverlayController) {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Agent Notch Settings"
            window.contentViewController = NSHostingController(rootView: SettingsView(model: model, settings: model.settingsModel))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @ObservedObject var model: OverlayController
    @ObservedObject var settings: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            // Above the tabs, so a change that could not be saved is seen from any tab.
            if let problem = settings.problem {
                Text(problem)
                    .font(.callout).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            // The one way past an answering record that cannot be read. Nothing is
            // guessed: the old file is kept, and everything starts off.
            if settings.recordUnreadable {
                HStack {
                    Spacer()
                    Button("Start a new record") { settings.startNewRecord() }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if let notice = settings.notice {
                Text(notice)
                    .font(.callout).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            tabs
        }
        .frame(width: 640, height: 560)
    }

    private var tabs: some View {
        TabView {
            GeneralTab(model: model, settings: settings)
                .tabItem { Label("General", systemImage: "gearshape") }
            ProvidersTab(model: model, settings: settings)
                .tabItem { Label("Providers", systemImage: "cpu") }
            AppearanceTab(settings: settings)
                .tabItem { Label("Appearance", systemImage: "sidebar.left") }
            AppsTab(settings: settings)
                .tabItem { Label("Apps", systemImage: "macwindow") }
            ExtrasTab(model: model, settings: settings, extras: model.extras)
                .tabItem { Label("Extras", systemImage: "puzzlepiece.extension") }
            AdvancedTab(settings: settings)
                .tabItem { Label("Advanced", systemImage: "slider.horizontal.3") }
        }
    }
}

// MARK: General

private struct GeneralTab: View {
    @ObservedObject var model: OverlayController
    @ObservedObject var settings: SettingsModel

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Open at login", isOn: Binding(get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) }))
                if let error = settings.loginItemError {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Always show the notch", isOn: $settings.settings.notch.alwaysVisible)
                Text(settings.settings.notch.placement == .menuBar
                    ? "In the menu bar, an open card stays until you click it away."
                    : "The notch stays on the screen edge instead of hiding when the pointer leaves. Cards still close on their own.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Notices") {
                Toggle("When a run finishes", isOn: $settings.settings.notices.finished)
                HStack {
                    Text("Shown for")
                    Slider(value: $settings.settings.notices.finishedSeconds, in: 2...60, step: 1)
                    Text("\(Int(settings.settings.notices.finishedSeconds)) s").monospacedDigit().frame(width: 36, alignment: .trailing)
                }
                .disabled(!settings.settings.notices.finished)
                Toggle("When a run stops for your input", isOn: $settings.settings.notices.waiting)
                HStack {
                    Text("Shown for")
                    Slider(value: $settings.settings.notices.waitingSeconds, in: 2...120, step: 1)
                    Text("\(Int(settings.settings.notices.waitingSeconds)) s").monospacedDigit().frame(width: 36, alignment: .trailing)
                }
                .disabled(!settings.settings.notices.waiting)
                Toggle("When a monthly spend cap needs attention", isOn: $settings.settings.notices.spend)
                Text("For logins billed by spend: heading over the cap, 75% and 90% spent, and the cap reached. Stays until you click it.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("When a limit will run out before it resets", isOn: $settings.settings.notices.runOut)
                Text("At the rate used so far. Once per window at most, so it cannot repeat.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Play a sound", isOn: $settings.settings.notices.sound)
                Group {
                    SoundPicker(title: "Sound when a run finishes", name: $settings.settings.notices.finishedSound)
                    SoundPicker(title: "Sound when a run stops for your input", name: $settings.settings.notices.waitingSound)
                    SoundPicker(title: "Sound when a limit or spend cap needs attention", name: $settings.settings.notices.alertSound)
                }
                .disabled(!settings.settings.notices.sound)
            }
            Section("Permissions") {
                HStack {
                    Image(systemName: model.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(model.accessibilityGranted ? .green : .orange)
                    Text(model.accessibilityGranted
                        ? "Window access is granted. Sessions are matched to the exact editor or terminal window."
                        : "Window access is not granted. Sessions are still tracked; clicking one activates the owning app instead of the exact window.")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open Accessibility Settings", action: model.requestAccessibility)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Providers

/// Picking a sound plays it, so it is heard before it is needed.
private struct SoundPicker: View {
    let title: String
    @Binding var name: String
    @State private var installed: [String] = []

    var body: some View {
        Picker(title, selection: Binding(get: { name }, set: { name = $0; NSSound(named: $0)?.play() })) {
            ForEach(names, id: \.self) { Text($0).tag($0) }
        }
        .onAppear {
            let libraries = FileManager.default.urls(for: .libraryDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
            installed = NoticeSettings.soundNames(in: libraries.map { $0.appendingPathComponent("Sounds") })
        }
    }

    /// A chosen sound that is no longer installed would otherwise leave the picker blank.
    private var names: [String] { installed.contains(name) ? installed : installed + [name] }
}

private struct ProvidersTab: View {
    @ObservedObject var model: OverlayController
    @ObservedObject var settings: SettingsModel

    var body: some View {
        Form {
            ForEach(settings.plugins, id: \.id) { plugin in
                ProviderSection(plugin: plugin, model: model, settings: settings)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ProviderSection: View {
    let plugin: any ProviderPlugin
    @ObservedObject var model: OverlayController
    @ObservedObject var settings: SettingsModel
    @State private var showingNewAccount = false

    /// Reads the effective choice: until the person decides, a provider is tracked
    /// when its tool is installed. Toggling records an explicit choice.
    private var enabled: Binding<Bool> {
        Binding(get: { settings.settings.isEnabled(plugin) }, set: { on in settings.settings.update(plugin.id) { $0.enabled = on } })
    }

    private func source(_ source: SessionSource) -> Binding<Bool> {
        Binding(
            get: { settings.settings.provider(plugin.id).sources.contains(source) },
            set: { on in settings.settings.update(plugin.id) { if on { $0.sources.insert(source) } else { $0.sources.remove(source) } } }
        )
    }

    /// Every account, including hidden ones, so a hidden account can be shown again.
    private var allAccounts: [ProviderAccount] {
        var visible = settings.settings.provider(plugin.id)
        visible.hiddenAccounts = []
        return plugin.accounts(context: ProviderContext(settings: visible, thresholds: settings.settings.advanced, contextWindows: settings.contextWindows))
    }

    var body: some View {
        Section {
            Toggle("Track \(plugin.displayName)", isOn: enabled)
            HStack(spacing: 16) {
                Text("Show sessions from")
                Toggle("Editor extensions", isOn: source(.editor))
                Toggle("Terminal", isOn: source(.terminal))
                Toggle("Other", isOn: source(.unknown)).help("SDK runs and entry points this build does not recognise")
            }
            .toggleStyle(.checkbox)
            .disabled(!enabled.wrappedValue)
            accounts
        } header: {
            HStack(spacing: 8) {
                AgentBrandMark(glyph: plugin.glyphPathData, name: plugin.displayName, size: 14, color: .primary)
                Text(plugin.displayName)
            }
        }
    }

    @ViewBuilder
    private var accounts: some View {
        let list = allAccounts
        let providerSettings = settings.settings.provider(plugin.id)
        VStack(alignment: .leading, spacing: 8) {
            Text(list.count == 1 ? "Login" : "Logins").font(.headline)
            if list.isEmpty {
                Text("No login found. \(plugin.displayName) has not been used on this Mac yet, or its home is somewhere else. Add it below.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(list) { account in
                AccountRow(account: account, plugin: plugin, settings: settings)
            }
            HStack {
                Button("Add existing folder…") { addExistingHome() }
                if plugin.newAccountHome(named: "x", home: FileManager.default.homeDirectoryForCurrentUser) != nil {
                    Button("New login…") { showingNewAccount = true }
                }
                Spacer()
                if !providerSettings.extraHomes.isEmpty {
                    Text("\(providerSettings.extraHomes.count) added by path").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showingNewAccount) {
            NewAccountSheet(plugin: plugin)
        }
    }

    private func addExistingHome() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.message = "Choose the \(plugin.displayName) home directory to track."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.settings.update(plugin.id) {
            let path = url.standardizedFileURL.path
            if !$0.extraHomes.contains(path) { $0.extraHomes.append(path) }
            $0.hiddenAccounts.remove(path)
        }
    }
}

private struct AccountRow: View {
    let account: ProviderAccount
    let plugin: any ProviderPlugin
    @ObservedObject var settings: SettingsModel
    /// The field edits this copy; the setting receives the trimmed value. Writing
    /// through a trimming binding on every keystroke made spaces impossible to type.
    @State private var draft = ""

    private var name: Binding<String> {
        Binding(
            get: { settings.settings.provider(plugin.id).accountNames[account.id] ?? account.name },
            set: { value in
                settings.settings.update(plugin.id) {
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { $0.accountNames.removeValue(forKey: account.id) } else { $0.accountNames[account.id] = trimmed }
                }
            }
        )
    }

    private var shown: Binding<Bool> {
        Binding(
            get: { !settings.settings.provider(plugin.id).hiddenAccounts.contains(account.id) },
            set: { on in settings.settings.update(plugin.id) { if on { $0.hiddenAccounts.remove(account.id) } else { $0.hiddenAccounts.insert(account.id) } } }
        )
    }

    private var isExtra: Bool { settings.settings.provider(plugin.id).extraHomes.contains(account.id) }

    var body: some View {
        HStack(spacing: 10) {
            Toggle("", isOn: shown).labelsHidden().help("Show this login in the notch and cards")
            TextField("Name", text: $draft)
                .frame(width: 140)
                .onAppear { draft = name.wrappedValue }
                .onChange(of: draft) { _, value in name.wrappedValue = value }
            Text(account.home.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if isExtra {
                Button("Remove") {
                    settings.settings.update(plugin.id) { $0.extraHomes.removeAll { $0 == account.id } }
                }
                .help("Stop tracking this folder. Nothing on disk is changed.")
            }
        }
    }
}

/// Creates the directory for a new login and shows the steps the person has to do
/// themselves. The app never signs in; the provider's own CLI does that.
private struct NewAccountSheet: View {
    let plugin: any ProviderPlugin
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var created: URL?
    @State private var error: String?

    private var home: URL? {
        plugin.newAccountHome(named: name, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New \(plugin.displayName) login").font(.title2.bold())
            if let guide = home.flatMap({ plugin.newAccountGuide(name: name, accountHome: $0) }) {
                Text(guide.summary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TextField("Name, for example work or personal", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .disabled(created != nil)
                if let home {
                    Text(home.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if let created, let guide = plugin.newAccountGuide(name: name, accountHome: created) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(guide.steps.enumerated()), id: \.offset) { index, step in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(index + 1). \(step.title)").font(.headline)
                                Text(step.text).fixedSize(horizontal: false, vertical: true)
                                if let snippet = step.snippet { Snippet(text: snippet) }
                            }
                        }
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                            let done = FileManager.default.fileExists(atPath: created.appending(path: guide.completionMarker).path)
                            Label(done ? "Login detected. It is now tracked." : "Waiting for the login to complete…", systemImage: done ? "checkmark.circle.fill" : "clock")
                                .foregroundStyle(done ? .green : .secondary)
                        }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(created == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if created == nil {
                    Button("Create folder and show steps") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(home == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 560, height: created == nil ? 220 : 520)
    }

    private func create() {
        guard let home else { return }
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            created = home
            error = nil
        } catch {
            self.error = "Could not create \(home.path): \(error.localizedDescription)"
        }
    }
}

private struct Snippet: View {
    let text: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
    }
}

// MARK: Appearance

private struct AppearanceTab: View {
    @ObservedObject var settings: SettingsModel

    private var placement: NotchPlacement { settings.settings.notch.placement }
    private var isEdge: Bool { placement.isEdge }

    private var placementText: String {
        switch placement {
        case .left, .right:
            return "A slab on the screen edge with one ring per provider. Hover the edge to reveal it; hover a ring for its card."
        case .top:
            return "A bar across the top of the screen, rings side by side. On a Mac with a notch it grows out of the notch itself; hover just below it to reveal it. Elsewhere it hangs from the menu bar."
        case .menuBar:
            return "One menu bar item per provider, with the same ring. Click an item for its card; right-click for the controls."
        }
    }

    var body: some View {
        Form {
            Section("Placement") {
                Picker("Show the notch", selection: $settings.settings.notch.placement) {
                    Text("Left edge").tag(NotchPlacement.left)
                    Text("Right edge").tag(NotchPlacement.right)
                    Text("Top edge").tag(NotchPlacement.top)
                    Text("Menu bar").tag(NotchPlacement.menuBar)
                }
                .pickerStyle(.segmented)
                Text(placementText)
                    .font(.callout).foregroundStyle(.secondary)
            }
            if isEdge {
                Section(placement.isHorizontal ? "Top bar" : "Edge notch") {
                    if !placement.isHorizontal {
                        VerticalPositionControl(value: $settings.settings.notch.verticalPosition)
                    }
                    Toggle("Match the Dock's size", isOn: $settings.settings.notch.followDock)
                    HStack {
                        Text(placement.isHorizontal ? "Ring size" : "Width")
                        Slider(value: $settings.settings.notch.width, in: 40...120, step: 2)
                        Text("\(Int(settings.settings.notch.width)) pt").monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                    .disabled(settings.settings.notch.followDock)
                    Text(settings.settings.notch.followDock
                        ? (placement.isHorizontal ? "The rings are sized from the Dock's icons. Turn matching off to size them from here." : "The width follows the Dock. Turn matching off to adjust it from there.")
                        : "Turn matching on to reset the size to the Dock's.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Section("Menu bar") {
                    Toggle("Show the numbers beside each ring", isOn: $settings.settings.notch.menuBarPercentage)
                    Text("With two or three logins, each arc shows weekly usage across all models, or monthly spend for a spend-only login. If there is no weekly limit, the session window is used when available. Colours match the card's usage meters. A single ring shows the session window when available and uses colour to show where usage is heading by reset.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Exact presets, so the middle is exactly the middle, with a stepper for anyone
/// who wants it a little off. A loose slider could not be set precisely.
private struct VerticalPositionControl: View {
    @Binding var value: Double

    private enum Preset: Hashable {
        case top, middle, bottom, custom
        var value: Double? {
            switch self {
            case .top: return 0
            case .middle: return 0.5
            case .bottom: return 1
            case .custom: return nil
            }
        }
    }

    private var preset: Binding<Preset> {
        Binding(
            get: {
                switch value {
                case 0: return .top
                case 0.5: return .middle
                case 1: return .bottom
                default: return .custom
                }
            },
            set: { chosen in if let fixed = chosen.value { value = fixed } }
        )
    }

    private var percent: Binding<Int> {
        Binding(get: { Int((value * 100).rounded()) }, set: { value = Double(min(max($0, 0), 100)) / 100 })
    }

    var body: some View {
        LabeledContent("Vertical position") {
            Picker("", selection: preset) {
                Text("Top").tag(Preset.top)
                Text("Middle").tag(Preset.middle)
                Text("Bottom").tag(Preset.bottom)
                Text("Custom").tag(Preset.custom)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 280)
        }
        LabeledContent("Fine adjustment") {
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    TextField("", value: percent, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 44)
                    Stepper("", value: percent, in: 0...100).labelsHidden()
                }
                Text("% from the top").foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: Apps

private struct AppsTab: View {
    @ObservedObject var settings: SettingsModel

    private var terminals: [KnownApp] { settings.knownApps.filter { $0.kind == .terminal } }

    var body: some View {
        Form {
            Section("Editor sessions") {
                Toggle("End Claude processes left behind by an editor", isOn: $settings.settings.apps.endLingeringProcesses)
                if settings.settings.apps.endLingeringProcesses && settings.recordUnreadable {
                    Text("Held off for now: AgentNotch's answering record (answering.json) cannot be read. This setting is kept and counts again once the record can be read. Start a new record turns it off.")
                        .font(.callout).foregroundStyle(.red)
                }
                Text("The Claude extension keeps a process running for every conversation a panel has opened, until the window closes. This ends one once another has replaced it in the same window and folder, it has been idle for \(Int(settings.settings.advanced.lingeringQuiet / 60)) minutes, and the window no longer shows it. The conversation stays in the history and can be resumed.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Terminal sessions") {
                Toggle("Select the exact terminal tab when the terminal supports it", isOn: $settings.settings.apps.selectTerminalTabs)
                Text("Terminal and iTerm2 expose each tab's tty. macOS asks once for Automation permission per terminal app.")
                    .font(.callout).foregroundStyle(.secondary)
                Picker("Default terminal for sessions with no window", selection: Binding(
                    get: { settings.settings.apps.defaultTerminalBundleID ?? "" },
                    set: { settings.settings.apps.defaultTerminalBundleID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("None").tag("")
                    ForEach(terminals) { app in Text(app.name).tag(app.bundleID) }
                    // A chosen terminal removed from the list would otherwise leave
                    // the picker blank; keep it selectable so it can be changed.
                    if let chosen = settings.settings.apps.defaultTerminalBundleID, !terminals.contains(where: { $0.bundleID == chosen }) {
                        Text(chosen).tag(chosen)
                    }
                }
                Text("A session under tmux or ssh has no window this app can reach; clicking it activates this terminal instead.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                ForEach(settings.knownApps) { app in
                    KnownAppRow(app: app, settings: settings)
                }
                Button("Add application…") { addApplication() }
            } header: {
                Text("Editors and terminals")
            } footer: {
                Text("Any application that launched an agent is found through the process tree and activated, listed or not. A listed application also gets the exact window or tab.")
            }
        }
        .formStyle(.grouped)
    }

    private func addApplication() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        settings.settings.apps.additional.removeAll { $0.bundleID == id }
        settings.settings.apps.additional.append(KnownApp(bundleID: id, name: name, kind: .terminal, strategy: .activateOnly))
    }
}

private struct KnownAppRow: View {
    let app: KnownApp
    @ObservedObject var settings: SettingsModel

    private var isAdditional: Bool { settings.settings.apps.additional.contains { $0.bundleID == app.bundleID } }

    private func update(_ change: (inout KnownApp) -> Void) {
        var copy = app
        change(&copy)
        settings.settings.apps.additional.removeAll { $0.bundleID == app.bundleID }
        settings.settings.apps.additional.append(copy)
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                Text(app.bundleID).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: Binding(get: { app.kind }, set: { kind in update { $0 = KnownApp(bundleID: $0.bundleID, name: $0.name, kind: kind, strategy: $0.strategy) } })) {
                Text("Editor").tag(AppKind.editor)
                Text("Terminal").tag(AppKind.terminal)
            }
            .labelsHidden().frame(width: 100)
            Picker("", selection: Binding(get: { app.strategy }, set: { strategy in update { $0 = KnownApp(bundleID: $0.bundleID, name: $0.name, kind: $0.kind, strategy: strategy) } })) {
                Text("Document and title").tag(WindowStrategy.documentAndTitle)
                Text("Title").tag(WindowStrategy.title)
                Text("Terminal tab by tty").tag(WindowStrategy.tty)
                Text("Activate only").tag(WindowStrategy.activateOnly)
            }
            .labelsHidden().frame(width: 170)
            if isAdditional {
                Button("Remove") { settings.settings.apps.additional.removeAll { $0.bundleID == app.bundleID } }
            } else {
                Text("bundled").font(.caption).foregroundStyle(.tertiary).frame(width: 60)
            }
        }
    }
}

// MARK: Advanced

private struct AdvancedTab: View {
    @ObservedObject var settings: SettingsModel
    @State private var newModel = ""
    @State private var newWindow = ""

    private func minutes(_ keyPath: WritableKeyPath<StateThresholds, TimeInterval>) -> Binding<Double> {
        Binding(get: { settings.settings.advanced[keyPath: keyPath] / 60 }, set: { settings.settings.advanced[keyPath: keyPath] = max($0, 1) * 60 })
    }

    private func hours(_ keyPath: WritableKeyPath<StateThresholds, TimeInterval>) -> Binding<Double> {
        Binding(get: { settings.settings.advanced[keyPath: keyPath] / 3_600 }, set: { settings.settings.advanced[keyPath: keyPath] = max($0, 1) * 3_600 })
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Quiet turn stays working for") { minutesField(minutes(\.quietTurn)) }
                LabeledContent("Silent subagent is gone after") { minutesField(minutes(\.agentSilence)) }
                LabeledContent("Open command output holds for") { minutesField(minutes(\.commandHold)) }
                LabeledContent("Open call means waiting after") {
                    HStack { TextField("", value: $settings.settings.advanced.attentionAfter, format: .number).frame(width: 60); Text("s") }
                }
                LabeledContent("Idle session leaves the card after") { hoursField(hours(\.openSessionHorizon)) }
                LabeledContent("Usage endpoints asked every") { minutesField(minutes(\.usageRefresh)) }
            } header: {
                Text("Session state thresholds")
            } footer: {
                Text("The defaults come from measurements on real sessions, described in docs/architecture.md. Lower values report sessions finished sooner and risk calling a live one idle.")
            }
            Section {
                ForEach(settings.settings.models.contextWindows.keys.sorted(), id: \.self) { key in
                    HStack {
                        Text(key).font(.system(.body, design: .monospaced))
                        Spacer()
                        Text("\(settings.settings.models.contextWindows[key] ?? 0) tokens").foregroundStyle(.secondary)
                        Button("Remove") { settings.settings.models.contextWindows.removeValue(forKey: key) }
                    }
                }
                LabeledContent("Add a model") {
                    HStack(spacing: 8) {
                        TextField("", text: $newModel, prompt: Text("id contains, e.g. sonnet-5"))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .frame(width: 190)
                        TextField("", text: $newWindow, prompt: Text("1000000"))
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 90)
                        Text("tokens").foregroundStyle(.secondary)
                        Button("Add") {
                            guard let tokens = Int(newWindow.filter(\.isNumber)), !newModel.isEmpty else { return }
                            settings.settings.models.contextWindows[newModel.lowercased()] = tokens
                            newModel = ""
                            newWindow = ""
                        }
                        .disabled(newModel.trimmingCharacters(in: .whitespaces).isEmpty || Int(newWindow.filter(\.isNumber)) == nil)
                    }
                }
            } header: {
                Text("Model context windows")
            } footer: {
                Text("Transcripts record the model but not its context size. Unlisted models are assumed to have 200k tokens; a session that has used more is shown against 1M.")
            }
            Section("Files") {
                LabeledContent("Settings file") {
                    Text(settings.store.settingsURL.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
                HStack {
                    Button("Reveal in Finder", action: settings.revealSettingsFile)
                    Button("Reload from disk", action: settings.reloadFromDisk)
                    Spacer()
                    Button("Reset all settings", role: .destructive, action: settings.reset)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func minutesField(_ binding: Binding<Double>) -> some View {
        HStack { TextField("", value: binding, format: .number).frame(width: 60); Text("min") }
    }

    private func hoursField(_ binding: Binding<Double>) -> some View {
        HStack { TextField("", value: binding, format: .number).frame(width: 60); Text("h") }
    }
}
