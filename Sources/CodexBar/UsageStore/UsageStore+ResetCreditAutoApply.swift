import CodexBarCore
import Foundation

/// Credentials scope captured from the ambient Codex refresh, so an auto-apply redeems for the same account
/// whose inventory scheduled it.
struct CodexResetCreditAutoApplyContext: Sendable, Equatable {
    @ProcessEnvironment var env: [String: String]
    let workspaceAccountID: String?
    /// The only credit a redemption may spend. IDs are unique, so this also rules out another account's credits.
    var targetCreditID: String?
}

/// One saved reset auto-apply can act on.
struct ResetCreditTarget: Equatable {
    /// The Codex credit, or the Claude account and expiry.
    let id: String
    let expiry: Date

    /// Tells equal expiries of different accounts apart in wake-up offers, without naming the account.
    var tag: String {
        String(UsageStore.sha256Hex(self.id).prefix(12))
    }
}

struct ResetCreditAutoApplyState {
    var fireDate: Date?
    var target: ResetCreditTarget?
    var task: Task<Void, Never>?
    /// Resets already handled (applied, reminded, or failed) by ID, so a refresh never repeats an attempt.
    var handled: [String: Date] = [:]
    /// A timer that was due while another reset was being used. It is armed again once that one is done.
    var needsRearm = false
    /// The source and owner that reported the current Claude inventory. Any other may be a different account.
    var claudeClaimSource: ClaudeLimitResetClaim.Source?
    var claudeOwner: ClaudeResetCreditOwner?

    var targetExpiry: Date? {
        self.target?.expiry
    }

    mutating func clearTimer() {
        self.task?.cancel()
        self.task = nil
        self.fireDate = nil
        self.target = nil
    }
}

enum ResetCreditAutoApplyPlanner {
    /// Extra window accepted by the redeem call to absorb timer and clock jitter.
    static let redeemSlack: TimeInterval = 2 * 60
    static let maximumHandled = 64
    /// Waits for a usable connection and login before and during a redemption, e.g. Wi-Fi rejoining after a wake.
    static let retryDelays: [Duration] = [.seconds(20), .seconds(60)]

    /// The soonest still-valid reset that has not been handled yet, and when to act on it.
    static func plan(
        targets: [ResetCreditTarget],
        handled: [String: Date],
        leadTime: TimeInterval,
        now: Date) -> (target: ResetCreditTarget, fireDate: Date)?
    {
        guard let target = targets
            .filter({ $0.expiry > now && handled[$0.id] == nil })
            .min(by: { ($0.expiry, $0.id) < ($1.expiry, $1.id) })
        else { return nil }
        return (target, max(now, target.expiry.addingTimeInterval(-leadTime)))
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
        guard tokenAccount == nil else {
            self.clearResetCreditAutoApplyContext(provider)
            return
        }
        // Provider-specific by design: only Codex and Claude resets can be applied, each in its own scope.
        if provider == .claude {
            self.claudeResetCreditAutoApplyContext = fetchContext
            return
        }
        guard provider == .codex else { return }
        self.codexResetCreditAutoApplyContext = CodexResetCreditAutoApplyContext(
            env: fetchContext.env,
            workspaceAccountID: fetchContext.codexWorkspaceID)
    }

    /// A selected token account is shown now. The ambient login must not be used for the resets it lists.
    func clearResetCreditAutoApplyContext(_ provider: UsageProvider) {
        // Provider-specific by design: only Codex and Claude have resets to use.
        switch provider {
        case .codex: self.codexResetCreditAutoApplyContext = nil
        case .claude:
            self.claudeResetCreditAutoApplyContext = nil
            self.resetCreditAutoApplyStates[provider]?.claudeClaimSource = nil
        default: return
        }
        self.disarmResetCreditAutoApply(provider)
    }

