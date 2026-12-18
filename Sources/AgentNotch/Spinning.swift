import SwiftUI

/// Turns a drawing round its centre, clockwise, for as long as it is on screen.
///
/// A `repeatForever` animation on `rotationEffect` is driven by SwiftUI: it lays
/// out and redraws the ring on the main thread for every frame the display shows.
/// With the notch always visible and a session working most of the day, that was
/// two thirds of the main thread's time and most of what the whole app used. Here
/// the drawing is made once, as a picture, and Core Animation turns it. The app
/// does nothing per frame.
struct Spinning<Content: View>: View {
    var period: TimeInterval = 1.1
    @ViewBuilder let content: () -> Content

    var body: some View {
        // Hover and clicks belong to the ring around it.
        SpinningPicture(period: period, content: content).allowsHitTesting(false)
    }
}

private struct SpinningPicture<Content: View>: NSViewRepresentable {
    let period: TimeInterval
    let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> SpinningView {
        SpinningView(period: period)
    }

    func updateNSView(_ view: SpinningView, context: Context) {
        let drawing = content()
        let scheme = colorScheme

        // The picture is taken outside the view tree, so a colour that follows the
        // appearance, the menu bar's label colour for one, needs to be told it.
        view.picture = { size, scale in
            let renderer = ImageRenderer(content: drawing.frame(width: size.width, height: size.height).environment(\.colorScheme, scheme))
            renderer.scale = scale

            return renderer.cgImage
        }
    }
}

final class SpinningView: NSView {
    var picture: (@MainActor (CGSize, CGFloat) -> CGImage?)? {
        didSet { redraw() }
    }

    private let spinner = CALayer()
    private let period: TimeInterval
    private static let turnKey = "turn"

    init(period: TimeInterval) {
        self.period = period
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SpinningView is built in code")
    }

    override func layout() {
        super.layout()
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    private func redraw() {
        guard bounds.width > 0, bounds.height > 0 else { return }

        // Twice the screen's own resolution: a picture is sampled again at every
        // angle it is turned to, and one with pixels to spare stays sharp.
        let scale = 2 * (window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spinner.bounds = CGRect(origin: .zero, size: bounds.size)
        spinner.position = CGPoint(x: bounds.midX, y: bounds.midY)
        spinner.contentsScale = scale
        spinner.minificationFilter = .trilinear
        spinner.contents = picture?(bounds.size, scale)
        CATransaction.commit()

        turnIfNeeded()
    }

    /// Asked for on every redraw, not once: a spinner that has stopped reads as a
    /// session that has stopped, so an animation the layer has lost is put back the
    /// next time anything about the ring changes.
    private func turnIfNeeded() {
        guard window != nil, spinner.animation(forKey: Self.turnKey) == nil else { return }

        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        // Negative is clockwise: this view is not flipped, so its y axis points up.
        turn.toValue = -2 * Double.pi
        turn.duration = period
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        turn.timingFunction = CAMediaTimingFunction(name: .linear)
        spinner.add(turn, forKey: Self.turnKey)
    }
}
