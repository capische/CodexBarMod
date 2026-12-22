// Renders one notifier icon per provider: the provider logo with the CodexBar icon in the lower right corner.
// Usage: swift Scripts/build_notifier_icons.swift <notifier_providers.tsv> <logo directory> <app.icns> <output directory>
// Curated `Brand-` logos keep their colors on a white tile; other logos are drawn in white,
// or in black when the provider color is light, on a tile in that color.
import AppKit

struct Failure: Error, CustomStringConvertible { var description: String }

/// Notifications never show these icons large, and every provider ships its own copy.
let iconFiles = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2)]

func color(hex: String) throws -> NSColor {
    guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { throw Failure(description: "Invalid color \(hex)") }
    func channel(_ shift: UInt32) -> CGFloat { CGFloat(rgb >> shift & 0xFF) / 255 }
    return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
}

func fitted(_ size: NSSize, in rect: NSRect) -> NSRect {
    let scale = min(rect.width / size.width, rect.height / size.height)
    let fitted = NSSize(width: size.width * scale, height: size.height * scale)
    return NSRect(
        x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2,
        width: fitted.width, height: fitted.height)
}

func silhouette(_ logo: NSImage, on tile: NSColor, side: CGFloat) -> NSImage {
    let luminance = 0.299 * tile.redComponent + 0.587 * tile.greenComponent + 0.114 * tile.blueComponent
    let ink: NSColor = luminance > 0.7 ? .black : .white
    return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
        logo.draw(in: fitted(logo.size, in: rect), from: .zero, operation: .sourceOver, fraction: 1)
        ink.set()
        rect.fill(using: .sourceAtop)
        return true
    }
}

func draw(logo: NSImage, isBrand: Bool, tileColor: NSColor, app: NSImage, pixels: Int) throws -> Data {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else { throw Failure(description: "Cannot create a bitmap") }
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
    tileColor.setFill()
    tile.fill()
    tile.addClip()
    let logoRect = rect(125, 250, 700)
    if isBrand {
        logo.draw(in: fitted(logo.size, in: logoRect), from: .zero, operation: .sourceOver, fraction: 1)
    } else {
        silhouette(logo, on: tileColor, side: logoRect.width)
            .draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: 1)
    }
    // An edge in the tile color separates the badge from the logo.
    tileColor.setFill()
    NSBezierPath(roundedRect: rect(528, 128, 368), xRadius: 96 * unit, yRadius: 96 * unit).fill()
    // The app icon has the same 100 pt margin, so draw it larger to make its tile 320 pt wide.
    app.draw(in: rect(552 - 39, 152 - 39, 398), from: .zero, operation: .sourceOver, fraction: 1)
    context.flushGraphics()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw Failure(description: "Cannot encode a PNG")
    }
    return data
}

func run() throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 5, let app = NSImage(contentsOfFile: arguments[3]) else {
        throw Failure(description: "Usage: build_notifier_icons.swift <providers.tsv> <logos> <app.icns> <output>")
    }
    let logos = URL(fileURLWithPath: arguments[2])
    let output = URL(fileURLWithPath: arguments[4])
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("notifier-icons-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: work) }
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for line in try String(contentsOfFile: arguments[1], encoding: .utf8).split(separator: "\n") {
        let fields = line.split(separator: "\t").map(String.init)
        guard fields.count == 4, let logo = NSImage(contentsOf: logos.appendingPathComponent(fields[2])),
              logo.size.width > 0, logo.size.height > 0
        else { throw Failure(description: "Cannot read the logo for: \(line)") }
        let iconset = work.appendingPathComponent("\(fields[0]).iconset")
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        for (points, scale) in iconFiles {
            let data = try draw(
                logo: logo, isBrand: fields[2].hasPrefix("Brand-"), tileColor: color(hex: fields[3]), app: app,
                pixels: points * scale)
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            try data.write(to: iconset.appendingPathComponent(name))
        }
        let iconutil = Process()
        iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        iconutil.arguments = [
            "--convert", "icns", "--output", output.appendingPathComponent("\(fields[0]).icns").path, iconset.path,
        ]
        try iconutil.run()
        iconutil.waitUntilExit()
        guard iconutil.terminationStatus == 0 else { throw Failure(description: "iconutil failed for \(fields[0])") }
    }
}

do {
    try run()
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
