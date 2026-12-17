import AppKit

let folder = URL(fileURLWithPath: ".build/PromptVoice.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let side = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let unit = CGFloat(side) / 100
        NSGraphicsContext.current!.cgContext.scaleBy(x: unit, y: unit)
        let square = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 84, height: 84), xRadius: 20, yRadius: 20)
        NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.14, alpha: 1),
                   ending: NSColor(srgbRed: 0.28, green: 0.22, blue: 0.28, alpha: 1))!.draw(in: square, angle: 60)
        for (index, length) in [14, 34, 52, 26, 40, 16].enumerated() {
            NSColor(srgbRed: 1, green: 0.39 + CGFloat(index)*0.045, blue: 0.31 + CGFloat(index)*0.035, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 21.5 + CGFloat(index)*10, y: 50-CGFloat(length)/2, width: 7, height: CGFloat(length)), xRadius: 3.5, yRadius: 3.5).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 1 ? "" : "@2x"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