    /// Several Codex accounts are refreshed in their own pass. The active one gets what a single account does.
    func handleSelectedCodexResetCredits(
        _ snapshot: UsageSnapshot,
        account: CodexVisibleAccount,
        sourceLabel: String)
    {
        // Provider-specific by design: only Codex refreshes several accounts by login instead of by token.
        let provider = UsageProvider.codex
        self.handleCodexResetCreditNotifications(snapshot: snapshot)
        self.captureResetCreditAutoApplyContext(
            provider: provider,
            tokenAccount: self.settings.effectiveSelectedTokenAccount(for: provider),
            fetchContext: self.makeFetchContext(
                provider: provider, override: nil, codexActiveSourceOverride: account.selectionSource))
        self.scheduleResetCreditAutoApply(provider: provider, snapshot: snapshot, sourceLabel: sourceLabel)
    }

    /// Token accounts only get reminders, because their resets cannot be used from here.
    func handleTokenAccountResetCredits(
        _ snapshot: UsageSnapshot,
        provider: UsageProvider,
        account: ProviderTokenAccount?)
    {
        // Provider-specific by design: Claude is the only provider whose token accounts report saved resets.
        guard provider == .claude else { return }
        self.handleClaudeResetCreditNotifications(
            snapshot: snapshot, tokenAccount: Self.warningTokenAccountDiscriminator(account))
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
        state.needsRearm = false
        let targets = Self.resetCreditTargets(provider: provider, snapshot: snapshot, now: now)
        if provider == .claude {
            state.claudeOwner = snapshot.claudeResetCredits?.owner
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
                  targets: targets,
                  handled: state.handled,
                  leadTime: leadTime,
                  now: now)
        else {
            state.clearTimer()
            self.resetCreditAutoApplyStates[provider] = state
            self.resetCreditWakeCoordinators[provider]?.update(expiry: nil)
            return
        }
        // Provider-specific by design: Claude without a claim source only gets a reminder, which needs no awake Mac.
        let canApply = provider != .claude || state.claudeClaimSource != nil
        self.resetCreditWakeCoordinators[provider]?.update(
            expiry: canApply ? plan.target.expiry : nil,
            leadTime: leadTime,
            tag: plan.target.tag)
        if state.task != nil, state.fireDate == plan.fireDate, state.target == plan.target {
            self.resetCreditAutoApplyStates[provider] = state
            return
        }

        state.task?.cancel()
        state.fireDate = plan.fireDate
        state.target = plan.target
        let delay = plan.fireDate.timeIntervalSince(now)
        state.task = Task { @MainActor [weak self] in
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.performResetCreditAutoApply(provider: provider, target: plan.target)
        }
        self.resetCreditAutoApplyStates[provider] = state
    }

    private static func resetCreditTargets(
        provider: UsageProvider,
        snapshot: UsageSnapshot,
        now: Date) -> [ResetCreditTarget]
    {
        // Provider-specific by design: Codex credits have safe IDs; Claude resets are known by account and expiry.
        switch provider {
        case .codex:
            return snapshot.codexResetCredits?.availableCredits(at: now).compactMap { credit in
                credit.expiresAt.map { ResetCreditTarget(id: credit.id, expiry: $0) }
            } ?? []
        case .claude:
            let owner = snapshot.claudeResetCredits?.owner.flatMap { $0.isStable ? $0.id : nil } ?? ""
            return snapshot.claudeResetCredits?.availableExpirations(at: now).compactMap(\.self).map {
                ResetCreditTarget(id: "\(owner)|\($0.timeIntervalSince1970)", expiry: $0)
            } ?? []
        default:
            return []
        }
    }

    private func performResetCreditAutoApply(provider: UsageProvider, target: ResetCreditTarget) async {
        // This runs inside the timer's own task, so forget it without cancelling it.
        self.resetCreditAutoApplyStates[provider]?.task = nil
        self.resetCreditAutoApplyStates[provider]?.clearTimer()
        guard self.resetCreditUsesInFlight.insert(provider).inserted else {
            self.resetCreditAutoApplyStates[provider]?.needsRearm = true
            return
        }
        await self.applyExpiringReset(provider: provider, target: target)
        self.resetCreditUsesInFlight.remove(provider)
        self.rearmResetCreditAutoApplyIfNeeded(provider)
    }

