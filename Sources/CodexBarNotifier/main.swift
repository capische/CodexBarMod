import AppKit
@preconcurrency import UserNotifications

/// Posts notifications under its own bundle, because macOS always draws the icon of the sending app.
/// CodexBar runs it with a command and a JSON payload on stdin (never argv: the text can name an account).
/// macOS starts it without a command when one of its notifications is clicked; there is nothing to do then.
private struct Payload: Decodable {
    var identifier: String
    var title: String?
    var body: String?
    var sound: Bool?
}

/// Read by `ProviderNotifier` in CodexBar.
private enum ExitCode {
    static let delivered: Int32 = 0
    static let failed: Int32 = 1
    static let notAllowed: Int32 = 3
    /// Nobody has answered the permission request yet; `authorize` asks.
    static let notDetermined: Int32 = 4
    static let usage: Int32 = 64
}

private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification) async -> UNNotificationPresentationOptions
    {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_: UNUserNotificationCenter, didReceive _: UNNotificationResponse) async {
        exit(ExitCode.delivered)
    }
}

private func post(_ payload: Payload, to center: UNUserNotificationCenter) async -> Int32 {
    switch await center.notificationSettings().authorizationStatus {
    case .authorized, .provisional: break
    case .notDetermined: return ExitCode.notDetermined
    default: return ExitCode.notAllowed
    }
    let content = UNMutableNotificationContent()
    content.title = payload.title ?? ""
    content.body = payload.body ?? ""
    content.sound = payload.sound == true ? .default : nil
    do {
        try await center.add(UNNotificationRequest(identifier: payload.identifier, content: content, trigger: nil))
        return ExitCode.delivered
    } catch {
        return ExitCode.failed
    }
}

private func run(_ command: String, center: UNUserNotificationCenter) async -> Int32 {
    if command == "status" {
        let status = await center.notificationSettings().authorizationStatus
        let delivered = await center.deliveredNotifications().count
        print("authorization=\(status.rawValue) delivered=\(delivered)")
        return ExitCode.delivered
    }
    if command == "authorize" {
        // Waits for as long as the prompt is open.
        let granted = await (try? center.requestAuthorization(options: [.alert, .sound])) ?? false
        return granted ? ExitCode.delivered : ExitCode.notAllowed
    }
    guard let payload = try? JSONDecoder().decode(Payload.self, from: FileHandle.standardInput.readDataToEndOfFile())
    else { return ExitCode.usage }
    switch command {
    case "post":
        return await post(payload, to: center)
    case "remove":
        center.removePendingNotificationRequests(withIdentifiers: [payload.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [payload.identifier])
        // Removal is asynchronous; this round trip lets it finish before the process ends.
        _ = await center.deliveredNotifications()
        return ExitCode.delivered
    default:
        return ExitCode.usage
    }
}

guard Bundle.main.bundleURL.pathExtension == "app" else {
    fputs("CodexBarNotifier must run from its app bundle.\n", stderr)
    exit(ExitCode.usage)
}

private let delegate = Delegate()
private let center = UNUserNotificationCenter.current()
center.delegate = delegate
private let command = CommandLine.arguments.dropFirst().first { ["post", "remove", "status", "authorize"].contains($0) }
Task {
    if let command { await exit(run(command, center: center)) }
    // Launched by a click: let macOS hand over the response, then leave.
    try? await Task.sleep(for: .seconds(5))
    exit(ExitCode.delivered)
}

NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
