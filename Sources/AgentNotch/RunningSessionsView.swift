import AgentNotchCore
import AppKit
import SwiftUI

@MainActor
final class RunningSessionsWindowController {
    private var window: NSWindow?

    func show(model: OverlayController) {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 660, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Running Sessions"
            window.contentViewController = NSHostingController(rootView: RunningSessionsView(model: model))
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Every session whose own process is still running, with what tells them apart and
/// a way to end the ones no longer needed. An editor keeps a process alive for each
/// conversation it has opened, so these pile up without ever being on the card.
struct RunningSessionsView: View {
    @ObservedObject var model: OverlayController
    /// When each process was asked to exit, by `RunningSession.id`.
    @State private var ending: [String: Date] = [:]
    @State private var refused: Set<String> = []
    /// Fixed when "Kill all" is pressed, so a session that moves to the background
    /// while the dialog is open is not ended with the rest.
    @State private var pendingAll: [RunningSession] = []
    @State private var confirmingAll = false

    var body: some View {
        // Memory and relative times move on their own; snapshot changes redraw too.
        TimelineView(.periodic(from: .now, by: 5)) { context in
            content(now: context.date)
        }
        .frame(minWidth: 580, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
        .confirmationDialog(pendingAll.count == 1 ? "Kill the session in the background?" : "Kill \(pendingAll.count) sessions in the background?", isPresented: $confirmingAll) {
            Button("Kill \(pendingAll.count)", role: .destructive) {
                // A chat picked up again while the dialog was open is back on the card
                // and is left running.
                let stillBackground = Set(model.snapshot.background().map(\.id))
                pendingAll.filter { stillBackground.contains($0.id) }.forEach { end($0) }
                pendingAll = []
            }
            Button("Cancel", role: .cancel) { pendingAll = [] }
        } message: {
            Text("Each process is ended. The chats stay in history and can be resumed.")
        }
    }

    private func content(now: Date) -> some View {
        let running = model.snapshot.running.sorted { $0.session.lastActive > $1.session.lastActive }
        let backgroundIDs = Set(model.snapshot.background(now: now).map(\.id))
        let background = running.filter { backgroundIDs.contains($0.id) }
        let onCard = running.filter { !backgroundIDs.contains($0.id) }
        let memory = running.reduce(into: [String: UInt64]()) { found, item in
            found[item.id] = ProcessInfoReader.memoryFootprint(of: item.process.pid)
        }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(running.count) running · \(Self.bytes(memory.values.reduce(0, +)))")
                    .font(.title3.weight(.semibold))
                Text("Kill ends a session's process and frees its memory. The chat stays in history and can be resumed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()
            if running.isEmpty {
                Text("No sessions are running.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        section("In the background", note: "Not on the card: chats an editor switched away from, and sessions idle too long to be listed.", rows: background, memory: memory, now: now, killAll: true)
                        section("On the card", note: "Listed under open sessions.", rows: onCard, memory: memory, now: now, killAll: false)
                    }
                    .padding(20)
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, note: String, rows: [RunningSession], memory: [String: UInt64], now: Date, killAll: Bool) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(title) · \(rows.count)")
                            .font(.headline)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    if killAll {
                        Button(rows.count == 1 ? "💀 Kill it" : "💀 Kill all \(rows.count)") {
                            pendingAll = rows
                            confirmingAll = true
                        }
                    }
                }
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            RunningSessionRow(
                                running: row,
                                agentName: model.plugin(row.session.providerID)?.displayName ?? "Agent",
                                memory: memory[row.id],
                                now: now,
                                endedAt: ending[row.id],
                                refused: refused.contains(row.id),
                                onEnd: { force in end(row, force: force) }
                            )
                            if row.id != rows.last?.id { Divider() }
                        }
                    }
                }
            }
        }
    }

    /// No signal is sent when the process no longer matches what the scan saw, and
    /// then nothing is ending.
    private func end(_ running: RunningSession, force: Bool = false) {
        if model.end(running, force: force) {
            ending[running.id] = .now
            refused.remove(running.id)
        } else {
            refused.insert(running.id)
        }
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory)
    }
}

private struct RunningSessionRow: View {
    let running: RunningSession
    let agentName: String
    let memory: UInt64?
    let now: Date
    let endedAt: Date?
    /// The last Kill sent nothing: the pid had exited or been handed on.
    let refused: Bool
    let onEnd: (_ force: Bool) -> Void
    @State private var confirming = false

    private var session: AgentSession { running.session }

    /// Asked to exit a while ago and still listed: SIGTERM was not enough.
    private var stuck: Bool { endedAt.map { now.timeIntervalSince($0) >= 5 } ?? false }

    private var statusColor: Color {
        switch session.state {
        case .working: return Palette.good
        case .waiting: return Palette.warn
        case .idle: return .secondary.opacity(0.5)
        }
    }

    private var activity: String {
        let state = switch session.state {
        case .working: "Working"
        case .waiting: "Needs you"
        case .idle: "Idle"
        }
        return [
            state,
            "active \(session.lastActive.relativeAgentDescription)",
            // Unknown when the prompt sits in the middle of a long transcript, which is not read.
            "you wrote \(session.lastPrompt?.relativeAgentDescription ?? "earlier")",
            session.lastReply.map { "\(agentName) wrote \($0.relativeAgentDescription)" }
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    private var details: String {
        let source = switch session.source {
        case .editor: "editor"
        case .terminal: "terminal"
        case .unknown: "headless"
        }
        return [
            running.process.startTime.map { "started \($0.relativeAgentDescription)" },
            memory.map(RunningSessionsView.bytes),
            session.shortModelName,
            session.contextGauge.map { "\(Int($0.percentage))% context" },
            source,
            "pid \(running.process.pid)"
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(session.workspaceName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let account = session.account {
                        Text(account)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(.quaternary, in: Capsule())
                            .fixedSize()
                    }
                    if let title = running.title {
                        Text("“\(title)”")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(activity)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var control: some View {
        if endedAt != nil, !stuck {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Ending…").foregroundStyle(.secondary)
            }
        } else if confirming {
            HStack(spacing: 6) {
                Button("Cancel") { confirming = false }
                Button(stuck ? "Force kill" : "Kill", role: .destructive) {
                    confirming = false
                    onEnd(stuck)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        } else {
            HStack(spacing: 8) {
                if refused {
                    Text("Not ended")
                        .foregroundStyle(.secondary)
                        .help("The process changed since this list was read, so nothing was sent. The list catches up in a moment.")
                }
                Button(stuck ? "💀 Force kill" : "💀 Kill") { confirming = true }
                    .help(stuck ? "It did not exit when asked. Force kill ends it at once." : "End this session's process")
            }
        }
    }
}
