import AppKit
import CodexBarCore
import Foundation
@preconcurrency import UserNotifications

/// Renders a provider's logo as a notification attachment so a banner shows which provider it is about
/// without reading it. macOS always draws the sending app's icon on the left of a banner; an attachment
/// adds the provider logo as the banner thumbnail on the right.
@MainActor
enum ProviderNotificationIcon {
    static let pixelSize: CGFloat = 128
    private static var pngCache: [UsageProvider: Data] = [:]

    /// A fresh attachment for `provider`, or nil when the provider has no icon or it cannot be written.
    /// The system moves attachment files into its own store, so every call writes a new temporary copy.
    static func attachment(
        for provider: UsageProvider,
        fileManager: FileManager = .default) -> UNNotificationAttachment?
    {
        guard let data = self.pngData(for: provider) else { return nil }
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("codexbar-notification-icons", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(provider.rawValue)-\(UUID().uuidString).png")
            try data.write(to: url, options: .atomic)
            return try UNNotificationAttachment(
                identifier: "provider-icon-\(provider.rawValue)",
                url: url,
                options: [UNNotificationAttachmentOptionsTypeHintKey: "public.png"])
        } catch {
            return nil
        }
    }

    static func pngData(for provider: UsageProvider) -> Data? {
        if let cached = self.pngCache[provider] { return cached }
        guard let data = self.render(provider: provider) else { return nil }
        self.pngCache[provider] = data
        return data
    }

    /// Brand-colored rounded tile with the logo centered on it. Curated brand assets keep their own colors
    /// on a white tile; template silhouettes are drawn in white, or in black when the accent color is light.
    private static func render(provider: UsageProvider) -> Data? {
        let brand = ProviderBrandIcon.image(for: provider, style: .brand)
        guard let source = brand ?? ProviderBrandIcon.image(for: provider, style: .monochrome) else { return nil }
        let size = Int(self.pixelSize)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return nil }

        let accent = ProviderAccentPalette.color(for: provider)
        let accentColor = NSColor(
            srgbRed: CGFloat(accent.red),
            green: CGFloat(accent.green),
            blue: CGFloat(accent.blue),
            alpha: 1)
        let usesBrandColors = !source.isTemplate
        let canvas = NSRect(x: 0, y: 0, width: self.pixelSize, height: self.pixelSize)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        defer { NSGraphicsContext.restoreGraphicsState() }

        let tile = NSBezierPath(roundedRect: canvas, xRadius: self.pixelSize * 0.22, yRadius: self.pixelSize * 0.22)
        (usesBrandColors ? NSColor.white : accentColor).setFill()
        tile.fill()

        let inset = self.pixelSize * 0.2
        let iconRect = canvas.insetBy(dx: inset, dy: inset)
        let glyph = usesBrandColors ? source : self.tinted(
            source,
            color: self.ink(on: accentColor),
            size: iconRect.size)
        glyph.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)

        context.flushGraphics()
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Same rule as `Scripts/build_notifier_icons.swift`.
    private static func ink(on tile: NSColor) -> NSColor {
        let luminance = 0.299 * tile.redComponent + 0.587 * tile.greenComponent + 0.114 * tile.blueComponent
        return luminance > 0.7 ? .black : .white
    }

    private static func tinted(_ image: NSImage, color: NSColor, size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
