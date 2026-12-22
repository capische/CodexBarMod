import CodexBarCore
import Foundation

/// Credentials scope captured from the ambient Codex refresh, so an auto-apply redeems for the same account
/// whose inventory scheduled it.
struct CodexResetCreditAutoApplyContext: Sendable, Equatable {
    @ProcessEnvironment var env: [String: String]
    let workspaceAccountID: String?
}

struct ResetCreditAutoApplyState {
    var fireDate: Date?
    var targetExpiry: Date?
    var task: Task<Void, Never>?
    /// Expiries already handled (applied, reminded, or failed), so a refresh never repeats an attempt.
    var handledExpiries: Set<Date> = []
    /// The source that reported the current Claude inventory. Any other one may belong to a different account.
    var claudeClaimSource: ClaudeLimitResetClaim.Source?
}

enum ResetCreditAutoApplyPlanner {
    /// Extra window accepted by the redeem call to absorb timer and clock jitter.
    static let redeemSlack: TimeInterval = 2 * 60
    static let maximumHandledExpiries = 64
    /// Waits for a usable connection and login before and during a redemption, e.g. Wi-Fi rejoining after a wake.
    static let retryDelays: [Duration] = [.seconds(20), .seconds(60)]

    /// The soonest still-valid expiry that has not been handled yet, and when to act on it.
    static func plan(
        expirations: [Date],
        handledExpiries: Set<Date>,
        leadTime: TimeInterval,
        now: Date) -> (expiry: Date, fireDate: Date)?
    {
        guard let expiry = expirations
            .filter({ $0 > now && !handledExpiries.contains($0) })
            .min()
        else { return nil }
        return (expiry, max(now, expiry.addingTimeInterval(-leadTime)))
    }
}

extension UsageStore {
    typealias CodexResetCreditRedeemer = @Sendable (CodexResetCreditAutoApplyContext) async throws
        -> CodexRateLimitResetCreditRedemption?
    typealias ClaudeResetClaimPass = @Sendable (ClaudeLimitResetClaim) async -> ClaudeLimitResetClaimOutcome?

    /// Remembers whose credentials the ambient refresh uses. Token-account refreshes never arm auto-apply.
    func captureResetCreditAutoApplyContext(
        provider: UsageProvider,
        tokenAccount: ProviderTokenAccount?,
        fetchContext: ProviderFetchContext)
    {
        // Provider-specific by design: only Codex and Claude resets can be applied, each in its own scope.
        if provider == .claude {
            self.claudeResetCreditAutoApplyContext = tokenAccount == nil ? fetchContext : nil
            return
        }
        guard provider == .codex, tokenAccount == nil else { return }
        self.codexResetCreditAutoApplyContext = CodexResetCreditAutoApplyContext(
            env: fetchContext.env,
            workspaceAccountID: fetchContext.codexWorkspaceID)
    }

    /// Arms (or re-arms) a timer that fires at the chosen time before the soonest reset credit expires.
    /// Codex credits are redeemed directly; a saved Claude reset is claimed through a Claude usage fetch.
    func scheduleResetCreditAutoApply(
        provider: UsageProvider,
        snapshot: UsageSnapshot,
        sourceLabel: String,
        now: Date = Date())
    {
        // Provider-specific by design: only Codex and Claude report saved reset credits, each in its own snapshot.
        guard provider == .codex || provider == .claude else { return }
        var state = self.resetCreditAutoApplyStates[provider] ?? ResetCreditAutoApplyState()
        let expirations: [Date] = switch provider {
        case .codex: snapshot.codexResetCredits?.availableCredits(at: now).compactMap(\.expiresAt) ?? []
        case .claude: snapshot.claudeResetCredits?.availableExpirations(at: now).compactMap(\.self) ?? []
        default: []
        }
        if provider == .claude {
            // Without a source that can claim, Claude still gets a reminder.
            state.claudeClaimSource = self.claudeResetCreditAutoApplyContext == nil
                ? nil
                : ClaudeLimitResetClaim.Source(rawValue: sourceLabel)
        }
        let enabled = self.isResetCreditAutoApplyEnabled(provider)
        let leadTime = self.resetCreditAutoApplyLeadTime(for: provider)
        // A refresh that could not read the Codex inventory says nothing about the credit, so stay armed.
        if enabled, provider == .codex, snapshot.codexResetCredits == nil, state.task != nil { return }
        guard enabled,
              provider != .codex || self.codexResetCreditAutoApplyContext != nil,
              let plan = ResetCreditAutoApplyPlanner.plan(
                  expirations: expirations,
                  handledExpiries: state.handledExpiries,
                  leadTime: leadTime,
                  now: now)
        else {
            state.task?.cancel()
            state.task = nil
            state.fireDate = nil
            state.targetExpiry = nil
            self.resetCreditAutoApplyStates[provider] = state
            self.resetCreditWakeCoordinators[provider]?.update(expiry: nil)
            return
        }
        // Provider-specific by design: Claude without a claim source only gets a reminder, which needs no awake Mac.
        let canApply = provider != .claude || state.claudeClaimSource != nil
        self.resetCreditWakeCoordinators[provider]?.update(
            expiry: canApply ? plan.expiry : nil,
            leadTime: leadTime)
        if state.task != nil, state.fireDate == plan.fireDate, state.targetExpiry == plan.expiry {
            self.resetCreditAutoApplyStates[provider] = state
            return
        }

        state.task?.cancel()
        state.fireDate = plan.fireDate
        state.targetExpiry = plan.expiry
        let delay = plan.fireDate.timeIntervalSince(now)
        state.task = Task { @MainActor [weak self] in
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.performResetCreditAutoApply(provider: provider, expiry: plan.expiry)
        }
        self.resetCreditAutoApplyStates[provider] = state
    }

