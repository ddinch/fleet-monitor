import AppKit

// Render the lettering and trail arrow on the backdrop at both Finder scales.
let scene = NSImage(contentsOfFile: "assets/Installer.png")!
let ink = NSColor(displayP3Red: 0.04, green: 0.19, blue: 0.23, alpha: 1)

func label(_ text: String, size: CGFloat, weight: NSFont.Weight, centerY: CGFloat) {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink,
                                                     .kern: size > 20 ? -1.0 : -0.15]
    let box = text.size(withAttributes: attributes)
    text.draw(at: NSPoint(x: (720 - box.width)/2, y: 436 - centerY - box.height/2),
              withAttributes: attributes)
}

for scale in 1...2 {
    let ctx = CGContext(data: nil, width: 720*scale, height: 436*scale, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    ctx.interpolationQuality = .high
    scene.draw(in: CGRect(x: 0, y: 0, width: 720, height: 436))
    label("Install Fleet Monitor", size: 32, weight: .heavy, centerY: 48)
    label("Drag Fleet Monitor to Applications.", size: 16, weight: .medium, centerY: 83)

    ctx.setStrokeColor(ink.cgColor)
    ctx.setLineWidth(4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineDash(phase: 0, lengths: [7, 10])
    ctx.move(to: CGPoint(x: 279, y: 241))
    ctx.addQuadCurve(to: CGPoint(x: 435, y: 245), control: CGPoint(x: 351, y: 297))
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.move(to: CGPoint(x: 429, y: 262))
    ctx.addLine(to: CGPoint(x: 440, y: 242))
    ctx.addLine(to: CGPoint(x: 417, y: 240))
    ctx.strokePath()
    NSGraphicsContext.restoreGraphicsState()

    let bitmap = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    bitmap.size = NSSize(width: 720, height: 436)
    let suffix = scale == 1 ? "" : "@2x"
    try bitmap.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: "build/Installer\(suffix).png"))
}
