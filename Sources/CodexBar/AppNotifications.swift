import AppKit
import CodexBarCore
import Foundation
@preconcurrency import UserNotifications

@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNotifications()
    nonisolated static let updateCategoryIdentifier = "codexbar-update-available"
    nonisolated static let resetWakeCategoryIdentifier = "codexbar-reset-wake"
    nonisolated static let quotaWarningCategoryIdentifier = "codexbar-quota-warning"

    private let centerProvider: @Sendable () -> UNUserNotificationCenter
    private let logger = CodexBarLog.logger(LogCategories.notifications)
    private var authorizationTask: Task<Bool, Never>?
    /// Only the app that posted a notification can remove it.
    private var notifiers: [String: ProviderNotifier] = [:]
    private var notifiersAsked: Set<URL> = []
    private var openUpdateSettings: (@MainActor () -> Void)?
    private var resetWakeHandler: (@MainActor (ResetCreditWakeChoice, String) -> Void)?
    var resetWakeChoicePrompt: @MainActor (_ requestIdentifier: String) -> ResetCreditWakeChoice? =
        AppNotifications.askResetWakeChoice
    /// A click can launch the app and arrive before the usage store exists.
    private var pendingResetWake: (choice: ResetCreditWakeChoice, identifier: String)?

    init(centerProvider: @escaping @Sendable () -> UNUserNotificationCenter = { UNUserNotificationCenter.current() }) {
        self.centerProvider = centerProvider
        super.init()
    }

    func configureUpdateAction(_ openSettings: @escaping @MainActor () -> Void) {
        self.openUpdateSettings = openSettings
        guard !Self.isRunningUnderTests else { return }
        self.centerProvider().delegate = self
    }

    func configureResetWakeActions(_ handler: @escaping @MainActor (ResetCreditWakeChoice, String) -> Void) {
        self.resetWakeHandler = handler
        if let pending = self.pendingResetWake {
            self.pendingResetWake = nil
            handler(pending.choice, pending.identifier)
        }
    }

    func postResetWakeOffer(
        plan: ResetCreditWakePlan,
        wakeFailed: Bool,
        isCurrent: @escaping @MainActor () -> Bool,
        onCompletion: @escaping @MainActor (Bool) -> Void)
    {
        guard !Self.isRunningUnderTests else { return }
        // Registered per offer so the button titles follow the current app language.
        self.centerProvider().setNotificationCategories([UNNotificationCategory(
            identifier: Self.resetWakeCategoryIdentifier,
            actions: [
                UNNotificationAction(
                    identifier: ResetCreditWakeChoice.keepAwake.rawValue,
                    title: L("reset_wake_action_keep_awake")),
                UNNotificationAction(
                    identifier: ResetCreditWakeChoice.scheduleWake.rawValue,
                    title: L("reset_wake_action_schedule")),
            ],
            intentIdentifiers: [])])
        let text = Self.resetWakeOfferText(plan.provider)
        self.post(
            idPrefix: "\(plan.provider.rawValue)-reset-wake-offer",
            title: text.title,
            body: wakeFailed ? L("reset_wake_failed_body") : text.body,
            identifier: plan.identifier,
            categoryIdentifier: Self.resetWakeCategoryIdentifier,
            provider: plan.provider,
            isCurrent: isCurrent,
            onCompletion: onCompletion)
    }

    static func resetWakeOfferText(_ provider: UsageProvider) -> (title: String, body: String) {
        // Provider-specific by design: Claude may refuse a reset that Codex would accept, so its offer says so.
        provider == .claude
            ? (L("claude_reset_wake_offer_title"), L("reset_wake_offer_body") + " " + L("claude_reset_wake_offer_note"))
            : (L("reset_wake_offer_title"), L("reset_wake_offer_body"))
    }

    private static func askResetWakeChoice(requestIdentifier: String) -> ResetCreditWakeChoice? {
        guard !self.isRunningUnderTests else { return nil }
        // Provider-specific by design: Codex and Claude are the only providers with automatically used resets.
        let isClaude = ResetCreditWakePlan.expiry(identifier: requestIdentifier, provider: .claude) != nil
        let text = self.resetWakeOfferText(isClaude ? .claude : .codex)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text.title
        alert.informativeText = text.body
        alert.addButton(withTitle: L("reset_wake_action_keep_awake"))
        alert.addButton(withTitle: L("reset_wake_action_schedule"))
        alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1B}"
        NSApp.activate(ignoringOtherApps: true)
        return switch alert.runModal() {
        case .alertFirstButtonReturn: .keepAwake
        case .alertSecondButtonReturn: .scheduleWake
        default: nil
        }
    }

    func handleResponse(categoryIdentifier: String, actionIdentifier: String, requestIdentifier: String = "") {
        if categoryIdentifier == Self.resetWakeCategoryIdentifier {
            // Banners hide the buttons until hovered, so a plain click asks in a dialog instead of doing nothing.
            let choice = actionIdentifier == UNNotificationDefaultActionIdentifier
                ? self.resetWakeChoicePrompt(requestIdentifier)
                : ResetCreditWakeChoice(rawValue: actionIdentifier)
            guard let choice else { return }
            if let handler = self.resetWakeHandler {
                handler(choice, requestIdentifier)
            } else {
                self.pendingResetWake = (choice, requestIdentifier)
            }
            return
        }
        guard categoryIdentifier == Self.updateCategoryIdentifier,
              actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        self.openUpdateSettings?()
    }

    nonisolated static func presentationOptions(
        categoryIdentifier: String,
        hasSound: Bool) -> UNNotificationPresentationOptions
    {
        switch categoryIdentifier {
        case self.updateCategoryIdentifier, self.resetWakeCategoryIdentifier: [.banner, .list]
        case self.quotaWarningCategoryIdentifier where hasSound: [.sound]
        default: []
        }
    }

    nonisolated static func makeNotificationContent(
        title: String,
        body: String,
        badge: NSNumber? = nil,
        soundEnabled: Bool,
        categoryIdentifier: String) -> UNMutableNotificationContent
    {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = soundEnabled ? .default : nil
        content.badge = badge
        content.categoryIdentifier = categoryIdentifier
        return content
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions
    {
        let content = notification.request.content
        return Self.presentationOptions(categoryIdentifier: content.categoryIdentifier, hasSound: content.sound != nil)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async
    {
        let category = response.notification.request.content.categoryIdentifier
        let action = response.actionIdentifier
        let identifier = response.notification.request.identifier
        await self.handleResponse(
            categoryIdentifier: category,
            actionIdentifier: action,
            requestIdentifier: identifier)
    }

    func requestAuthorizationOnStartup() {
        guard !Self.isRunningUnderTests else { return }
        Task { _ = await self.ensureAuthorized() }
    }

    func post(
        idPrefix: String,
        title: String,
        body: String,
        badge: NSNumber? = nil,
        soundEnabled: Bool = true,
        identifier: String? = nil,
        categoryIdentifier: String = "",
        provider: UsageProvider? = nil,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        onCompletion: (@MainActor (Bool) -> Void)? = nil)
    {
        guard !Self.isRunningUnderTests else { return }
        let center = self.centerProvider()
        let logger = self.logger

        Task { @MainActor in
            let content = Self.makeNotificationContent(
                title: title,
                body: body,
                badge: badge,
                soundEnabled: soundEnabled,
                categoryIdentifier: categoryIdentifier)
            let requestIdentifier = identifier ?? "codexbar-\(idPrefix)-\(UUID().uuidString)"
            // Without a fixed identifier nobody can ask for this notification's removal later.
            defer { if identifier == nil { self.notifiers[requestIdentifier] = nil } }

            logger.info("posting", metadata: ["prefix": idPrefix])
            do {
                let delivered = try await Self.deliverIfCurrent(
                    authorize: { await self.ensureAuthorized() },
                    submit: {
                        try await Self.submit(
                            helper: {
                                await self.postWithNotifier(
                                    content, identifier: requestIdentifier, provider: provider)
                            },
                            fallback: {
                                try await Self.add(
                                    content, identifier: requestIdentifier, provider: provider, to: center)
                            },
                            isCurrent: isCurrent)
                    },
                    remove: {
                        await withCheckedContinuation { continuation in
                            self.remove(identifier: requestIdentifier) { continuation.resume() }
                        }
                    },
                    isCurrent: isCurrent)
                onCompletion?(delivered)
            } catch {
                onCompletion?(false)
                let errorText = String(describing: error)
                logger.error("failed to post", metadata: ["prefix": idPrefix, "error": errorText])
            }
        }
    }

    /// A helper can take seconds to answer, so what it could not post is checked again before CodexBar posts it.
    static func submit(
        helper: () async -> Bool,
        fallback: () async throws -> Void,
        isCurrent: () -> Bool) async throws
    {
        if await helper() { return }
        guard isCurrent() else { return }
        try await fallback()
    }

    private static func add(
        _ content: UNMutableNotificationContent,
        identifier: String,
        provider: UsageProvider?,
        to center: UNUserNotificationCenter) async throws
    {
        // Show the provider logo as the banner thumbnail so the provider is recognizable at a glance.
        let attachment = provider.flatMap { ProviderNotificationIcon.attachment(for: $0) }
        if let attachment { content.attachments = [attachment] }
        // macOS moves the file of an accepted notification; one it turned down is left behind.
        let file = attachment?.url
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    /// Buttons and badges belong to CodexBar itself, so those notifications never go through a helper.
    /// Quota warnings have neither; their category only routes the foreground sound.
    private func postWithNotifier(
        _ content: UNNotificationContent,
        identifier: String,
        provider: UsageProvider?) async -> Bool
    {
        guard let provider, content.badge == nil,
              ["", Self.quotaWarningCategoryIdentifier].contains(content.categoryIdentifier),
              let notifier = ProviderNotifier(provider: provider)
        else { return false }
        switch await notifier.post(.init(
            identifier: identifier,
            title: content.title,
            body: content.body,
            sound: content.sound != nil))
        {
        case .posted:
            self.notifiers[identifier] = notifier
            return true
        case .needsPermission:
            // CodexBar posts this one itself; the helper takes over once it is allowed.
            if self.notifiersAsked.insert(notifier.bundleURL).inserted { notifier.requestPermission() }
            return false
        case .unconfirmed:
            // It may be on screen already. Take it back, so CodexBar's own copy does not leave two.
            await notifier.remove(identifier: identifier)
            return false
        case .failed:
            return false
        }
    }

    func remove(identifier: String, completion: @escaping @Sendable () -> Void = {}) {
        guard !Self.isRunningUnderTests else {
            completion()
            return
        }
        if let notifier = self.notifiers.removeValue(forKey: identifier) {
            Task {
                await notifier.remove(identifier: identifier)
                completion()
            }
            return
        }
        let centerProvider = self.centerProvider
        Self.scheduleRemoval(identifiers: [identifier]) { identifiers in
            let center = centerProvider()
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
            completion()
        }
    }

    /// `removePendingNotificationRequests` waits on a synchronous XPC reply from usernotificationsd.
    /// A stalled reply must not freeze a main-actor caller, so removals use a serial utility queue.
    /// The queue preserves removal order without blocking menu interaction.
    nonisolated static func scheduleRemoval(
        identifiers: [String],
        perform: @escaping @Sendable ([String]) -> Void)
    {
        self.removalQueue.async { perform(identifiers) }
    }

    private nonisolated static let removalQueue = DispatchQueue(
        label: "com.steipete.codexbar.notifications.removal",
        qos: .utility)

    @discardableResult
    static func deliverIfCurrent(
        authorize: () async -> Bool,
        submit: () async throws -> Void,
        remove: () async -> Void,
        isCurrent: () -> Bool) async throws -> Bool
    {
        guard isCurrent(), await authorize(), isCurrent() else { return false }
        do {
            try await submit()
        } catch {
            await remove()
            throw error
        }
        guard isCurrent() else {
            await remove()
            return false
        }
        return true
    }

    // MARK: - Private

    private func ensureAuthorized() async -> Bool {
        let task = self.authorizationTask ?? Task { @MainActor in await self.requestAuthorization() }
        self.authorizationTask = task
        let granted = await task.value
        // A later System Settings permission change must be observable after a denied attempt.
        if !granted { self.authorizationTask = nil }
        return granted
    }

    private func requestAuthorization() async -> Bool {
        let center = self.centerProvider()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: return true
        case .denied: return false
        default: return await (try? center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        }
    }

    private static var isRunningUnderTests: Bool {
        // Swift Testing doesn't always set XCTest env vars, and removing XCTest imports from
        // the test target can make NSClassFromString("XCTestCase") return nil. If we're not
        // running inside an app bundle, treat it as "tests/headless" to avoid crashes when
        // accessing UNUserNotificationCenter.
        if Bundle.main.bundleURL.pathExtension != "app" { return true }
        return TestProcessSafety.isRunning
    }
}
