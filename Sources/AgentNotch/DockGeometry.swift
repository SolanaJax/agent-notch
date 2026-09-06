import AppKit
import ApplicationServices

extension NSScreen {
    /// The display's own notch, the camera housing on a MacBook. AppKit never names it
    /// directly; it reports the two menu bar strips either side of it, so the notch is
    /// what is left between them, and the safe-area inset is its height. Nil on a
    /// display without one. Measured here: 185 by 33 points.
    var hardwareNotch: CGSize? {
        guard let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else { return nil }
        let width = frame.width - left.width - right.width
        let height = safeAreaInsets.top
        guard width > 0, height > 0 else { return nil }
        return CGSize(width: width.rounded(), height: height.rounded())
    }
}

/// The Dock's own geometry.
///
/// The notch sits on the opposite edge of the same screen, so it should be the same
/// thickness as the Dock. That is read from the Dock itself rather than guessed, and
/// re-read as the app runs, so resizing the Dock resizes the notch with it.
///
/// Not main-actor bound: the AX read is a blocking IPC round-trip to the Dock, so
/// the scan path runs it off the main thread.
enum DockGeometry {
    /// Padding the Dock puts around its icons: `tilesize` measures the icon, not the
    /// slab. Confirmed against a live Dock: tilesize 33 with a 47pt slab.
    private static let tilePadding: CGFloat = 14
    /// macOS ships `tilesize` at 48.
    static let fallbackThickness: CGFloat = 48 + tilePadding

    static func thickness() -> CGFloat {
        accessibilityThickness() ?? preferenceThickness() ?? fallbackThickness
    }

    /// The Dock's icon list. Its short side is the Dock's thickness, whichever edge
    /// the Dock is on, and it reads correctly even while the Dock is hidden.
    private static func accessibilityThickness() -> CGFloat? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let list = (children as? [AXUIElement])?.first else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(list, kAXSizeAttribute as CFString, &value) == .success,
              let axValue = value, CFGetTypeID(axValue) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue as! AXValue, .cgSize, &size) else { return nil }
        let thickness = min(size.width, size.height)
        // A Dock mid-animation can report nonsense; keep only a plausible slab.
        return (28...170).contains(thickness) ? thickness.rounded() : nil
    }

    /// Without accessibility the preference still gives the icon size.
    private static func preferenceThickness() -> CGFloat? {
        guard let defaults = UserDefaults(suiteName: "com.apple.dock"),
              let tile = defaults.object(forKey: "tilesize") as? Double, tile > 0 else { return nil }
        return CGFloat(tile) + tilePadding
    }
}