    private func performResetCreditAutoApply(provider: UsageProvider, expiry: Date) async {
        var state = self.resetCreditAutoApplyStates[provider] ?? ResetCreditAutoApplyState()
        state.task = nil
        state.fireDate = nil
        state.targetExpiry = nil
        // The user is using a reset right now. The refresh after it arms this again if one is still left.
        guard self.resetCreditUsesInFlight.insert(provider).inserted else {
            self.resetCreditAutoApplyStates[provider] = state
            return
        }
        defer { self.resetCreditUsesInFlight.remove(provider) }
        state.handledExpiries.insert(expiry)
        if state.handledExpiries.count > ResetCreditAutoApplyPlanner.maximumHandledExpiries,
           let oldest = state.handledExpiries.min()
        {
            state.handledExpiries.remove(oldest)
        }
        self.resetCreditAutoApplyStates[provider] = state
        self.resetCreditWakeCoordinators[provider]?.update(expiry: nil)
        guard self.isResetCreditAutoApplyEnabled(provider), expiry > Date() else { return }

        // The coordinator let go above; hold the Mac awake for the attempt itself.
        let assertion = AgentSessionPowerAssertion.resetCredit.acquire()
        defer { assertion.map(AgentSessionPowerAssertion.resetCredit.release) }
        // Provider-specific by design: each provider has its own redemption contract.
        switch provider {
        case .codex: await self.applyCodexResetCredit()
        case .claude: await self.applyClaudeResetCredit(expiry: expiry)
        default: break
        }
    }

    func isResetCreditAutoApplyEnabled(_ provider: UsageProvider) -> Bool {
        self.settings.isResetCreditOptionEnabled(.autoApply, for: provider) && self.isEnabled(provider)
    }

    /// Changes one provider's option and acts on it now instead of at the next scheduled refresh.
    /// `minutes` keeps the stored time when nil.
    func setResetCreditOption(
        _ option: ResetCreditOption,
        enabled: Bool,
        minutes: [Int]? = nil,
        for provider: UsageProvider)
    {
        if let minutes { self.settings.setResetCreditMinutes(option, minutes: minutes, for: provider) }
        self.settings.setResetCreditOption(option, enabled: enabled, for: provider)
        // A new time must not fire at the old one, so it is armed again from the refresh below.
        if option == .autoApply { self.disarmResetCreditAutoApply(provider) }
        guard enabled, self.startupBehavior.automaticallyStartsBackgroundWork else { return }
        // Arming needs the inventory, source and account of a real refresh.
        Task { @MainActor [weak self] in
            await ProviderInteractionContext.$current.withValue(.background) {
                await self?.refreshProvider(provider, coalesceIfRefreshing: true)
            }
        }
    }

    func resetCreditAutoApplyLeadTime(for provider: UsageProvider) -> TimeInterval {
        TimeInterval((self.settings.resetCreditMinutes(.autoApply, for: provider).first ?? 10) * 60)
    }

    private func disarmResetCreditAutoApply(_ provider: UsageProvider) {
        self.resetCreditAutoApplyStates[provider]?.task?.cancel()
        self.resetCreditAutoApplyStates[provider]?.task = nil
        self.resetCreditAutoApplyStates[provider]?.fireDate = nil
        self.resetCreditAutoApplyStates[provider]?.targetExpiry = nil
        self.resetCreditWakeCoordinators[provider]?.update(expiry: nil)
    }