    /// Arms a timer again that was due while another reset was being used.
    func rearmResetCreditAutoApplyIfNeeded(_ provider: UsageProvider) {
        guard self.resetCreditAutoApplyStates[provider]?.needsRearm == true,
              let snapshot = self.snapshot(for: provider.instanceID),
              let sourceLabel = self.lastSourceLabels[provider.instanceID]
        else { return }
        self.scheduleResetCreditAutoApply(provider: provider, snapshot: snapshot, sourceLabel: sourceLabel)
    }

    private func applyExpiringReset(provider: UsageProvider, target: ResetCreditTarget) async {
        self.resetCreditWakeCoordinators[provider]?.update(expiry: nil)
        guard self.isResetCreditAutoApplyEnabled(provider), target.expiry > Date() else { return }
        self.markResetCreditHandled(target, provider: provider)

        // The coordinator let go above; hold the Mac awake for the attempt itself.
        let assertion = AgentSessionPowerAssertion.resetCredit.acquire()
        defer { assertion.map(AgentSessionPowerAssertion.resetCredit.release) }
        // Provider-specific by design: each provider has its own redemption contract.
        let mayHaveSent = switch provider {
        case .codex: await self.applyCodexResetCredit(target)
        case .claude: await self.applyClaudeResetCredit(expiry: target.expiry)
        default: false
        }
        // Turned off before anything went out, so turning it on again may still use this reset.
        if !mayHaveSent, !self.isResetCreditAutoApplyEnabled(provider) {
            self.resetCreditAutoApplyStates[provider]?.handled[target.id] = nil
        }
    }

    private func markResetCreditHandled(_ target: ResetCreditTarget, provider: UsageProvider) {
        var handled = self.resetCreditAutoApplyStates[provider]?.handled ?? [:]
        handled[target.id] = target.expiry
        if handled.count > ResetCreditAutoApplyPlanner.maximumHandled,
           let oldest = handled.min(by: { $0.value < $1.value })?.key
        {
            handled[oldest] = nil
        }
        self.resetCreditAutoApplyStates[provider, default: .init()].handled = handled
    }

    /// Asked right before a request goes out, because the attempt itself can wait minutes for a connection.
    func resetCreditAutoApplyCheck(_ provider: UsageProvider, expiry: Date) -> @Sendable () async -> Bool {
        { [weak self] in
            await MainActor.run { self?.isResetCreditAutoApplyEnabled(provider) == true && expiry > Date() }
        }
    }

    /// Nobody knows whether the reset was spent, so the notice must not suggest using another one.
    func postUnconfirmedResetCredit(_ provider: UsageProvider) {
        AppNotifications.shared.post(
            idPrefix: "\(provider.rawValue)-reset-credit-unconfirmed",
            title: L("Limit Reset Credits"),
            body: L("reset_use_result_unconfirmed"),
            provider: provider)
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
        self.resetCreditOptionDidChange(option, enabled: enabled, for: provider)
    }

    /// The shared switches in Notifications set every provider at once.
    func setResetCreditOptionForAllProviders(_ option: ResetCreditOption, enabled: Bool) {
        switch option {
        case .autoApply: self.settings.autoApplyResetCreditsBeforeExpiryEnabled = enabled
        case .reminder: self.settings.codexResetCreditExpiryNotificationsEnabled = enabled
        }
        for provider in SettingsStore.resetCreditProviders where self.isEnabled(provider) {
            self.resetCreditOptionDidChange(option, enabled: enabled, for: provider)
        }
    }

