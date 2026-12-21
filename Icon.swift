import AppKit
let output = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1,2] {
        let n = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(n) / 100, y: CGFloat(n) / 100)
        let base = NSBezierPath(roundedRect: NSRect(x: 6, y: 6, width: 88, height: 88), xRadius: 21, yRadius: 21)
        NSGradient(starting: NSColor(srgbRed: 0.18, green: 0.28, blue: 0.54, alpha: 1),
                   ending: NSColor(srgbRed: 0.04, green: 0.05, blue: 0.14, alpha: 1))!.draw(in: base, angle: -60)
        for (i,color) in [NSColor.systemCyan,.systemOrange,.systemMint].enumerated() {
            let x = 20 + i * 22
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 68, width: 16, height: 6), xRadius: 3, yRadius: 3).fill()
            NSColor.white.setFill()
            let y = [24,39,31][i]
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 16, height: 62-y), xRadius: 4, yRadius: 4).fill()
        }
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appending(path: name))
    }
}
