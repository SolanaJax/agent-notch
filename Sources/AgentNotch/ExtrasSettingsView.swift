import AgentNotchBridgeKit
import AgentNotchCore
import SwiftUI

/// Settings for the opt-in Claude sources. Each change to a login's settings is shown
/// in full before it is made, and nothing here runs or writes until a button is
/// pressed.
struct ExtrasTab: View {
    @ObservedObject var model: OverlayController
    @ObservedObject var settings: SettingsModel
    @ObservedObject var extras: ClaudeExtras
    @State private var installed: [String: ClaudeIntegration.Installed] = [:]
    @State private var pending: PendingChange?
    @State private var working = false
    @State private var message: String?

    private var accounts: [ProviderAccount] {
        model.snapshot.accounts.filter { $0.providerID == "claude" }
    }

    var body: some View {
        Form {
            Section {
                Text("Off unless you turn them on. Each one adds an entry to that login's settings.json, after showing you the exact change. A copy of the file is kept beside it, and turning it off takes out exactly what was added.")
                    .font(.callout).foregroundStyle(.secondary)
                if accounts.isEmpty {
                    Text("No Claude login found. Turn on Claude in Providers first.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(accounts) { account in
                    LoginRows(
                        account: account,
                        installed: installed[account.home.path] ?? ClaudeIntegration.Installed(),
                        settings: settings.settings.integrations,
                        answering: settings.answering,
                        extras: extras,
                        working: working,
                        act: { part, action in start(part, action, account: account) },
                        stopAnswering: { stopAnswering(home: account.home.path, name: account.name) }
                    )
                }
                // A saved login whose folder was moved away, is gone, or has another
                // folder in its place answers nothing, but stays listed here so it can
                // still be taken out.
                ForEach(AnsweringRecord.unmatched(settings.answering, homes: accounts.map(\.home.path)), id: \.self) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Answering is still on for a folder no Claude login here uses")
                            Text(entry.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Stop answering") { takeOut(entry) }
                    }
                }
                if let problem = extras.listenerProblem {
                    Text(problem).font(.callout).foregroundStyle(.red)
                }
                if let message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Claude status line and events")
            } footer: {
                Text("The status line gives the real context size, the session's name and model, and the 5-hour and weekly limits. The events say exactly when Claude starts, waits for you, finishes or fails, and why it failed. Neither ever sends your prompts or Claude's replies. Answering is the one part that shows what Claude wants to do (the tool and the command or file), kept in memory only while the prompt is open.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show Claude background sessions", isOn: $settings.settings.integrations.claudeBackgroundSessions)
                Text("Runs \"claude agents --json --all\" for each login every 30 seconds. It only lists sessions; it changes nothing.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Claude background sessions")
            }
            Section {
                Toggle("Ask Anthropic for Claude usage", isOn: $settings.settings.integrations.claudeUsageRequest)
                Text("Every few minutes, reads the sign-in token Claude Code stored for each login and asks api.anthropic.com for that login's usage. That adds the per-model weekly limits, and the monthly spend of an Enterprise seat, and works with no session open. A token read from the keychain is copied to a keychain item of the app's own, so macOS does not ask each time. Turning this off deletes every such copy.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Anthropic says this sign-in is for Claude Code and its own apps, so using it here may be against their terms. That is why it is off unless you turn it on. Off, the 5-hour and weekly limits come from the status line above, and no token is read.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Claude usage request")
            }
            Section {
                Toggle("Keep the Mac awake while a session is working", isOn: $settings.settings.extras.keepAwake)
                Text("Stops the Mac from going to sleep on its own while any session is working. The screen can still turn off, and closing the lid still puts the Mac to sleep.")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Show outages on the cards", isOn: $settings.settings.extras.outageBadges)
                Text("Every 10 minutes, asks the public status pages of Anthropic and OpenAI whether Claude Code or Codex is having problems, and marks the card if so. The request carries no account or sign-in. Cursor has no status page the app can read, so it gets no mark.")
                    .font(.callout).foregroundStyle(.secondary)
            } header: {
                Text("Small extras")
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .sheet(item: $pending) { change in
            PreviewSheet(change: change, confirm: { apply(change) }, cancel: {
                pending = nil
                working = false
            })
        }
    }

    /// Reads each login's settings for our entries: only while this tab is open, and
    /// only to show what is there. Off the main thread, since a settings file can sit
    /// on a slow or network disk.
    private func reload() {
        let homes = accounts.map(\.home)
        Task {
            let found = await Task.detached {
                Dictionary(homes.map { ($0.path, ClaudeIntegration.installed(home: $0)) }, uniquingKeysWith: { first, _ in first })
            }.value
            installed = found
            extras.noteInstalled(found)
        }
    }

    /// Stops the app answering for a login at once, whatever its settings.json says:
    /// held prompts are let go (`ClaudeExtras.sync`), and any that come later get no
    /// decision, so Claude Code goes on as it would without the hook. Written to the
    /// answering record at once (`SettingsKeeper.stopAnswering`).
    private func stopAnswering(home: String, name: String) {
        let unsaved = settings.stopAnswering(home: home)
        message = unsaved ?? "AgentNotch no longer answers for \(name). Its entry in settings.json is still there, so Claude Code still runs it, but it decides nothing and Claude Code goes on as it would without it. Take it out by hand to remove it."
    }

    /// Takes out one leftover entry, exactly as listed, and no other
    /// (`SettingsKeeper.takeOut`): its path may lead to another login now.
    private func takeOut(_ entry: AnsweringRecord.Entry) {
        message = settings.takeOut(entry) ?? "AgentNotch no longer answers for the leftover entry \(entry.folder). No other login was changed."
    }

    private func start(_ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, account: ProviderAccount) {
        message = nil
        let turnOn = action != .turnOff
        // The login as clicked, taken before anything is awaited: the plan, the change
        // and the grant all go by this one, and refuse once the path leads elsewhere.
        let login = ClaudeIntegration.Login(home: account.home.path)
        // Turning answering off stops the app answering first, before and whatever
        // happens to the file: that part needs no edit to Claude's settings.
        var unsaved: String?
        if part == .answering, !turnOn {
            unsaved = settings.stopAnswering(home: account.home.path)
        }
        // Refused before anything in the login's settings is changed: answering is
        // turned on only in a record that can be read.
        if part == .answering, action == .turnOn, settings.recordUnreadable {
            message = "Answering can't be turned on while AgentNotch's answering record cannot be read. Press Start a new record at the top of Settings first."
            return
        }
        // Taken before anything is awaited: a stop pressed from here on means this
        // change can no longer turn answering on.
        let ticket = settings.answeringTicket
        working = true
        let home = account.home
        let name = account.name
        let bridge = ClaudeExtras.bridgePath
        // The app's other logins: a settings file one of them shares is refused, since
        // what is written there would speak for both.
        let otherHomes = accounts.map(\.home).filter { $0.path != home.path }
        // The buttons stay disabled until the file operation is done or the preview is
        // cancelled, so two changes to one file never run at once.
        Task {
            var previewing = false
            defer { if !previewing { working = false } }
            do {
                // The events and answering depend on the version, and only they ask for it.
                let version = turnOn && part != .statusLine ? await Self.claudeVersion(home: home) : nil
                let plan = try await Task.detached {
                    turnOn
                        ? try ClaudeIntegration.installPlan(part, login: login, bridge: bridge, version: version, otherHomes: otherHomes, action: action)
                        : try ClaudeIntegration.uninstallPlan(part, login: login)
                }.value
                // Turn on for answering always asks, also with nothing to change in the
                // file: the sheet names the folder it will answer for.
                if plan.needsConfirmation {
                    previewing = true
                    pending = PendingChange(name: name, part: part, action: action, plan: plan, ticket: ticket)
                } else {
                    message = settings.finished(part, action, login: plan.login, ticket: ticket).map { Self.stoppedFirst(part, action, name: name, $0) }
                        ?? "Nothing in \(name)'s settings needed changing."
                    reload()
                }
            } catch {
                let why = (error as? ClaudeIntegration.Refusal)?.description ?? error.localizedDescription
                message = part == .answering && !turnOn ? unsaved ?? Self.stoppedFirst(part, action, name: name, why) : why
                reload()
            }
        }
    }

    private func apply(_ change: PendingChange) {
        pending = nil
        let plan = change.plan
        Task {
            defer { working = false }
            do {
                let applied = try await Task.detached { try ClaudeIntegration.apply(plan) }.value
                message = settings.finished(applied, ticket: change.ticket).map { Self.stoppedFirst(change.part, change.action, name: change.name, $0) }
                    ?? (change.turnOn ? "Done. It starts with the next Claude session in \(change.name)." : "Done. \(change.name)'s settings are back as they were.")
            } catch {
                let why = (error as? ClaudeIntegration.Refusal)?.description ?? error.localizedDescription
                message = Self.stoppedFirst(change.part, change.action, name: change.name, why)
            }
            reload()
        }
    }

    /// Turn off for answering stops the app at the click, before anything else, so a
    /// later refusal says that first.
    private static func stoppedFirst(_ part: ClaudeIntegration.Part, _ action: ClaudeIntegration.Installed.Action, name: String, _ why: String) -> String {
        guard part == .answering, action == .turnOff else { return why }
        return "AgentNotch stopped answering for \(name) when you clicked Turn off. Apart from that stop: \(why)"
    }

    /// `claude --version`, read-only, so events a version does not know are left out.
    private static func claudeVersion(home: URL) async -> ClaudeIntegration.Version? {
        guard let executable = await Task.detached(operation: { ClaudeAgentList.findExecutable() }).value else { return nil }
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        guard let data = await ClaudeAgentList.run(executable, arguments: ["--version"], home: home, defaultHome: defaultHome) else { return nil }
        return ClaudeIntegration.Version(String(decoding: data, as: UTF8.self))
    }
}

struct PendingChange: Identifiable {
    let id = UUID()
    let name: String
    let part: ClaudeIntegration.Part
    let action: ClaudeIntegration.Installed.Action
    let plan: ClaudeIntegration.Plan
    /// `AnsweringStops.ticket` when the change was started.
    let ticket: Int

    var turnOn: Bool { action != .turnOff }
}

private struct LoginRows: View {
    let account: ProviderAccount
    let installed: ClaudeIntegration.Installed
    let settings: IntegrationSettings
    /// The logins answering is on for (`SettingsKeeper.answering`).
    let answering: Set<AnsweringRecord.Entry>
    @ObservedObject var extras: ClaudeExtras
    let working: Bool
    let act: (ClaudeIntegration.Part, ClaudeIntegration.Installed.Action) -> Void
    let stopAnswering: () -> Void

    /// Worked out when the file was read, off the main thread, not while drawing.
    private var helpersMissing: Bool { installed.helpersMissing }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(account.name).font(.headline)
                Text(account.home.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let problem = installed.problem {
                Text(problem).font(.callout).foregroundStyle(.red)
            }
            row(.statusLine, title: "Status line", kind: .statusline)
            row(.hooks, title: "Lifecycle events", kind: .hook)
            row(.answering, title: "Answer permission prompts from the notch", kind: .hook)
            Text("When Claude asks permission and its window is not in front, the notch shows what it wants to do, with Allow once, Always allow, Deny and Answer in Claude. This one answers Claude for you, so it is a separate step. File changes, and anything too long to show in full, are left to Claude. With no answer in a minute, AgentNotch gives no answer and Claude Code goes on as it would without it. Questions and plans are always answered in Claude; the notch only points you there.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func row(_ part: ClaudeIntegration.Part, title: String, kind: Bridge.Kind) -> some View {
        let state = installed.state(part)
        let answeringHere = part == .answering && isOn(.answering)
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(status(part, state: state, kind: kind)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            // While the app answers for this login, "Stop answering" is always there,
            // whatever the file holds: it needs no edit to Claude's settings.
            ForEach(installed.actions(for: part, answeringOn: answeringHere, needsRepair: needsRepair(part)), id: \.self) { action in
                switch action {
                case .turnOn: Button("Turn on") { act(part, .turnOn) }.disabled(working)
                case .repair: Button("Repair") { act(part, .repair) }.disabled(working)
                case .turnOff: Button("Turn off") { act(part, .turnOff) }.disabled(working)
                case .stopAnswering: Button("Stop answering") { stopAnswering() }
                }
            }
        }
    }

    private func needsRepair(_ part: ClaudeIntegration.Part) -> Bool {
        helpersMissing || installed.helperPaths != [ClaudeExtras.bridgePath] || !isOn(part)
    }

    /// As the app uses it: for answering, the answering record, as the broker does.
    private func isOn(_ part: ClaudeIntegration.Part) -> Bool {
        part == .answering
            ? AnsweringRecord.lists(answering, home: account.home.path)
            : settings.isOn(part, home: account.home.path)
    }

    /// Never says "Off" for an entry that is there, or one that cannot be told.
    private func status(_ part: ClaudeIntegration.Part, state: ClaudeIntegration.Installed.PartState, kind: Bridge.Kind) -> String {
        let listening = isOn(part)
        let answeringNote = part == .answering ? (listening ? " AgentNotch is still answering for this login." : " AgentNotch does not answer for this login.") : ""
        switch state {
        case .off:
            // Off in this file, but the app may still answer an entry it cannot see,
            // such as one copied into a project's settings.
            return part == .answering && listening ? "Not found in settings.json.\(answeringNote)" : "Off"
        case .unknown(let why):
            return "Not known: \(why).\(answeringNote)"
        case .changed(let why):
            return "In settings.json, but not as AgentNotch wrote it, so it can't be changed from here: \(why)\(answeringNote)"
        case .on:
            break
        }
        if helpersMissing { return "Installed, but the helper it points to is missing" }
        if installed.helperPaths != [ClaudeExtras.bridgePath] { return "Installed for another copy of AgentNotch" }
        if !listening {
            return part == .answering
                ? "Installed, but AgentNotch is not answering: it gives no answer and Claude Code goes on as it would without it"
                : "Installed, but AgentNotch is not listening"
        }
        if part == .answering { return "On: prompts show in the notch while Claude's window is not in front" }
        if let heard = extras.lastHeard(home: account.home.path, kind: kind) { return "On, last heard \(heard.relativeAgentDescription)" }
        return "On, nothing heard yet (starts with the next Claude session)"
    }
}

private struct PreviewSheet: View {
    let change: PendingChange
    let confirm: () -> Void
    let cancel: () -> Void

    private var answersForYou: Bool { change.part == .answering && change.action == .turnOn }

    private var title: String {
        if answersForYou { return "Let AgentNotch answer \(change.name)'s Claude permission prompts?" }
        return change.turnOn ? "Change \(change.name)'s Claude settings?" : "Undo the change to \(change.name)'s Claude settings?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            ScrollView {
                Text(change.plan.preview)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 220)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                if answersForYou {
                    // No Return key: letting the app answer Claude takes a deliberate click.
                    Button("Make this change", action: confirm)
                } else {
                    Button("Make this change", action: confirm).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 560, height: 420)
    }
}