    private func resetCreditOptionDidChange(_ option: ResetCreditOption, enabled: Bool, for provider: UsageProvider) {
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
        self.resetCreditAutoApplyStates[provider]?.clearTimer()
        self.resetCreditAutoApplyStates[provider]?.needsRearm = false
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
            postOffer: { plan, wakeFailed, completion in
                AppNotifications.shared.postResetWakeOffer(
                    plan: plan, wakeFailed: wakeFailed, isCurrent: isEnabled, onCompletion: completion)
            },
            isEnabled: isEnabled))
    }

    /// False when nothing was sent.
    private func applyCodexResetCredit(_ target: ResetCreditTarget) async -> Bool {
        // Provider-specific by design: this redeems a Codex credit with the active Codex login.
        let provider = UsageProvider.codex
        await self.refreshCodexLoginForRedemption()
        let isAllowed = self.resetCreditAutoApplyCheck(provider, expiry: target.expiry)
        guard await isAllowed(), var context = self.codexResetCreditAutoApplyContext else { return false }
        context.targetCreditID = target.id
        let leadTime = self.resetCreditAutoApplyLeadTime(for: provider)
        let redeemer = self._test_codexResetCreditRedeemerOverride ?? { context in
            try await Self.redeemExpiringCodexResetCredit(
                context: context, leadTime: leadTime, isAllowed: isAllowed)
        }
        do {
            // Every other outcome leaves nothing for the user to act on, so only a real reset is announced.
            guard let outcome = try await redeemer(context) else { return false }
            guard outcome == .reset else { return true }
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-applied",
                title: L("auto_apply_reset_credit_applied_title"),
                body: L("auto_apply_reset_credit_applied_body"),
                provider: provider)
            await ProviderInteractionContext.$current.withValue(.background) {
                await self.refreshProvider(provider, coalesceIfRefreshing: true)
            }
        } catch is CancellationError {
            return false
        } catch is CodexResetCreditUnconfirmedError {
            self.postUnconfirmedResetCredit(provider)
            await ProviderInteractionContext.$current.withValue(.background) {
                await self.refreshProvider(provider, coalesceIfRefreshing: true)
            }
        } catch {
            AppNotifications.shared.post(
                idPrefix: "codex-reset-credit-auto-apply-failed",
                title: L("auto_apply_reset_credit_failed_title"),
                body: L("auto_apply_reset_credit_failed_body"),
                provider: provider,
                isCurrent: { [weak self] in self?.isResetCreditAutoApplyEnabled(provider) ?? false })
            return false
        }
        return true
    }

    /// The redemption never renews an access token itself. A usage refresh does, through the Codex CLI fallback, so
    /// give it a few chances when the token expired while the Mac slept. Nobody may be present: never prompt.
    private func refreshCodexLoginForRedemption() async {
        for delay in [.zero] + ResetCreditAutoApplyPlanner.retryDelays {
            if delay > .zero { try? await Task.sleep(for: delay) }
            // Provider-specific by design: only the Codex login is used for a redemption.
            guard !Task.isCancelled, self.isResetCreditAutoApplyEnabled(.codex) else { return }
            await ProviderInteractionContext.$current.withValue(.background) {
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
        leadTime: TimeInterval?,
        isAllowed: @Sendable () async -> Bool = { true }) async throws -> CodexRateLimitResetCreditRedemption?
    {
        try Task.checkCancellation()
        let credentials = try CodexOAuthCredentialsStore.loadOAuthTokens(env: context.env)
        // The usage strategy owns token refreshes; a stale token is reported instead of renewed here.
        guard !credentials.needsRefresh else { throw CodexOAuthFetchError.unauthorized }
        return try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: credentials.accessToken,
            accountId: context.workspaceAccountID ?? credentials.accountId,
            leadTime: leadTime.map { $0 + ResetCreditAutoApplyPlanner.redeemSlack },
            creditID: context.targetCreditID,
            isAllowed: isAllowed,
            connectionRetryDelays: ResetCreditAutoApplyPlanner.retryDelays,
            env: context.env)
    }
}
