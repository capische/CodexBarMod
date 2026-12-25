import CodexBarCore
import Foundation

/// One choice in the Limit Reset Credits menu: the saved resets it covers and the one that would be used first.
struct UsableResetCredit: Equatable {
    let provider: UsageProvider
    /// Nil for Codex, and for Claude resets whose kind Claude did not describe.
    let kind: ClaudeLimitResetKind?
    let count: Int
    let nextExpiry: Date?
    /// How much of the limit it refills is used, when known.
    let usedPercent: Double?
    /// False when there is none, or when the current login or source cannot use it.
    let isUsable: Bool
    /// The Codex credit that would be used.
    var creditID: String?
    /// Whose Claude resets these are.
    var owner: ClaudeResetCreditOwner?

    /// Below this a reset gives back little, so the confirmation says so.
    static let lowUsagePercent = 50.0

    var title: String {
        switch self.kind {
        case .fable: L("reset_use_fable")
        case .limits: L("reset_use_weekly")
        case nil: L("reset_use_any")
        }
    }

    /// What differs from the reset that is offered now. Empty when it can still be used as confirmed.
    func changes(since current: UsableResetCredit?) -> [String] {
        guard let current else { return ["missing"] }
        return [
            ("notUsable", !current.isUsable),
            ("count", current.count != self.count),
            ("expiry", current.nextExpiry != self.nextExpiry),
            ("credit", current.creditID != self.creditID),
            ("owner", current.owner != self.owner),
        ].filter(\.1).map(\.0)
    }

    func confirmationText(now: Date = Date()) -> String {
        var lines = [
            L("reset_use_confirm_count", self.count),
            L(self.kind == .fable ? "reset_use_confirm_fable" : "reset_use_confirm_limits"),
        ]
        if let nextExpiry {
            lines.append(String(
                format: L("Expires %@"),
                UsageFormatter.resetCountdownDescription(from: nextExpiry, now: now)))
        }
        if let usedPercent, usedPercent < Self.lowUsagePercent {
            lines.append(L("reset_use_confirm_low_usage", Int(usedPercent.rounded())))
        }
        return lines.joined(separator: "\n\n")
    }
}

enum ResetCreditUseOutcome: Equatable {
    case used
    /// Claude only accepts this reset while a usage limit is reached.
    case needsLimit
    /// Nothing was spent.
    case notUsed
    /// No readable answer: it may or may not have been spent.
    case unconfirmed

    /// Nil when the reset was used: the refreshed limits show it, and confetti when that is on.
    var message: String? {
        switch self {
        case .used: nil
        case .needsLimit: L("reset_use_result_needs_limit")
        case .notUsed: L("reset_use_result_not_used")
        case .unconfirmed: L("reset_use_result_unconfirmed")
        }
    }
}

extension UsageStore {
    static let resetCreditUseRetryDelays: [Duration] = [.seconds(5), .seconds(20)]

    func usableResetCredits(for provider: UsageProvider, now: Date = Date()) -> [UsableResetCredit] {
        let snapshot = self.snapshot(for: provider.instanceID)
        let isFree = !self.resetCreditUsesInFlight.contains(provider)
        // Provider-specific by design: Codex has one kind of reset, Claude has separate weekly and Fable ones.
        switch provider {
        case .codex:
            let credits = snapshot?.codexResetCredits?.availableCredits(at: now) ?? []
            let next = credits.min { ($0.expiresAt ?? .distantFuture, $0.id) < ($1.expiresAt ?? .distantFuture, $1.id) }
            return [UsableResetCredit(
                provider: .codex,
                kind: nil,
                count: credits.count,
                nextExpiry: next?.expiresAt,
                usedPercent: [snapshot?.primary, snapshot?.secondary].compactMap { $0?.usedPercent }.max(),
                isUsable: isFree && !credits.isEmpty && self.codexResetCreditAutoApplyContext != nil,
                creditID: next?.id)]
        case .claude:
            let resets = snapshot?.claudeResetCredits?.availableResets(at: now) ?? []
            let canClaim = isFree && self.claudeResetCreditAutoApplyContext != nil
                && self.resetCreditAutoApplyStates[.claude]?.claudeClaimSource != nil
            let fable = snapshot?.extraRateWindows?.first { $0.id == "claude-weekly-scoped-fable" }
            let kinds: [ClaudeLimitResetKind?] = [.limits, .fable] + (resets.contains { $0.kind == nil } ? [nil] : [])
            return kinds.map { kind in
                let matching = resets.filter { $0.kind == kind }
                return UsableResetCredit(
                    provider: .claude,
                    kind: kind,
                    count: matching.count,
                    nextExpiry: matching.compactMap(\.expiresAt).min(),
                    usedPercent: kind == .fable ? fable?.window.usedPercent : snapshot?.secondary?.usedPercent,
                    isUsable: canClaim && !matching.isEmpty,
                    owner: snapshot?.claudeResetCredits?.owner)
            }
        default:
            return []
        }
    }

