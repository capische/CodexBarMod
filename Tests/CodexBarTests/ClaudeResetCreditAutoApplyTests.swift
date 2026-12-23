import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
struct ClaudeResetCreditAutoApplyTests {
    private actor Passes {
        private(set) var count = 0
        var isUnused: Bool {
            self.count < 1
        }

        private var outcomes: [ClaudeLimitResetClaimOutcome?]

        init(_ outcomes: [ClaudeLimitResetClaimOutcome?]) {
            self.outcomes = outcomes
        }

        func next() -> ClaudeLimitResetClaimOutcome? {
            self.count += 1
            return self.outcomes.removeFirst()
        }
    }

    private let expiry = Date().addingTimeInterval(48 * 3600)

    private func makeStore(autoApply: Bool = true) throws -> UsageStore {
        let suite = "ClaudeResetCreditAutoApplyTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = SettingsStore(
            userDefaults: defaults,
            configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore(),
            codexCookieStore: InMemoryCookieHeaderStore(),
            claudeCookieStore: InMemoryCookieHeaderStore(),
            cursorCookieStore: InMemoryCookieHeaderStore(),
            opencodeCookieStore: InMemoryCookieHeaderStore(),
            factoryCookieStore: InMemoryCookieHeaderStore(),
            minimaxCookieStore: InMemoryMiniMaxCookieStore(),
            minimaxAPITokenStore: InMemoryMiniMaxAPITokenStore(),
            kimiTokenStore: InMemoryKimiTokenStore(),
            augmentCookieStore: InMemoryCookieHeaderStore(),
            ampCookieStore: InMemoryCookieHeaderStore(),
            copilotTokenStore: InMemoryCopilotTokenStore(),
            tokenAccountStore: InMemoryTokenAccountStore())
        settings.autoApplyResetCreditsBeforeExpiryEnabled = autoApply
        let metadata = try #require(ProviderDefaults.metadata[.claude])
        settings.setProviderEnabled(provider: .claude, metadata: metadata, enabled: true)
        return UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }

    private func schedule(_ store: UsageStore, sourceLabel: String, hasContext: Bool = true) {
        if hasContext {
            store.captureResetCreditAutoApplyContext(
                provider: .claude,
                tokenAccount: nil,
                fetchContext: store.makeFetchContext(provider: .claude, override: nil))
        }
        store.scheduleResetCreditAutoApply(
            provider: .claude,
            snapshot: UsageSnapshot(
                primary: nil,
                secondary: nil,
                claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                    expirations: [self.expiry],
                    updatedAt: Date()),
                updatedAt: Date()),
            sourceLabel: sourceLabel)
    }

    @Test(arguments: [("oauth", true, true), ("web", true, true), ("claude", true, false), ("oauth", false, false)])
    func `only a source that can claim offers to keep the Mac awake`(
        label: String,
        hasContext: Bool,
        offers: Bool) throws
    {
        let store = try self.makeStore()
        self.schedule(store, sourceLabel: label, hasContext: hasContext)
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == self.expiry)
        #expect((store.resetCreditWakeCoordinators[.claude]?.plan?.expiry == self.expiry) == offers)
        #expect(store.resetCreditWakeCoordinators[.codex]?.plan == nil)
    }

    @Test
    func `notices name the kind only when every reset with that expiry shares it`() throws {
        let store = try self.makeStore()
        let cases: [([ClaudeLimitResetKind?], ClaudeLimitResetKind?)] = [
            ([.fable, .fable], .fable), ([.fable, .limits], nil), ([nil], nil), ([], nil),
        ]
        for (kinds, expected) in cases {
            store._setSnapshotForTesting(UsageSnapshot(
                primary: nil,
                secondary: nil,
                claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                    resets: kinds.map { .init(expiresAt: self.expiry, kind: $0) },
                    updatedAt: Date()),
                updatedAt: Date()), provider: .claude)
            #expect(store.claudeResetKind(expiry: self.expiry) == expected)
        }
        #expect(UsageStore.claudeResetTitle("claude_reset_credit_applied_title", kind: .fable)
            == "Claude reset credit applied · Fable reset")
    }

    @Test
    func `nothing is armed or claimed while auto apply is off`() async throws {
        let store = try self.makeStore(autoApply: false)
        let passes = Passes([.reset])
        store._test_claudeResetClaimPassOverride = { _ in await passes.next() }
        self.schedule(store, sourceLabel: "oauth")
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == nil)
        #expect(await store.claimClaudeReset(expiry: self.expiry, retryDelays: []) == nil)
        #expect(await passes.isUnused)
    }

    @Test
    func `retries only while the answer is unknown`() async throws {
        let delays: [Duration] = [.milliseconds(1), .milliseconds(1)]
        let cases: [([ClaudeLimitResetClaimOutcome?], ClaudeLimitResetClaimOutcome?, Int)] = [
            ([.reset], .reset, 1),
            ([.needsLimit], .needsLimit, 1),
            ([.refused], .refused, 1),
            ([nil, .unconfirmed, .reset], .reset, 3),
            ([.unconfirmed, .unconfirmed, .unconfirmed], .unconfirmed, 3),
        ]
        for (outcomes, expected, count) in cases {
            let store = try self.makeStore()
            let passes = Passes(outcomes)
            store._test_claudeResetClaimPassOverride = { _ in await passes.next() }
            self.schedule(store, sourceLabel: "oauth")
            #expect(await store.claimClaudeReset(expiry: self.expiry, retryDelays: delays) == expected)
            #expect(await passes.count == count)
        }
    }

    @Test
    func `the last call names the time that is left`() {
        let now = Date()
        let cases: [(TimeInterval, Int?)] = [(180, 3), (30, 1), (0, nil), (-5, nil)]
        for (left, expected) in cases {
            #expect(UsageStore.minutesLeft(until: now.addingTimeInterval(left), now: now) == expected)
        }
    }

    @Test
    func `a token account's resets never use the ambient login`() throws {
        let store = try self.makeStore()
        self.schedule(store, sourceLabel: "oauth")
        #expect(store.resetCreditAutoApplyStates[.claude]?.task != nil)
        store.clearResetCreditAutoApplyContext(.claude)
        #expect(store.claudeResetCreditAutoApplyContext == nil)
        #expect(store.resetCreditAutoApplyStates[.claude]?.claudeClaimSource == nil)
        #expect(store.resetCreditAutoApplyStates[.claude]?.task == nil)
    }

    @Test
    func `a reset that came due during another use is armed again afterwards`() async throws {
        let store = try self.makeStore()
        let passes = Passes([.reset])
        store._test_claudeResetClaimPassOverride = { _ in await passes.next() }
        store._test_providerRefreshOverride = { _ in }
        store.captureResetCreditAutoApplyContext(
            provider: .claude,
            tokenAccount: nil,
            fetchContext: store.makeFetchContext(provider: .claude, override: nil))
        let snapshot = UsageSnapshot(
            primary: nil,
            secondary: nil,
            claudeResetCredits: ClaudeRateLimitResetCreditsSnapshot(
                expirations: [Date().addingTimeInterval(120)],
                updatedAt: Date()),
            updatedAt: Date())
        store._setSnapshotForTesting(snapshot, provider: .claude)
        store.lastSourceLabels[.claude] = "oauth"
        store.resetCreditUsesInFlight = [.claude]
        store.scheduleResetCreditAutoApply(provider: .claude, snapshot: snapshot, sourceLabel: "oauth")
        #expect(await self.waitUntil { store.resetCreditAutoApplyStates[.claude]?.needsRearm == true })
        #expect(await passes.isUnused)

        store.resetCreditUsesInFlight = []
        store.rearmResetCreditAutoApplyIfNeeded(.claude)
        #expect(await self.waitUntil {
            await passes.count == 1 && store.resetCreditUsesInFlight.isEmpty
        })
        #expect(store.resetCreditAutoApplyStates[.claude]?.handled.count == 1)
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
