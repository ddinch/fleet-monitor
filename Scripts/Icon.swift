import AppKit

let art = NSImage(contentsOfFile: "assets/Fleet-Monitor-Ink.png")!
let directory = URL(fileURLWithPath: "build/Fleet.iconset")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let pixels = size * scale
        let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ctx.scaleBy(x: CGFloat(pixels)/1024, y: CGFloat(pixels)/1024)
        ctx.interpolationQuality = .high
        let frame = CGRect(x: 100, y: 100, width: 824, height: 824)
        let shape = NSBezierPath(roundedRect: frame, xRadius: 190, yRadius: 190)
        ctx.saveGState()
        let unit = CGFloat(pixels)/1024
        ctx.setShadow(offset: CGSize(width: 0, height: -12*unit), blur: 24*unit,
                      color: NSColor.black.withAlphaComponent(0.25).cgColor)
        NSColor.white.setFill()
        shape.fill()
        ctx.restoreGState()
        shape.addClip()
        let inset: CGFloat = pixels <= 64 ? 18 : 38
        art.draw(in: frame.insetBy(dx: inset, dy: inset))
        NSColor.black.withAlphaComponent(0.12).setStroke()
        shape.lineWidth = 5
        shape.stroke()
        NSGraphicsContext.restoreGraphicsState()

        let suffix = scale == 2 ? "@2x" : ""
        let url = directory.appending(path: "icon_\(size)x\(size)\(suffix).png")
        let bitmap = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
