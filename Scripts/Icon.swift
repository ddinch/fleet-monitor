import AppKit

// Resolve every size at its own pixel grid. The waveform echoes the status item.
let directory = URL(fileURLWithPath: "build/Fleet.iconset")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
}

for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: CGFloat(pixels)/1024, y: CGFloat(pixels)/1024)
        let shape = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 193, yRadius: 193)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 27, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        rgb(0x163263).setFill()
        shape.fill()
        ctx.restoreGState()
        NSGradient(colors: [rgb(0x2259A5), rgb(0x192958), rgb(0x171C3D)])!.draw(in: shape, angle: -70)
        shape.lineWidth = 5
        NSColor.white.withAlphaComponent(0.30).setStroke()
        shape.stroke()

        let values: [CGFloat] = [155, 300, 490, 220, 405, 275, 139]
        for (i, height) in values.enumerated() {
            let x = CGFloat(i) * 88 + 512 - 264
            let bar = NSBezierPath(roundedRect: NSRect(x: x-31, y: 512-height/2, width: 62, height: height),
                                   xRadius: 31, yRadius: 31)
            let color = rgb([0x58F5E7,0x46DBFA,0x6DBBFF,0x9CA6FF,0xC58DFF,0xE991FF,0xF49DDF][i])
            NSGradient(colors: [color, color.blended(withFraction: 0.32, of: .white)!])!.draw(in: bar, angle: 90)
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let url = directory.appending(path: "icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
