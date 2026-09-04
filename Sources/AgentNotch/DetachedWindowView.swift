import AgentNotchCore
import SwiftUI

/// A floating, movable copy of the cards that stays above other windows without
/// taking focus, so a long run can be watched while working in the editor.
struct DetachedWindowView: View {
    @ObservedObject var model: OverlayController

    private var shown: [any ProviderPlugin] {
        model.providers.filter { model.detachedProviderIDs.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: DetachedMetrics.cardGap) {
            selector
            ForEach(shown, id: \.id) { plugin in
                ProviderPopout(plugin: plugin, tailRatio: nil, model: model, detached: true)
            }
        }
        .padding(DetachedMetrics.padding)
        .frame(
            width: DetachedMetrics.width,
            height: DetachedMetrics.height(for: model.detachedProviderIDs, in: model.snapshot, providers: model.providers),
            alignment: .top
        )
    }

    private var selector: some View {
        HStack(spacing: 6) {
            // One toggle per provider. The last one on cannot be turned off, so the
            // window never shows nothing.
            ForEach(model.providers, id: \.id) { plugin in
                chip(plugin.displayName, active: model.detachedProviderIDs.contains(plugin.id)) {
                    model.toggleDetached(plugin.id)
                }
                .help(model.detachedProviderIDs.contains(plugin.id) ? "Hide \(plugin.displayName)" : "Show \(plugin.displayName)")
            }
            // The only drag handle: the empty strip between the selector and the
            // close button. One unambiguous grab area beats several competing ones.
            WindowDragArea(report: model.setDetachedDragRegion)
                .frame(maxWidth: .infinity, minHeight: DetachedMetrics.selectorHeight)
                .help("Drag here to move this window")
            CardControl(symbol: "xmark", help: "Close this window", action: model.closeDetached)
        }
        .frame(height: DetachedMetrics.selectorHeight)
    }

    private func chip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(active ? Palette.primaryText : Palette.secondaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(active ? 0.16 : 0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onTapGesture(perform: action)
    }
}

enum DetachedMetrics {
    static let padding: CGFloat = 14
    static let selectorHeight: CGFloat = 26
    static let cardGap: CGFloat = 12

    static var width: CGFloat {
        PopoutMetrics.width - PopoutMetrics.tailAllowance + padding * 2
    }

    static func height(for providerIDs: Set<String>, in snapshot: DashboardSnapshot, providers: [any ProviderPlugin]) -> CGFloat {
        let shown = providers.filter { providerIDs.contains($0.id) }
        let cards = shown.reduce(CGFloat.zero) { total, plugin in
            total + PopoutMetrics.size(for: plugin.id, in: snapshot).height
        }
        let gaps = CGFloat(max(shown.count - 1, 0)) * cardGap
        return padding * 2 + selectorHeight + (shown.isEmpty ? 0 : cardGap) + cards + gaps
    }
}
