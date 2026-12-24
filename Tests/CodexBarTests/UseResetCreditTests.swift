import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
struct UseResetCreditTests {
    private let now = Date()

    private func makeStore() throws -> UsageStore {
        let settings = testSettingsStore(suiteName: UUID().uuidString, userDefaults: InMemoryUserDefaults())
        return UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }

    /// Claude with two Fable resets and a source that can claim.
    private func makeClaudeStore() throws -> UsageStore {
        let store = try self.makeStore()
        let snapshot = UsageSnapshot(
            primary: nil,
            secondary: RateWindow(usedPercent: 76, windowMinutes: 10080, resetsAt: nil, resetDescription: nil),
            extraRateWindows: [NamedRateWindow(
                id: "claude-weekly-scoped-fable",
                title: "Fable only",
                window: RateWindow(usedPercent: 10, windowMinutes: 10080, resetsAt: nil, resetDescription: nil))],
            claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                resets: [2, 5].map { .init(expiresAt: self.now.addingTimeInterval($0 * 86400), kind: .fable) },
                updatedAt: self.now),
            updatedAt: self.now)
        store._setSnapshotForTesting(snapshot, provider: .claude)
        store.captureResetCreditAutoApplyContext(
            provider: .claude,
            tokenAccount: nil,
            fetchContext: store.makeFetchContext(provider: .claude, override: nil))
        store.scheduleResetCreditAutoApply(provider: .claude, snapshot: snapshot, sourceLabel: "oauth")
        return store
    }

    @Test
    func `claude always offers both kinds and enables only the one it has`() throws {
        let store = try self.makeClaudeStore()
        let credits = store.usableResetCredits(for: .claude, now: self.now)
        #expect(credits.map(\.title) == ["Use weekly reset", "Use Fable reset"])
        #expect(credits.map(\.isUsable) == [false, true])
        #expect(credits.map(\.count) == [0, 2])
        #expect(credits.map(\.nextExpiry) == [nil, self.now.addingTimeInterval(2 * 86400)])

        let text = credits[1].confirmationText(now: self.now)
        #expect(text.contains("1 of 2 available and can't be undone"))
        #expect(text.contains("Expires in 2d"))
        #expect(text.contains("only used 10%"))

        store.captureResetCreditAutoApplyContext(
            provider: .claude,
            tokenAccount: ProviderTokenAccount(id: UUID(), label: "a", token: "t", addedAt: 0, lastUsed: nil),
            fetchContext: store.makeFetchContext(provider: .claude, override: nil))
        #expect(store.usableResetCredits(for: .claude, now: self.now).allSatisfy { !$0.isUsable })
    }

    @Test
    func `one click sends one claim and reports every outcome`() async throws {
        let cases: [([ClaudeLimitResetClaimOutcome?], ResetCreditUseOutcome)] = [
            ([.reset], .used), ([.needsLimit], .needsLimit), ([.refused], .notUsed), ([nil, nil], .notUsed),
            ([.unconfirmed, nil], .unconfirmed), ([.unconfirmed, .reset], .used),
        ]
        for (answers, expected) in cases {
            let store = try self.makeClaudeStore()
            let fable = try #require(store.usableResetCredits(for: .claude).last)
            var remaining = answers
            var claims: Set<ObjectIdentifier> = []
            store._test_claudeResetClaimPassOverride = { claim in
                await MainActor.run {
                    claims.insert(ObjectIdentifier(claim))
                    return remaining.removeFirst()
                }
            }
            let events = UsedEvents()
            let outcome = await store.useResetCredit(fable, retryDelays: [.milliseconds(1)])
            #expect(outcome == expected)
            // Only a confirmed reset celebrates, and only the other outcomes need a message.
            #expect(events.count == (expected == .used ? 1 : 0))
            #expect((outcome?.message == nil) == (expected == .used))
            #expect(claims.count == 1)
            #expect(remaining.isEmpty)
            #expect(store.resetCreditUsesInFlight.isEmpty)
        }
    }

    @Test
    func `a used reset is not celebrated again when a refresh notices it`() {
        let now = Date()
        var celebrations = UsedResetCelebrations()
        #expect(!celebrations.covers(.claude, now: now))
        celebrations.record(.claude, now: now)
        #expect(celebrations.covers(.claude, now: now.addingTimeInterval(29 * 60)))
        #expect(!celebrations.covers(.codex, now: now))
        #expect(!celebrations.covers(.claude, now: now.addingTimeInterval(31 * 60)))
    }

    @Test
    func `nothing is sent while another use is running`() async throws {
        let store = try self.makeClaudeStore()
        let fable = try #require(store.usableResetCredits(for: .claude).last)
        store._test_claudeResetClaimPassOverride = { _ in
            Issue.record("A second reset was claimed")
            return .reset
        }
        store.resetCreditUsesInFlight = [.claude]
        #expect(await store.useResetCredit(fable) == nil)
        #expect(store.usableResetCredits(for: .claude).allSatisfy { !$0.isUsable })
    }

    @Test
    func `a reset used while the confirmation was open is not followed by another`() async throws {
        let store = try self.makeClaudeStore()
        let confirmed = try #require(store.usableResetCredits(for: .claude).last)
        store._test_claudeResetClaimPassOverride = { _ in
            Issue.record("A second reset was claimed")
            return .reset
        }
        store._setSnapshotForTesting(UsageSnapshot(
            primary: nil,
            secondary: nil,
            claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                resets: [.init(expiresAt: self.now.addingTimeInterval(5 * 86400), kind: .fable)],
                updatedAt: self.now),
            updatedAt: self.now), provider: .claude)
        #expect(await store.useResetCredit(confirmed) == .notUsed)
    }

    @Test
    func `a confirmation for one account is not used for another`() async throws {
        let store = try self.makeClaudeStore()
        let confirmed = try #require(store.usableResetCredits(for: .claude).last)
        store._test_claudeResetClaimPassOverride = { _ in
            Issue.record("Another account's reset was claimed")
            return .reset
        }
        store._setSnapshotForTesting(UsageSnapshot(
            primary: nil,
            secondary: nil,
            claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                resets: [2, 5].map { .init(expiresAt: self.now.addingTimeInterval($0 * 86400), kind: .fable) },
                updatedAt: self.now,
                owner: .organization("other")),
            updatedAt: self.now), provider: .claude)
        #expect(await store.useResetCredit(confirmed) == .notUsed)
    }

    @Test
    func `codex reports every outcome with auto reset off`() async throws {
        let cases: [(Result<CodexRateLimitResetCreditRedemption?, any Error>, ResetCreditUseOutcome)] = [
            (.success(.reset), .used), (.success(.nothingToReset), .notUsed), (.success(nil), .notUsed),
            (.failure(CodexOAuthFetchError.unauthorized), .notUsed),
            (.failure(CodexOAuthFetchError.invalidResponse), .notUsed),
            (.failure(CodexResetCreditUnconfirmedError()), .unconfirmed),
        ]
        for (answer, expected) in cases {
            let store = try self.makeStore()
            store.settings.setResetCreditOption(.autoApply, enabled: false, for: .codex)
            store.captureResetCreditAutoApplyContext(
                provider: .codex,
                tokenAccount: nil,
                fetchContext: store.makeFetchContext(provider: .codex, override: nil))
            store._setSnapshotForTesting(UsageSnapshot(
                primary: nil,
                secondary: nil,
                codexResetCredits: CodexRateLimitResetCreditsSnapshot(
                    credits: [CodexRateLimitResetCredit(
                        id: "credit",
                        resetType: "weekly",
                        status: .available,
                        grantedAt: self.now,
                        expiresAt: self.now.addingTimeInterval(86400),
                        redeemStartedAt: nil,
                        redeemedAt: nil,
                        title: nil,
                        description: nil)],
                    availableCount: 1,
                    updatedAt: self.now),
                updatedAt: self.now), provider: .codex)
            let calls = CallCounter()
            let shown = store.snapshot(for: .codex)?.codexResetCredits?.credits.first?.id
            store._test_codexResetCreditRedeemerOverride = { context in
                #expect(context.targetCreditID == shown)
                await calls.add()
                return try answer.get()
            }
            let credit = try #require(store.usableResetCredits(for: .codex).first)
            #expect(credit.isUsable)
            #expect(await store.useResetCredit(credit) == expected)
            #expect(await calls.count == 1)
        }
    }

    /// Counts the Claude resets reported as used while it exists. Codex ones belong to a test running alongside.
    @MainActor
    private final class UsedEvents: NSObject {
        private(set) var count = 0

        override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(self.used(_:)), name: .codexbarResetCreditUsed, object: nil)
        }

        @objc private func used(_ notification: Notification) {
            if (notification.object as? ResetCreditUsedEvent)?.provider == .claude { self.count += 1 }
        }
    }

    private actor CallCounter {
        private(set) var count = 0
        func add() {
            self.count += 1
        }
    }
}
