// Draws ntfsrw's app icon into an .iconset folder; build.sh turns it into AppIcon.icns.
//   icon <output.iconset>
import AppKit

func draw(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS icon grid: an 824/1024 rounded square, centred, with a soft shadow.
    let tile = NSRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    let shape = NSBezierPath(roundedRect: tile, xRadius: s * 185 / 1024, yRadius: s * 185 / 1024)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = s * 12 / 1024
    shadow.shadowOffset = NSSize(width: 0, height: -s * 8 / 1024)
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(srgbRed: 0.27, green: 0.56, blue: 1.0, alpha: 1),
               ending: NSColor(srgbRed: 0.13, green: 0.25, blue: 0.78, alpha: 1))!.draw(in: shape, angle: -90)

    // The drive, in white.
    let config = NSImage.SymbolConfiguration(pointSize: s * 330 / 1024, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    if let drive = NSImage(systemSymbolName: "externaldrive.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(config) {
        let d = drive.size
        drive.draw(in: NSRect(x: (s - d.width) / 2, y: s * 470 / 1024, width: d.width, height: d.height))
    }

    // "NTFS" underneath.
    let font = NSFont.systemFont(ofSize: s * 150 / 1024, weight: .heavy)
    let label = NSAttributedString(string: "NTFS", attributes: [
        .font: font, .foregroundColor: NSColor.white, .kern: s * 6 / 1024])
    let l = label.size()
    label.draw(at: NSPoint(x: (s - l.width) / 2, y: s * 230 / 1024))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try! draw(size: points * scale).write(to: out.appendingPathComponent(name))
    }
}
