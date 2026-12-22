import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct ResetCreditAutoApplyPlannerTests {
    private let now = Date(timeIntervalSince1970: 1_781_726_400)

    @Test
    func `fires ten minutes before the soonest expiry`() throws {
        let soon = self.now.addingTimeInterval(3600)
        let plan = try #require(ResetCreditAutoApplyPlanner.plan(
            expirations: [self.now.addingTimeInterval(86400), soon],
            handledExpiries: [],
            leadTime: 600,
            now: self.now))
        #expect(plan.expiry == soon)
        #expect(plan.fireDate == soon.addingTimeInterval(-600))
    }

    @Test
    func `fires immediately inside the lead window and skips handled expiries`() throws {
        let handled = self.now.addingTimeInterval(120)
        let next = self.now.addingTimeInterval(300)
        let plan = try #require(ResetCreditAutoApplyPlanner.plan(
            expirations: [handled, next],
            handledExpiries: [handled],
            leadTime: 600,
            now: self.now))
        #expect(plan.expiry == next)
        #expect(plan.fireDate == self.now)
    }

    @Test
    func `expired or empty inventory has no plan`() {
        #expect(ResetCreditAutoApplyPlanner.plan(
            expirations: [self.now.addingTimeInterval(-1)],
            handledExpiries: [],
            leadTime: 600,
            now: self.now) == nil)
        #expect(ResetCreditAutoApplyPlanner
            .plan(expirations: [], handledExpiries: [], leadTime: 600, now: self.now) == nil)
    }
}

@MainActor
struct ClaudeResetCreditExpiryNotifierTests {
    @Test
    func `claude saved resets get a summary and countdown like codex`() {
        let defaults = InMemoryUserDefaults()
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        var prefixes: [String] = []
        let notifier = CodexResetCreditExpiryNotifier(userDefaults: defaults) { prefix, _, _ in
            prefixes.append(prefix)
        }
        let snapshot = ClaudeRateLimitResetCreditsSnapshot(
            expirations: [now.addingTimeInterval(1800), nil],
            updatedAt: now)

        notifier.postExpiringClaudeCreditsIfNeeded(
            snapshot: snapshot, countdownEnabled: true, resetStyle: .countdown, now: now)
        notifier.postExpiringClaudeCreditsIfNeeded(
            snapshot: snapshot, countdownEnabled: true, resetStyle: .countdown, now: now)
        notifier.postExpiringClaudeCreditsIfNeeded(
            snapshot: snapshot, summaryEnabled: false, countdownEnabled: true, resetStyle: .countdown, now: now)

        #expect(prefixes == [CodexResetCreditExpiryNotifier.claudeNotificationPrefix])
    }
}
