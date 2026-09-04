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
                Toast(notice: notice, providerName: model.plugin(notice.session.providerID)?.displayName ?? notice.session.providerID, tail: model.tail, tailRatio: model.toastTailRatio)
                    .transition(Motion.pop(tail: model.tail, from: 0.88))
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.tail == .leading ? .leading : model.tail == .trailing ? .trailing : .top)
        .animation(model.completionNotice == nil ? Motion.dismiss : Motion.appear, value: model.completionNotice)
    }
}

/// A finished-run notice, deliberately the size of a system notification: the
/// workspace leads because that is what identifies the run, and everything else is
/// one supporting line.
private struct Toast: View {
    let notice: CompletionNotice
    let providerName: String
    let tail: TailSide
    let tailRatio: CGFloat

    @State private var hovering = false

    private var session: AgentSession { notice.session }
    private var isWaiting: Bool { notice.kind == .waiting }
    private var tint: Color { isWaiting ? Palette.warn : Palette.good }
    private var shape: PointerCardShape {
        PointerCardShape(cornerRadius: 16, tailWidth: ToastMetrics.tailAllowance, tailHeight: 18, tailRatio: tailRatio, tail: tail)
    }
    private var hostName: String {
        session.window?.applicationName ?? (session.source == .terminal ? "the terminal" : "the editor")
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(tint.opacity(0.18))
                Image(systemName: isWaiting ? "hand.raised.fill" : "checkmark")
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
                Text(isWaiting
                    ? "\(providerName) needs your input"
                    : "\(providerName) finished · \(session.lastActive.relativeAgentDescription)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }

            Image(systemName: tail == .trailing ? "chevron.left" : "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(hovering ? 0.75 : 0.35))
        }
        .padding(.leading, tail == .leading ? 14 + ToastMetrics.tailAllowance : 14)
        .padding(.trailing, tail == .trailing ? 14 + ToastMetrics.tailAllowance : 14)
        .padding(.top, tail == .top ? ToastMetrics.tailAllowance : 0)
        .frame(width: ToastMetrics.size(tail: tail).width, height: ToastMetrics.size(tail: tail).height)
        .liquidGlass(shape, tint: tint, scrim: 0.5)
        // The press is handled by the panel itself, not here: see `onPress` in
        // OverlayController. The whole notice is one target, trailing edge included.
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
        .help("Focus \(session.workspaceName) in \(hostName)")
    }
}
