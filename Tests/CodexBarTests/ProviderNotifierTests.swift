import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct ProviderNotifierTests {
    /// A stand-in helper that records its command and payload, then ends with `exitCode`.
    private func makeHelpers(exitCode: Int, script: String? = nil) throws -> (helpers: URL, log: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notifier-\(UUID().uuidString)")
        let executables = root.appendingPathComponent("CodexBarNotifier-claude.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("log")
        let executable = executables.appendingPathComponent("CodexBarNotifier")
        let script = script ?? "#!/bin/sh\n{ echo \"$@\"; cat; } > '\(log.path)'\nexit \(exitCode)\n"
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (root, log)
    }

    @Test(arguments: [
        (0, ProviderNotifier.PostResult.posted), (1, .failed), (3, .failed), (4, .needsPermission),
    ])
    func `only an accepted notification counts as posted and its text stays out of the arguments`(
        exitCode: Int,
        expected: ProviderNotifier.PostResult) async throws
    {
        let (helpers, log) = try self.makeHelpers(exitCode: exitCode)
        defer { try? FileManager.default.removeItem(at: helpers) }
        let notifier = try #require(ProviderNotifier(provider: .claude, helpersURL: helpers))
        let payload = ProviderNotifier.Payload(identifier: "id-1", title: "Title", body: "Account a@b.c", sound: true)
        #expect(await notifier.post(payload) == expected)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(lines.first == "post")
        #expect(try JSONDecoder()
            .decode(ProviderNotifier.Payload.self, from: Data(#require(lines.last).utf8)) == payload)
    }

    @Test
    func `providers without a packaged helper have no notifier`() throws {
        let (helpers, _) = try self.makeHelpers(exitCode: 0)
        defer { try? FileManager.default.removeItem(at: helpers) }
        #expect(ProviderNotifier(provider: .codex, helpersURL: helpers) == nil)
    }

    @Test
    func `a helper that ends before reading fails instead of ending CodexBar`() async throws {
        let (helpers, _) = try self.makeHelpers(exitCode: 1, script: "#!/bin/sh\nexit 1\n")
        defer { try? FileManager.default.removeItem(at: helpers) }
        let notifier = try #require(ProviderNotifier(provider: .claude, helpersURL: helpers))
        // More than the pipe holds, so the write is still going on when the helper ends.
        let body = String(repeating: "x", count: 1 << 20)
        #expect(await notifier.post(.init(identifier: "id", title: nil, body: body, sound: nil)) == .failed)
    }

    @Test
    func `a helper that ignores the request to end is stopped`() async throws {
        let (helpers, _) = try self.makeHelpers(
            exitCode: 0, script: "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n")
        defer { try? FileManager.default.removeItem(at: helpers) }
        var notifier = try #require(ProviderNotifier(provider: .claude, helpersURL: helpers))
        notifier.timeout = .milliseconds(300)
        notifier.terminationGrace = .milliseconds(100)
        #expect(await notifier.post(.init(identifier: "id")) == .unconfirmed)
    }

    @Test
    @MainActor
    func `what a helper could not post is dropped once it is outdated`() async throws {
        for (posted, current, expected) in [(true, true, 0), (false, true, 1), (false, false, 0)] {
            var isCurrent = true
            var fallbacks = 0
            try await AppNotifications.submit(
                helper: {
                    isCurrent = current
                    return posted
                },
                fallback: { fallbacks += 1 },
                isCurrent: { isCurrent })
            #expect(fallbacks == expected)
        }
    }

    @Test
    @MainActor
    func `a light accent color gets a dark logo`() throws {
        let data = try #require(ProviderNotificationIcon.pngData(for: .vercel))
        let bitmap = try #require(NSBitmapImageRep(data: data))
        let center = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
        #expect(center.brightnessComponent < 0.2)
    }
}
