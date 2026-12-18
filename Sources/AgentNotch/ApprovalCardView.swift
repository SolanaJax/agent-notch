import AgentNotchBridgeKit
import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which sizes the card's panel. Fixed, so
/// the panel never moves under a pointer on its way to a button.
///
/// Sized so that every card `Bridge.card` makes is on screen at once: the input box
/// has a row for each of `Bridge.cardInputRows`, the folder box one for each of
/// `Bridge.cardFolderRows`, the rule box one for each of `Bridge.cardRuleRows`, every
/// row is a fixed height, and `Bridge.cardColumns` characters of the 11-point
/// fixed-width font, labels and values alike (6.8 points each, 272 in all, measured
/// with AppKit at every weight the card uses), fit the 288 points a row has after
/// the padding and the gutter. Nothing on the card scrolls. The input box's 8 rows replace the command box's
/// 6, which adds 28 points to the 398 the card had. The buttons take two rows, 30
/// points more: the four of them are 335 points wide before any gap, and a row has 316.
enum ApprovalMetrics {
    static let width: CGFloat = 344
    static let height: CGFloat = 456
    static let rowHeight: CGFloat = 14
    static let gutter: CGFloat = 12
}

/// A Claude permission prompt held for the notch. Separate from the run notices: it
/// has its own panel, no timer of its own (it goes when the request ends), and the
/// whole card is never one button. Only a click on a button answers, never hover, a
/// key, or a click on the card itself, and the buttons wait a moment after a card
/// appears so a click aimed at something else cannot land on one.
struct ApprovalCardView: View {
    @ObservedObject var model: OverlayController
    @ObservedObject var extras: ClaudeExtras

    var body: some View {
        Group {
            if let request = extras.approvalRequests.first {
                ApprovalCard(
                    request: request,
                    waiting: extras.approvalRequests.count,
                    account: model.approvalAccount(for: request),
                    answer: { model.answerApproval($0, for: request) }
                )
                .id(request.id)
                .transition(Motion.pop(tail: model.tail, from: 0.9))
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(extras.approvalRequests.isEmpty ? Motion.dismiss : Motion.appear, value: extras.approvalRequests.first?.id)
    }
}

private struct ApprovalCard: View {
    let request: ApprovalRequest
    let waiting: Int
    let account: String?
    let answer: (ApprovalBroker.Answer) -> Void

    /// The id of the request whose buttons are live. Set a moment after it appears.
    @State private var armed: String?

    private var title: String {
        switch request.tool {
        case "Bash", "PowerShell": "Claude wants to run a command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": "Claude wants to change a file"
        case "Read", "Glob", "Grep": "Claude wants to read files"
        case "WebFetch": "Claude wants to open a web page"
        case "WebSearch": "Claude wants to search the web"
        default: "Claude wants to use a tool"
        }
    }

    /// The tool name first, in the fixed-width font, so it is never the part that is
    /// cut: a request is allowable only when its name fits `Bridge.cardToolColumns`.
    /// The login after it may be cut at the end; the folder has rows of its own.
    private var subtitle: Text {
        let rest = account.map { " · \($0)" } ?? ""
        return Text(verbatim: request.tool).font(.system(size: 11, weight: .semibold, design: .monospaced))
            + Text(verbatim: rest).font(.system(size: 11, weight: .medium))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    Circle().fill(Palette.warn.opacity(0.18))
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Palette.warn)
                }
                .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.primaryText)
                        .lineLimit(1)
                    subtitle
                        .foregroundStyle(Palette.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if waiting > 1 {
                    Text(verbatim: "1 of \(waiting)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Palette.tertiaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(.white.opacity(0.09), in: Capsule())
                }
            }

            // Everything that will happen, every row at once, in the card's one encoding
            // (`Bridge.lineRows`): each input key a label, its value under it, and the
            // folder the call runs in, from the request itself. A request without a
            // card is never held, so this is always there while the card is up.
            if let card = request.card {
                RowBox(rows: card.input, count: Bridge.cardInputRows, weight: .medium, color: Palette.primaryText)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "In this folder:")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Palette.tertiaryText)
                        .lineLimit(1)
                    RowBox(rows: card.folder, count: Bridge.cardFolderRows, weight: .medium, color: Palette.primaryText)
                }
                .frame(height: 14 + 3 + RowBox.height(Bridge.cardFolderRows), alignment: .topLeading)

                VStack(alignment: .leading, spacing: 3) {
                    if request.canAlwaysAllow, let rules = card.rules, let place = card.place {
                        Text(verbatim: "Always allow adds these rules. \(place)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.tertiaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        RowBox(rows: rules, count: Bridge.cardRuleRows, weight: .regular, color: Palette.secondaryText)
                    } else {
                        Text(verbatim: "Claude offered no rule that fits here, so this can only be allowed once.")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Palette.tertiaryText)
                            .lineLimit(2)
                    }
                }
                .frame(height: 14 + 3 + RowBox.height(Bridge.cardRuleRows), alignment: .topLeading)
            }

            // Two rows, the ones that allow below: one row cut "Allow once" off at
            // the card's edge whenever "Always allow" was offered.
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    CardButton(title: "Deny", tone: .plain, enabled: armed == request.id) { answer(.deny) }
                    CardButton(title: "Answer in Claude", tone: .plain, enabled: armed == request.id) { answer(.answerInClaude) }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    if request.canAlwaysAllow {
                        CardButton(title: "Always allow", tone: .plain, enabled: armed == request.id) { answer(.alwaysAllow) }
                    }
                    if request.canAllow {
                        CardButton(title: "Allow once", tone: .strong, enabled: armed == request.id) { answer(.allowOnce) }
                    }
                }
                .frame(height: 24)
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(Int(request.expiresAt.timeIntervalSince(context.date).rounded()), 0)
                Text(verbatim: "With no answer in \(left)s, AgentNotch hands this back to Claude Code.")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.tertiaryText)
            }
        }
        .padding(14)
        .frame(width: ApprovalMetrics.width, height: ApprovalMetrics.height, alignment: .topLeading)
        .liquidGlass(RoundedRectangle(cornerRadius: 16, style: .continuous), tint: Palette.warn, scrim: 0.55)
        .task(id: request.id) {
            armed = nil
            try? await Task.sleep(for: .milliseconds(700))
            armed = request.id
        }
    }
}

