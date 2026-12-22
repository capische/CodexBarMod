import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct ProviderNotifierTests {
    /// A stand-in helper that records its command and payload, then ends with `exitCode`.
    private func makeHelpers(exitCode: Int) throws -> (helpers: URL, log: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notifier-\(UUID().uuidString)")
        let executables = root.appendingPathComponent("CodexBarNotifier-claude.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("log")
        let executable = executables.appendingPathComponent("CodexBarNotifier")
        let script = "#!/bin/sh\n{ echo \"$@\"; cat; } > '\(log.path)'\nexit \(exitCode)\n"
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
}
