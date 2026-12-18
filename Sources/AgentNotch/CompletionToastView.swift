import AgentNotchBridgeKit
import AgentNotchCore
import SwiftUI

/// Geometry shared with `OverlayController`, which sizes the toast panel.
enum ToastMetrics {
    static let width: CGFloat = 320
    static let height: CGFloat = 56
    static let tailAllowance: CGFloat = 10

    static func size(tail: TailSide) -> CGSize {
        tail == .top ? CGSize(width: width - tailAllowance, height: height + tailAllowance) : CGSize(width: width, height: height)
    }
}

struct CompletionToastView: View {
    @ObservedObject var model: OverlayController

    var body: some View {
        Group {
            if let notice = model.completionNotice {
                Toast(notice: notice, providerName: model.plugin(notice.session.providerID)?.displayName ?? notice.session.providerID, asking: notice.kind == .waiting ? model.extras.asking(for: notice.session) : nil, tail: model.tail, tailRatio: model.toastTailRatio)
                    .transition(Motion.pop(tail: model.tail, from: 0.88))
            } else if let alert = model.runOutNotice {
                RunOutToast(alert: alert, providerName: model.plugin(alert.providerID)?.displayName ?? alert.providerID, tail: model.tail, tailRatio: model.toastTailRatio)
                    .transition(Motion.pop(tail: model.tail, from: 0.88))
            } else if let alert = model.spendNotice {
                SpendToast(alert: alert, providerName: model.plugin(alert.providerID)?.displayName ?? alert.providerID, tail: model.tail, tailRatio: model.toastTailRatio)
                    .transition(Motion.pop(tail: model.tail, from: 0.88))
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.tail == .leading ? .leading : model.tail == .trailing ? .trailing : .top)
        .animation(
            model.completionNotice == nil && model.runOutNotice == nil && model.spendNotice == nil ? Motion.dismiss : Motion.appear,
            value: [model.completionNotice?.id, model.runOutNotice?.id, model.spendNotice?.id]
        )
    }
}

/// A spend cap that needs attention. The size of a run notice, but it has no timer,
/// keeps clear of the notch on a side edge, and a click dismisses it rather than
/// going anywhere.
private struct SpendToast: View {
    let alert: SpendAlert
    let providerName: String
    let tail: TailSide
    let tailRatio: CGFloat

    @State private var hovering = false

    private var spend: Spend { alert.spend }
    private var name: String { alert.account == "default" ? providerName : alert.account.capitalized }
    private var tint: Color {
        switch alert.kind {
        case .pace: return Palette.warn
        case .spent75: return Palette.high
        case .spent90, .capReached: return Palette.critical
        }
    }
    private var title: String {
        switch alert.kind {
        case .pace: return alert.recovered ? "\(name) was on pace to pass its cap" : "\(name) is on pace to pass its cap"
        case .spent75: return "\(name) has spent 75% of its cap"
        case .spent90: return "\(name) has spent 90% of its cap"
        case .capReached: return "\(name) has reached its monthly cap"
        }
    }

    private var detail: String {
        if alert.recovered { return "\(spend.paceText) now" }
        guard alert.kind == .pace, let reached = spend.pace?.capReachedAt else { return spend.amounts }
        return "Reaches \(spend.formatted(spend.limit)) on \(reached.formatted(.dateTime.month(.abbreviated).day()))"
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(tint.opacity(0.18))
                Image(systemName: "dollarsign")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(tint)
            }
            .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }

            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(hovering ? 0.75 : 0.35))
        }
        .modifier(ToastChrome(tail: tail, tailRatio: tailRatio, tint: tint, hovering: $hovering))
        .help("Click to dismiss. It stays until you do.")
    }
}

/// A quota window heading to run out before it resets. The size of a run notice and
/// on a timer like one; a click dismisses it.
private struct RunOutToast: View {
    let alert: RunOutAlert
    let providerName: String
    let tail: TailSide
    let tailRatio: CGFloat

    @State private var hovering = false

