import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

let srgb = NSColorSpace.sRGB
let topTeal = NSColor(colorSpace: srgb, components: [0.09, 0.56, 0.60, 1.0], count: 4)
let bottomTeal = NSColor(colorSpace: srgb, components: [0.04, 0.36, 0.41, 1.0], count: 4)

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ),
        let context = NSGraphicsContext(bitmapImageRep: rep) else { continue }
        rep.size = NSSize(width: px, height: px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        let fpx = CGFloat(px)
        let inset = fpx * 0.098
        let tile = NSRect(x: inset, y: inset, width: fpx - inset * 2, height: fpx - inset * 2)
        let radius = tile.width * 0.225
        let path = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = fpx * 0.035
        shadow.shadowOffset = NSSize(width: 0, height: -fpx * 0.015)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.set()
        bottomTeal.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        if let gradient = NSGradient(starting: bottomTeal, ending: topTeal) {
            gradient.draw(in: path, angle: 90)
        }
        NSColor.white.withAlphaComponent(0.16).setStroke()
        path.lineWidth = max(1, fpx * 0.012)
        path.stroke()

        if let symbol = NSImage(systemSymbolName: "doc.on.clipboard.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: tile.width * 0.56, weight: .medium))?
            .withSymbolConfiguration(.init(paletteColors: [.white])) {
            let symSize = symbol.size
            let maxSide = tile.width * 0.62
            let factor = maxSide / max(1, max(symSize.width, symSize.height))
            let drawSize = NSSize(width: symSize.width * factor, height: symSize.height * factor)
            symbol.draw(in: NSRect(
                x: (fpx - drawSize.width) / 2,
                y: (fpx - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            ))
        }

        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try rep.representation(using: .png, properties: [:])!
            .write(to: directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