/// Card rows, one fixed-height line each, never wrapped. A label row names the input
/// key whose value follows; a row that continues the value above starts with a mark in
/// the gutter, so one long value never reads as two. Labels and values are drawn
/// alike: the same fixed-width font and size, the same gutter, the same shrinking
/// instead of cutting, so a label of `Bridge.cardColumns` of the widest letters fits
/// exactly as a value row of that many does. A label is told apart by its colour and
/// weight only; the fixed-width font keeps every weight the same width.
/// Plain text only: `verbatim` keeps Markdown and links in a command from being drawn
/// as anything but the characters they are.
private struct RowBox: View {
    let rows: [Bridge.CardRow]
    let count: Int
    let weight: Font.Weight
    let color: Color

    static func height(_ count: Int) -> CGFloat { CGFloat(count) * ApprovalMetrics.rowHeight + 12 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let label = row.kind == .label
                HStack(spacing: 0) {
                    Text(verbatim: row.kind == .continued ? "↳" : "")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.tertiaryText)
                        .frame(width: ApprovalMetrics.gutter, alignment: .leading)
                    Text(verbatim: row.text)
                        .font(.system(size: 11, weight: label ? .semibold : weight, design: .monospaced))
                        .foregroundStyle(label ? Palette.tertiaryText : color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(height: ApprovalMetrics.rowHeight, alignment: .leading)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: Self.height(count), maxHeight: Self.height(count), alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.28)))
    }
}

/// A button that answers only on a full click: pressed and released on it. No key
/// equivalent, so Return or Space can never pick it.
private struct CardButton: View {
    enum Tone { case plain, strong }

    let title: String
    let tone: Tone
    let enabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: tone == .strong ? .bold : .semibold))
                .foregroundStyle(tone == .strong ? Color.black.opacity(0.85) : Palette.primaryText)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tone == .strong ? Palette.warn.opacity(hovering ? 1 : 0.88) : .white.opacity(hovering ? 0.2 : 0.12))
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovering = $0 }
        .fixedSize()
    }
}