    private var name: String { alert.account == "default" ? providerName : alert.account.capitalized }

    private var detail: String {
        let resets = "resets in \(alert.resetsAt.resetCountdown)"
        guard alert.runsOutAt.timeIntervalSinceNow > 0 else { return "\(alert.label) is about to run out, \(resets)" }
        return "\(alert.label) runs out in \(alert.runsOutAt.resetCountdown), \(resets)"
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Palette.warn.opacity(0.18))
                Image(systemName: "hourglass")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.warn)
            }
            .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text("\(name) is on pace to run out")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(hovering ? 0.75 : 0.35))
        }
        .modifier(ToastChrome(tail: tail, tailRatio: tailRatio, tint: Palette.warn, hovering: $hovering))
        .help("At the rate used so far in this window. Click to dismiss.")
    }
}

/// The card every notice sits in, so they keep one size and one place.
private struct ToastChrome: ViewModifier {
    let tail: TailSide
    let tailRatio: CGFloat
    let tint: Color
    @Binding var hovering: Bool

    func body(content: Content) -> some View {
        content
            .padding(.leading, tail == .leading ? 14 + ToastMetrics.tailAllowance : 14)
            .padding(.trailing, tail == .trailing ? 14 + ToastMetrics.tailAllowance : 14)
            .padding(.top, tail == .top ? ToastMetrics.tailAllowance : 0)
            .frame(width: ToastMetrics.size(tail: tail).width, height: ToastMetrics.size(tail: tail).height)
            .liquidGlass(PointerCardShape(cornerRadius: 16, tailWidth: ToastMetrics.tailAllowance, tailHeight: 18, tailRatio: tailRatio, tail: tail), tint: tint, scrim: 0.5)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.16), value: hovering)
    }
}

/// A finished-run notice, deliberately the size of a system notification: the
/// workspace leads because that is what identifies the run, and everything else is
/// one supporting line.
private struct Toast: View {
    let notice: CompletionNotice
    let providerName: String
    /// A question or plan Claude asked while answering was on: never answered here,
    /// so the notice says to go to Claude for it.
    let asking: Bridge.RequestKind?
    let tail: TailSide
    let tailRatio: CGFloat

    @State private var hovering = false

    private var session: AgentSession { notice.session }
    private var isWaiting: Bool { notice.kind == .waiting }
    private var isFailed: Bool { notice.kind == .failed }
    private var tint: Color { isWaiting ? Palette.warn : isFailed ? Palette.critical : Palette.good }
    private var symbol: String { isWaiting ? "hand.raised.fill" : isFailed ? "xmark" : "checkmark" }
    private var line: String {
        switch notice.kind {
        case .waiting:
            switch asking {
            case .question: "\(providerName) has a question for you"
            case .plan: "\(providerName) has a plan for you to review"
            default: session.attention == "permission prompt" ? "\(providerName) is asking permission" : "\(providerName) needs your input"
            }
        case .failed:
            session.failureReason.map { "\(providerName) stopped: \($0)" }
                ?? "\(providerName) stopped with an error · \(session.lastActive.relativeAgentDescription)"
        case .finished:
            "\(providerName) finished · \(session.lastActive.relativeAgentDescription)"
        }
    }
    private var hostName: String {
        session.window?.applicationName ?? (session.source == .terminal ? "the terminal" : "the editor")
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(tint.opacity(0.18))
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
            }
            .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(session.workspaceName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(line)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }

            if asking != nil {
                Text("Go to \(providerName)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(hovering ? 0.9 : 0.6))
                    .fixedSize()
            } else {
                Image(systemName: tail == .trailing ? "chevron.left" : "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(hovering ? 0.75 : 0.35))
            }
        }
        // The press is handled by the panel itself, not here: see `onPress` in
        // OverlayController. The whole notice is one target, trailing edge included.
        .modifier(ToastChrome(tail: tail, tailRatio: tailRatio, tint: tint, hovering: $hovering))
        .help("Focus \(session.workspaceName) in \(hostName)")
    }
}
