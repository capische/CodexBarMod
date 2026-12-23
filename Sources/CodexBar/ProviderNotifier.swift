import CodexBarCore
import CoreServices
import Foundation

/// A helper app that posts a provider's notifications under an icon of its own: the provider logo with a small
/// CodexBar badge. Providers without a packaged helper keep posting from CodexBar itself.
struct ProviderNotifier {
    struct Payload: Codable, Equatable {
        var identifier: String
        var title: String?
        var body: String?
        var sound: Bool?
    }

    enum PostResult: Equatable {
        case posted
        /// The user has not been asked yet whether this helper may send notifications.
        case needsPermission
        /// macOS did not take the notification.
        case failed
        /// The helper was stopped before it answered, so the notification may already be on screen.
        case unconfirmed
    }

    static let timeout: Duration = .seconds(15)
    /// How long a helper may take to end by itself once asked to. A suspended one never does.
    static let terminationGrace: Duration = .seconds(2)
    let bundleURL: URL
    var timeout = Self.timeout
    var terminationGrace = Self.terminationGrace

    init?(
        provider: UsageProvider,
        helpersURL: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true))
    {
        let url = helpersURL.appendingPathComponent("CodexBarNotifier-\(provider.rawValue).app", isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: Self.executableURL(url).path) else { return nil }
        self.bundleURL = url
    }

    private static let couldNotRun: Int32 = -1

    private static func executableURL(_ bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("Contents/MacOS/CodexBarNotifier")
    }

    /// `.posted` only when macOS accepted the notification from the helper.
    func post(_ payload: Payload) async -> PostResult {
        // Notifications need a registered bundle, and nested apps are not always discovered on their own.
        LSRegisterURL(self.bundleURL as CFURL, false)
        return switch await self.run("post", payload) {
        case 0: .posted
        case 4: .needsPermission
        case nil: .unconfirmed
        default: .failed
        }
    }

    /// Shows the macOS permission prompt. The helper stays open until it is answered, because ending it early
    /// could leave the helper without permission.
    func requestPermission() {
        let process = Process()
        process.executableURL = Self.executableURL(self.bundleURL)
        process.arguments = ["authorize"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    func remove(identifier: String) async {
        _ = await self.run("remove", Payload(identifier: identifier))
    }

    /// The helper's exit status, or nil when it had to be stopped. A helper that cannot run counts as an exit.
    private func run(_ command: String, _ payload: Payload) async -> Int32? {
        guard let data = try? JSONEncoder().encode(payload) else { return Self.couldNotRun }
        let process = Process()
        process.executableURL = Self.executableURL(self.bundleURL)
        process.arguments = [command]
        let input = Pipe()
        // A helper that ends before reading must fail the write below instead of ending CodexBar with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exits = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { exits.continuation.yield($0.terminationStatus) }
        do { try process.run() } catch { return Self.couldNotRun }
        // Payloads are far smaller than the pipe buffer, so this cannot block on a stuck helper.
        try? input.fileHandleForWriting.write(contentsOf: data)
        try? input.fileHandleForWriting.close()
        let timeout = Task {
            try await Task.sleep(for: self.timeout)
            process.terminate()
            try await Task.sleep(for: self.terminationGrace)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer { timeout.cancel() }
        for await status in exits.stream {
            return process.terminationReason == .exit ? status : nil
        }
        return nil
    }
}
