import CodexBarCore
import Foundation

extension UsageStore {
    func applyClaudeResetCredit(
        expiry: Date,
        retryDelays: [Duration] = ResetCreditAutoApplyPlanner.retryDelays) async
    {
        let minutes = Int(self.resetCreditAutoApplyLeadTime(for: .claude) / 60)
        let kind = self.claudeResetKind(expiry: expiry)
        let outcome = await self.claimClaudeReset(expiry: expiry, retryDelays: retryDelays)
        guard outcome == .reset else {
            // Nothing was confirmed as used, so the user gets the remaining minutes to do it by hand.
            AppNotifications.shared.post(
                idPrefix: "claude-reset-credit-last-call",
                title: Self.claudeResetTitle("claude_reset_credit_last_call_title", kind: kind),
                body: String(
                    format: L(outcome == .needsLimit
                        ? "claude_reset_credit_needs_limit_body"
                        : "claude_reset_credit_last_call_body"),
                    minutes),
                provider: .claude,
                isCurrent: { [weak self] in self?.isResetCreditAutoApplyEnabled(.claude) ?? false })
            return
        }
        AppNotifications.shared.post(
            idPrefix: "claude-reset-credit-auto-applied",
            title: Self.claudeResetTitle("claude_reset_credit_applied_title", kind: kind),
            body: L("auto_apply_reset_credit_applied_body"),
            provider: .claude)
        await ProviderInteractionContext.$current.withValue(.background) {
            await self.refreshProvider(.claude, coalesceIfRefreshing: true)
        }
    }

    /// Nil when resets of different kinds share the expiry, because Claude decides which one is used.
    func claudeResetKind(expiry: Date) -> ClaudeLimitResetKind? {
        let resets = self.snapshot(for: UsageProvider.claude.instanceID)?.claudeResetCredits?.resets ?? []
        let kinds = resets.filter { $0.expiresAt == expiry }.map(\.kind)
        guard let first = kinds.first, kinds.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func claudeResetTitle(_ key: String, kind: ClaudeLimitResetKind?) -> String {
        kind.map { "\(L(key)) · \($0.title)" } ?? L(key)
    }

    /// Retries only while the answer is unknown. One claim object spans the retries, so a reset that a lost answer
    /// already spent is recognized from the inventory instead of being claimed twice.
    func claimClaudeReset(expiry: Date, retryDelays: [Duration]) async -> ClaudeLimitResetClaimOutcome? {
        guard let source = self.resetCreditAutoApplyStates[.claude]?.claudeClaimSource else { return nil }
        return await self.runClaudeResetClaim(
            ClaudeLimitResetClaim(expiry: expiry, source: source),
            retryDelays: retryDelays,
            // Turning the setting or Claude off stops the retries.
            shouldContinue: { self.isResetCreditAutoApplyEnabled(.claude) && expiry > Date() })
    }

    func runClaudeResetClaim(
        _ claim: ClaudeLimitResetClaim,
        retryDelays: [Duration],
        shouldContinue: @MainActor () -> Bool) async -> ClaudeLimitResetClaimOutcome?
    {
        guard let context = self.claudeResetCreditAutoApplyContext else { return nil }
        let pass = self._test_claudeResetClaimPassOverride ?? { claim in
            await claim.pass {
                // Nobody may be present: never prompt.
                await ProviderInteractionContext.$current.withValue(.background) {
                    _ = await ProviderDescriptorRegistry.descriptor(for: .claude).fetchOutcome(context: context)
                }
            }
        }
        var outcome: ClaudeLimitResetClaimOutcome?
        for delay in [.zero] + retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard shouldContinue() else { return outcome }
            let answer = await pass(claim)
            // A pass that could not read the inventory does not undo an earlier claim that may have arrived.
            outcome = answer ?? outcome
            guard outcome == nil || outcome == .unconfirmed else { return outcome }
        }
        return outcome
    }
}
