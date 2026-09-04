import AppKit

// Renders the Agent Notch app icon master (1024 px).
//
//   make-icon <output.png>              draws the built-in design
//   make-icon <output.png> <source.png> places an existing artwork on the macOS
//                                       icon grid instead, so a logo made
//                                       elsewhere drops straight in
//
// Artwork that already has its own shape (transparent corners) is fitted: its
// opaque body is scaled to Apple's 824 pt grid and centred, with no extra mask.
// Full-bleed artwork is masked into the rounded square. `--fit` or `--mask`
// overrides the detection. Run through scripts/make-icon.sh, which packs the .icns.

let size: CGFloat = 1024
let flags = Set(CommandLine.arguments.dropFirst().filter { $0.hasPrefix("--") })
let arguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
let output = arguments.first ?? "App/Icon-1024.png"
let source = arguments.count > 1 ? arguments[1] : nil

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
), let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.current = context
let ctx = context.cgContext
let space = CGColorSpaceCreateDeviceRGB()

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

// Apple's macOS grid: the rounded square spans 824 pt of a 1024 pt canvas.
let inset: CGFloat = 100
let slab = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius = slab.width * 0.2237
let slabPath = CGPath(roundedRect: slab, cornerWidth: radius, cornerHeight: radius, transform: nil)

/// Alpha channel of the artwork, bottom-up like the drawing context.
func alphaPlane(of cg: CGImage) -> (pixels: [UInt8], width: Int, height: Int)? {
    let width = cg.width, height = cg.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let plane = CGContext(
            data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        plane.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return drawn ? (pixels, width, height) : nil
}

/// Bounding box of pixels at least this opaque, in the artwork's own pixels.
func opaqueBounds(_ plane: (pixels: [UInt8], width: Int, height: Int), threshold: UInt8) -> CGRect? {
    var minX = plane.width, minY = plane.height, maxX = -1, maxY = -1
    for y in 0..<plane.height {
        for x in 0..<plane.width where plane.pixels[(y * plane.width + x) * 4 + 3] >= threshold {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    guard maxX >= 0 else { return nil }
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

if let source, let image = NSImage(contentsOfFile: source),
   let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
    ctx.interpolationQuality = .high
    let plane = alphaPlane(of: cg)
    let cornersClear = plane.map { plane -> Bool in
        let w = plane.width, h = plane.height
        return [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)].allSatisfy { plane.pixels[($0.1 * w + $0.0) * 4 + 3] < 16 }
    } ?? false
    let fit = flags.contains("--fit") || (cornersClear && !flags.contains("--mask"))
    if fit, let plane, let body = opaqueBounds(plane, threshold: 128) {
        // Shaped artwork: its solid body goes on the grid, its glow keeps the margin.
        let scale = slab.width / max(body.width, body.height)
        let drawn = CGRect(
            x: size / 2 - body.midX * scale,
            y: size / 2 - body.midY * scale,
            width: CGFloat(cg.width) * scale,
            height: CGFloat(cg.height) * scale
        )
        ctx.draw(cg, in: drawn)
        print("fitted artwork: body \(Int(body.width))x\(Int(body.height)) px onto the 824 pt grid")
    } else {
        // Full-bleed artwork: aspect-fill into the icon shape.
        ctx.saveGState()
        ctx.addPath(slabPath); ctx.clip()
        let scale = max(slab.width / CGFloat(cg.width), slab.height / CGFloat(cg.height))
        let width = CGFloat(cg.width) * scale, height = CGFloat(cg.height) * scale
        ctx.draw(cg, in: CGRect(x: slab.midX - width / 2, y: slab.midY - height / 2, width: width, height: height))
        ctx.restoreGState()
        print("masked artwork into the icon shape")
    }
} else {
    // Backdrop: deep, slightly cool glass with one soft light from the top left.
    ctx.saveGState()
    ctx.addPath(slabPath); ctx.clip()
    let base = CGGradient(colorsSpace: space, colors: [rgba(0.118, 0.129, 0.188), rgba(0.024, 0.027, 0.043)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(base, start: CGPoint(x: slab.minX, y: slab.maxY), end: CGPoint(x: slab.maxX, y: slab.minY), options: [])
    let light = CGGradient(colorsSpace: space, colors: [rgba(1, 1, 1, 0.11), rgba(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
    let lightCenter = CGPoint(x: slab.minX + slab.width * 0.25, y: slab.maxY - slab.height * 0.15)
    ctx.drawRadialGradient(light, startCenter: lightCenter, startRadius: 0, endCenter: lightCenter, endRadius: slab.width * 0.95, options: [])
    ctx.restoreGState()

    // The notch: one slim luminous bar at the left edge, where the rail lives.
    let barWidth = slab.width * 0.072
    let bar = CGRect(x: slab.minX + slab.width * 0.085, y: slab.midY - slab.height * 0.20, width: barWidth, height: slab.height * 0.40)
    let barPath = CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 36, color: rgba(1, 1, 1, 0.28))
    ctx.addPath(barPath); ctx.setFillColor(rgba(1, 1, 1, 0.22)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(barPath); ctx.clip()
    let barSheen = CGGradient(colorsSpace: space, colors: [rgba(1, 1, 1, 0.55), rgba(1, 1, 1, 0.12)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(barSheen, start: CGPoint(x: bar.minX, y: bar.maxY), end: CGPoint(x: bar.minX, y: bar.minY), options: [])
    ctx.restoreGState()

    // The ring: thin, with one bright arc. Cyan into green, cool and calm.
    let center = CGPoint(x: slab.minX + slab.width * 0.60, y: slab.midY)
    let ringRadius = slab.width * 0.235
    let lineWidth = slab.width * 0.040
    let top = CGFloat.pi / 2
    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setStrokeColor(rgba(1, 1, 1, 0.085)); ctx.setLineWidth(lineWidth)
    ctx.addArc(center: center, radius: ringRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false); ctx.strokePath()

    let sweep = CGFloat.pi * 2 * 0.34
    let steps = 80
    let from = (r: CGFloat(0.353), g: CGFloat(0.855), b: CGFloat(0.945))
    let to = (r: CGFloat(0.188), g: CGFloat(0.820), b: CGFloat(0.345))
    ctx.setShadow(offset: .zero, blur: 40, color: rgba(0.30, 0.84, 0.70, 0.55))
    for i in 0..<steps {
        let t0 = CGFloat(i) / CGFloat(steps), t1 = CGFloat(i + 1) / CGFloat(steps), t = (t0 + t1) / 2
        ctx.setStrokeColor(rgba(from.r + (to.r - from.r) * t, from.g + (to.g - from.g) * t, from.b + (to.b - from.b) * t))
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(i == 0 || i == steps - 1 ? .round : .butt)
        ctx.addArc(center: center, radius: ringRadius, startAngle: top - sweep * t0, endAngle: top - sweep * t1 - 0.004, clockwise: true)
        ctx.strokePath()
    }
    // A single bright point at twelve o'clock: the "now" marker.
    ctx.setShadow(offset: .zero, blur: 24, color: rgba(1, 1, 1, 0.6))
    ctx.setFillColor(rgba(1, 1, 1, 0.98))
    let dot = lineWidth * 0.36
    ctx.fillEllipse(in: CGRect(x: center.x - dot, y: center.y + ringRadius - dot, width: dot * 2, height: dot * 2))
    ctx.restoreGState()
}

NSGraphicsContext.current = nil
guard let png = rep.representation(using: .png, properties: [:]) else { exit(2) }
try! png.write(to: URL(fileURLWithPath: output))
print("wrote \(output)")
