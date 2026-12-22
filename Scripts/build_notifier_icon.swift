// Renders a notifier icon: the provider logo with the CodexBar icon in the lower right corner.
// Usage: swift Scripts/build_notifier_icon.swift <provider.svg> <app.icns> <output.icns>
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let logo = NSImage(contentsOfFile: arguments[1]),
      let app = NSImage(contentsOfFile: arguments[2])
else {
    fputs("Usage: build_notifier_icon.swift <provider.svg> <app.icns> <output.icns>\n", stderr)
    exit(64)
}

func draw(pixels: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else { return nil }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let unit = CGFloat(pixels) / 1024
    func rect(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat) -> NSRect {
        NSRect(x: x * unit, y: y * unit, width: side * unit, height: side * unit)
    }
    // Apple's icon grid: an 824 pt tile on a 1024 pt canvas. Everything stays inside the tile, so macOS
    // keeps the shape instead of placing the icon on its own background.
    let tile = NSBezierPath(roundedRect: rect(100, 100, 824), xRadius: 185 * unit, yRadius: 185 * unit)
    NSColor.white.setFill()
    tile.fill()
    tile.addClip()
    logo.draw(in: rect(125, 250, 700), from: .zero, operation: .sourceOver, fraction: 1)
    // A white edge separates the badge from the logo.
    NSBezierPath(roundedRect: rect(528, 128, 368), xRadius: 96 * unit, yRadius: 96 * unit).fill()
    // The app icon has the same 100 pt margin, so draw it larger to make its tile 320 pt wide.
    app.draw(in: rect(552 - 39, 152 - 39, 398), from: .zero, operation: .sourceOver, fraction: 1)
    context.flushGraphics()
    return bitmap.representation(using: .png, properties: [:])
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        guard let data = draw(pixels: points * scale) else { exit(70) }
        try data.write(to: iconset.appendingPathComponent(name))
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["--convert", "icns", "--output", arguments[3], iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
exit(iconutil.terminationStatus)