    func handleResetCreditWakeChoice(_ choice: ResetCreditWakeChoice, identifier: String) {
        self.resetCreditWakeCoordinators.values.forEach { $0.handle(choice, identifier: identifier) }
    }

    func makeResetCreditWakeCoordinators() -> [UsageProvider: ResetCreditWakeCoordinator] {
        // Provider-specific by design: waking the Mac only helps providers whose resets are applied automatically.
        [
            .codex: self.makeResetCreditWakeCoordinator(.codex, prompt: "reset_wake_admin_prompt"),
            .claude: self.makeResetCreditWakeCoordinator(.claude, prompt: "claude_reset_wake_admin_prompt"),
        ]
    }

    private func makeResetCreditWakeCoordinator(
        _ provider: UsageProvider,
        prompt: String) -> ResetCreditWakeCoordinator
    {
        let isEnabled: @MainActor () -> Bool = { [weak self] in self?.isResetCreditAutoApplyEnabled(provider) ?? false }
        return ResetCreditWakeCoordinator(provider: provider, dependencies: .init(
            userDefaults: self.settings.userDefaults,
            powerAssertion: .resetCredit,
            scheduleWake: { wakeDate in
                try await SystemWakeScheduler.schedule(wakeDate: wakeDate, prompt: L(prompt))
            },
            postOffer: { plan, wakeFailed in
                AppNotifications.shared.postResetWakeOffer(plan: plan, wakeFailed: wakeFailed, isCurrent: isEnabled)
            },
            isEnabled: isEnabled))
    }

    private func applyCodexResetCredit() async {
        // Provider-specific by design: this redeems a Codex credit with the ambient Codex login.
        await self.refreshCodexLoginForRedemption()
        guard let context = self.codexResetCreditAutoApplyContext else { return }
        // Provider-specific by design: the Codex window follows the time chosen for Codex.
        let leadTime = self.resetCreditAutoApplyLeadTime(for: .codex)
        let redeemer = self._test_codexResetCreditRedeemerOverride ?? { context in
            try await Self.redeemExpiringCodexResetCredit(context: context, leadTime: leadTime)
        }
        do {
            // Every other outcome leaves nothing for the user to act on, so only a real reset is announced.
            guard try await redeemer(context) == .reset else { return }
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-applied",
                title: L("auto_apply_reset_credit_applied_title"),
                body: L("auto_apply_reset_credit_applied_body"),
                provider: .codex)
            await ProviderInteractionContext.$current.withValue(.background) {
                await self.refreshProvider(.codex, coalesceIfRefreshing: true)
            }
        } catch is CancellationError {
            return
        } catch {
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-apply-failed",
                title: L("auto_apply_reset_credit_failed_title"),
                body: L("auto_apply_reset_credit_failed_body"),
                provider: .codex)
        }
    }

    /// The redemption never renews an access token itself. A usage refresh does, through the Codex CLI fallback, so
    /// give it a few chances when the token expired while the Mac slept. Nobody may be present: never prompt.
    private func refreshCodexLoginForRedemption() async {
        for delay in [.zero] + ResetCreditAutoApplyPlanner.retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            await ProviderInteractionContext.$current.withValue(.background) {
                // Provider-specific by design: only the Codex login is used for a redemption.
                await self.refreshProvider(.codex, coalesceIfRefreshing: true)
            }
            guard let context = self.codexResetCreditAutoApplyContext,
                  let credentials = try? CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env),
                  credentials.needsRefresh
            else { return }
        }
    }

    nonisolated static func redeemExpiringCodexResetCredit(
        context: CodexResetCreditAutoApplyContext,
        leadTime: TimeInterval?) async throws -> CodexRateLimitResetCreditRedemption?
    {
        try Task.checkCancellation()
        let credentials = try CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env)
        // The usage strategy owns token refreshes; a stale token is reported instead of renewed here.
        guard !credentials.needsRefresh else { throw CodexOAuthFetchError.unauthorized }
        return try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: credentials.accessToken,
            accountId: context.workspaceAccountID ?? credentials.accountId,
            leadTime: leadTime.map { $0 + ResetCreditAutoApplyPlanner.redeemSlack },
            connectionRetryDelays: ResetCreditAutoApplyPlanner.retryDelays,
            env: context.env)
    }
}
