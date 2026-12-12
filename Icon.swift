import AppKit

for side in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels = side * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let s = CGFloat(pixels)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: s, y: s)
        let base = NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832), xRadius: 190, yRadius: 190)
        NSColor(white: 0.15, alpha: 1).setFill()
        base.fill()
        let ring = NSBezierPath(ovalIn: NSRect(x: 245, y: 245, width: 534, height: 534))
        ring.lineWidth = 48
        NSColor.white.setStroke()
        ring.stroke()
        NSColor(srgbRed: 1, green: 0.23, blue: 0.20, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 310, y: 310, width: 404, height: 404)).fill()
        NSGraphicsContext.current = nil
        let path = CommandLine.arguments[1] + "/icon_\(side)x\(side)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