    /// Uses exactly one reset. Call only after the user confirmed it. Nil when another use is still running.
    func useResetCredit(
        _ credit: UsableResetCredit,
        retryDelays: [Duration] = UsageStore.resetCreditUseRetryDelays) async -> ResetCreditUseOutcome?
    {
        guard !self.resetCreditUsesInFlight.contains(credit.provider) else { return nil }
        // While the confirmation was open the timer may have used one, or the account may have changed.
        let current = self.usableResetCredits(for: credit.provider).first { $0.kind == credit.kind }
        let changes = credit.changes(since: current)
        guard changes.isEmpty else {
            self.resetCreditLogger.warning("Reset not tried: it changed while confirming", metadata: [
                "provider": credit.provider.rawValue,
                "changed": changes.joined(separator: ","),
            ])
            return .notUsed
        }
        self.resetCreditUsesInFlight.insert(credit.provider)
        // Provider-specific by design: each provider has its own redemption contract.
        let outcome: ResetCreditUseOutcome = switch credit.provider {
        case .codex: await self.useCodexResetCredit(id: credit.creditID)
        case .claude: await self.useClaudeReset(credit, retryDelays: retryDelays)
        default: .notUsed
        }
        self.resetCreditUsesInFlight.remove(credit.provider)
        self.resetCreditLogger.warning("Reset use finished", metadata: [
            "provider": credit.provider.rawValue,
            "outcome": "\(outcome)",
        ])
        if outcome == .used {
            NotificationCenter.default.post(
                name: .codexbarResetCreditUsed,
                object: ResetCreditUsedEvent(credit.provider))
        }
        // Not joined to a refresh that is already running: that one may have read the limits before the reset.
        await ProviderInteractionContext.$current.withValue(.background) {
            await self.refreshProvider(credit.provider)
        }
        self.rearmResetCreditAutoApplyIfNeeded(credit.provider)
        return outcome
    }

    private func useCodexResetCredit(id: String?) async -> ResetCreditUseOutcome {
        guard let id, var context = self.codexResetCreditAutoApplyContext else { return .notUsed }
        context.targetCreditID = id
        let redeemer = self._test_codexResetCreditRedeemerOverride ?? { context in
            try await Self.redeemExpiringCodexResetCredit(context: context, leadTime: nil)
        }
        do {
            return try await redeemer(context) == .reset ? .used : .notUsed
        } catch is CodexResetCreditUnconfirmedError {
            // The request may have arrived even though its answer did not.
            return .unconfirmed
        } catch {
            return .notUsed
        }
    }

    private func useClaudeReset(
        _ credit: UsableResetCredit,
        retryDelays: [Duration]) async -> ResetCreditUseOutcome
    {
        // Provider-specific by design: a claim must go out through the Claude source that reported the resets.
        guard let source = self.resetCreditAutoApplyStates[.claude]?.claudeClaimSource else {
            self.resetCreditLogger.warning("Claude reset not tried: no source that can use it")
            return .notUsed
        }
        let claim = ClaudeLimitResetClaim(
            kind: credit.kind, expiry: credit.nextExpiry, source: source, owner: credit.owner)
        return switch await self.runClaudeResetClaim(claim, retryDelays: retryDelays, shouldContinue: { true }) {
        case .reset: .used
        case .needsLimit: .needsLimit
        case .unconfirmed: .unconfirmed
        case .refused, nil: .notUsed
        }
    }
}
