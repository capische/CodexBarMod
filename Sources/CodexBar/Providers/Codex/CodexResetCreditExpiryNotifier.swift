import CodexBarCore
import Foundation

@MainActor
struct CodexResetCreditExpiryNotifier {
    static let expiryWindow: TimeInterval = 3 * 24 * 60 * 60
    static let notificationPrefix = "codex-reset-credit-expiry"
    static let countdownNotificationPrefix = "codex-reset-credit-countdown"
    static let claudeNotificationPrefix = "claude-reset-credit-expiry"
    static let claudeCountdownNotificationPrefix = "claude-reset-credit-countdown"
    static let summaryFingerprintsKey = "codexResetCreditExpirySummaryFingerprints"
    static let maximumRememberedSummaries = 192

    /// Longest first.
    var reminderThresholds: [TimeInterval] = [86400, 3600]
    var userDefaults: UserDefaults = .standard
    var notificationPoster: (String, String, String) -> Void = { prefix, title, body in
        AppNotifications.shared.post(idPrefix: prefix, title: title, body: body)
    }

    func postExpiringCreditsIfNeeded(
        snapshot: CodexRateLimitResetCreditsSnapshot,
        summaryEnabled: Bool = true,
        countdownEnabled: Bool = false,
        resetStyle: ResetTimeDisplayStyle,
        now: Date = Date())
    {
        let credits = snapshot.availableInventory(at: now).credits.map { credit in
            ExpiringResetCredit(id: credit.id, expiresAt: credit.expiresAt)
        }
        self.postIfNeeded(
            credits: credits,
            prefixes: (Self.notificationPrefix, Self.countdownNotificationPrefix),
            enabled: (summaryEnabled, countdownEnabled),
            resetStyle: resetStyle,
            now: now)
    }

    /// Claude reset grants carry no decoded identifier (grant IDs are redemption handles), so each reset is
    /// keyed by its account, its expiry and its ordinal among resets sharing that expiry.
    func postExpiringClaudeCreditsIfNeeded(
        snapshot: ClaudeRateLimitResetCreditsSnapshot,
        account: String? = nil,
        summaryEnabled: Bool = true,
        countdownEnabled: Bool = false,
        resetStyle: ResetTimeDisplayStyle,
        now: Date = Date())
    {
        var ordinals: [Date: Int] = [:]
        let credits: [ExpiringResetCredit] = snapshot.availableResets(at: now).compactMap { reset in
            guard let expiresAt = reset.expiresAt else { return nil }
            let ordinal = ordinals[expiresAt, default: 0]
            ordinals[expiresAt] = ordinal + 1
            let legacyID = "claude-reset-\(ordinal)"
            return ExpiringResetCredit(
                id: account.map { "\(legacyID)\u{1f}\($0)" } ?? legacyID,
                expiresAt: expiresAt,
                kind: reset.kind,
                legacyID: legacyID)
        }
        self.postIfNeeded(
            credits: credits,
            prefixes: (Self.claudeNotificationPrefix, Self.claudeCountdownNotificationPrefix),
            enabled: (summaryEnabled, countdownEnabled),
            resetStyle: resetStyle,
            now: now)
    }

    private func postIfNeeded(
        credits availableCredits: [ExpiringResetCredit],
        prefixes: (summary: String, countdown: String),
        enabled: (summary: Bool, countdown: Bool),
        resetStyle: ResetTimeDisplayStyle,
        now: Date)
    {
        guard enabled.summary || enabled.countdown else { return }
        let expiringCredits = availableCredits.filter { credit in
            guard let expiresAt = credit.expiresAt else { return false }
            return expiresAt > now && expiresAt.timeIntervalSince(now) <= Self.expiryWindow
        }
        guard !expiringCredits.isEmpty else { return }

        let fingerprint = Self.summaryFingerprint(expiringCredits, namespace: prefixes.summary)
        var notifiedFingerprints = self.userDefaults.stringArray(forKey: Self.summaryFingerprintsKey) ?? []
        // Receipts written before accounts were told apart still count, so an upgrade repeats no notice.
        let alreadySent = { [notifiedFingerprints] (credits: [ExpiringResetCredit], threshold: TimeInterval?) in
            [credits, credits.map(\.legacy)].contains {
                notifiedFingerprints.contains(
                    Self.summaryFingerprint($0, threshold: threshold, namespace: prefixes.summary))
            }
        }
        let sendsSummary = enabled.summary && !alreadySent(expiringCredits, nil)
        var reminders: [ExpiringResetCredit] = []
        if enabled.countdown {
            for credit in expiringCredits {
                guard let expiresAt = credit.expiresAt,
                      let threshold = self.reminderThresholds.last(where: { expiresAt.timeIntervalSince(now) <= $0 })
                else { continue }
                guard !alreadySent([credit], threshold) else { continue }
                reminders.append(credit)
                // A late first refresh consumes earlier stages too, so they cannot arrive after the last call.
                for stage in self.reminderThresholds where stage >= threshold {
                    let receipt = Self.summaryFingerprint([credit], threshold: stage, namespace: prefixes.summary)
                    if !notifiedFingerprints.contains(receipt) { notifiedFingerprints.append(receipt) }
                }
            }
        }
        let creditsToPost = sendsSummary ? expiringCredits : reminders
        guard !creditsToPost.isEmpty else { return }
        if sendsSummary { notifiedFingerprints.append(fingerprint) }
        if notifiedFingerprints.count > Self.maximumRememberedSummaries {
            notifiedFingerprints.removeFirst(notifiedFingerprints.count - Self.maximumRememberedSummaries)
        }
        self.userDefaults.set(notifiedFingerprints, forKey: Self.summaryFingerprintsKey)

        guard let presentation = LimitResetCreditsPresentation.make(
            resets: creditsToPost.map { .init(expiresAt: $0.expiresAt, kind: $0.kind) },
            resetStyle: resetStyle,
            now: now)
        else {
            return
        }
        self.notificationPoster(
            sendsSummary ? prefixes.summary : prefixes.countdown,
            L("Limit Reset Credits"),
            presentation.helpText)
    }

    private static func summaryFingerprint(
        _ credits: [ExpiringResetCredit],
        threshold: TimeInterval? = nil,
        namespace: String) -> String
    {
        let material = credits.map { credit in
            "\(credit.id)\u{1f}\(credit.expiresAt?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "\u{1e}") + (threshold.map { "\u{1f}\($0)" } ?? "")
        // Codex receipts keep their original material so upgrades do not replay recorded notices.
        let namespaced = namespace == Self.notificationPrefix ? material : "\(namespace)\u{1d}\(material)"
        return UsageStore.sha256Hex(namespaced)
    }
}

struct ExpiringResetCredit: Equatable {
    let id: String
    let expiresAt: Date?
    /// Only Claude says what a reset gives back. Not part of the receipt, so upgrades repeat no notice.
    var kind: ClaudeLimitResetKind?
    /// The ID older receipts used.
    var legacyID: String?

    var legacy: Self {
        Self(id: self.legacyID ?? self.id, expiresAt: self.expiresAt)
    }
}
