import SwiftUI

/// Geometry shared with `OverlayController`, which sizes the welcome panel.
enum WelcomeMetrics {
    static let width: CGFloat = 300
    static let height: CGFloat = 108
    static let tailAllowance: CGFloat = 10

    static func size(tail: TailSide) -> CGSize {
        tail == .top ? CGSize(width: width - tailAllowance, height: height + tailAllowance) : CGSize(width: width, height: height)
    }
}

/// Shown once, on the first launch. The notch is hidden at its edge by default, so
/// without this a new user sees nothing happen when the app opens. The controller
/// slides the notch out while the callout is up, and the callout points at it.
struct WelcomeCalloutView: View {
    @ObservedObject var model: OverlayController

    var body: some View {
        Group {
            if model.welcomeVisible {
                WelcomeCallout(tail: model.tail)
                    .transition(Motion.pop(tail: model.tail, from: 0.88))
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.tail == .leading ? .leading : model.tail == .trailing ? .trailing : .top)
        .animation(model.welcomeVisible ? Motion.appear : Motion.dismiss, value: model.welcomeVisible)
    }
}

private struct WelcomeCallout: View {
    let tail: TailSide
    @State private var hovering = false

    private var shape: PointerCardShape {
        PointerCardShape(cornerRadius: 16, tailWidth: WelcomeMetrics.tailAllowance, tailHeight: 18, tailRatio: 0.5, tail: tail)
    }
    private var placeName: String {
        switch tail {
        case .leading: return "on this left edge"
        case .trailing: return "on this right edge"
        case .top: return "at the top of the screen"
        }
    }
    private var arrow: String {
        switch tail {
        case .leading: return "arrow.left"
        case .trailing: return "arrow.right"
        case .top: return "arrow.up"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(Palette.good.opacity(0.18))
                Image(systemName: arrow)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Palette.good)
            }
            .frame(width: 24, height: 24)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text("Agent Notch sits \(placeName)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.primaryText)
                Text("It hides when the pointer leaves. Hover it to see quota and sessions, right-click it for settings.")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Got it")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Palette.primaryText.opacity(hovering ? 1 : 0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(hovering ? 0.22 : 0.14)))
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, tail == .leading ? 14 + WelcomeMetrics.tailAllowance : 14)
        .padding(.trailing, tail == .trailing ? 14 + WelcomeMetrics.tailAllowance : 14)
        .padding(.top, tail == .top ? 12 + WelcomeMetrics.tailAllowance : 12)
        .padding(.bottom, 12)
        .frame(width: WelcomeMetrics.size(tail: tail).width, height: WelcomeMetrics.size(tail: tail).height, alignment: .top)
        .liquidGlass(shape, tint: Palette.good, scrim: 0.5)
        // The press is handled by the panel, see `onPress` in OverlayController, so
        // the whole card dismisses, not only the button.
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
    }
}
