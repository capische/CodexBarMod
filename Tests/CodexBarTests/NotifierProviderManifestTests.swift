import CodexBarCore
import Foundation
import Testing

/// `Scripts/package_app.sh` builds one notification helper per manifest line, and a shell script cannot read the
/// provider registry. After adding or restyling a provider, rewrite the manifest with
/// `CODEXBAR_UPDATE_NOTIFIER_MANIFEST=1 swift test --filter NotifierProviderManifestTests`.
struct NotifierProviderManifestTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test
    func `every provider has a notification helper with its own logo and color`() throws {
        let resources = Self.root.appendingPathComponent("Sources/CodexBar/Resources")
        var lines: [String] = []
        for provider in UsageProvider.allCases {
            let descriptor = ProviderDescriptorRegistry.descriptor(for: provider)
            let brandLogos = ["svg", "png"].map { "Brand-ProviderIcon-\(provider.rawValue).\($0)" }
            let monochromeLogo = "\(descriptor.branding.iconResourceName).svg"
            let logo = try #require((brandLogos + [monochromeLogo]).first {
                FileManager.default.fileExists(atPath: resources.appendingPathComponent($0).path)
            }, "No logo for \(provider.rawValue)")
            let name = descriptor.metadata.displayName
            // The packaging script only escapes ampersands for the helper's Info.plist.
            #expect(name.rangeOfCharacter(from: CharacterSet(charactersIn: "<>\t\n")) == nil)
            let color = descriptor.branding.color
            let hex = [color.red, color.green, color.blue]
                .map { String(format: "%02X", Int(($0 * 255).rounded())) }
                .joined()
            lines.append([provider.rawValue, name, logo, logo == monochromeLogo ? hex : "FFFFFF"]
                .joined(separator: "\t"))
        }
        let expected = lines.joined(separator: "\n") + "\n"
        let manifest = Self.root.appendingPathComponent("Scripts/notifier_providers.tsv")
        if ProcessInfo.processInfo.environment["CODEXBAR_UPDATE_NOTIFIER_MANIFEST"] == "1" {
            try Data(expected.utf8).write(to: manifest)
        }
        #expect(try String(contentsOf: manifest, encoding: .utf8) == expected)
    }
}
