import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

struct ResetCreditAutoApplyPlannerTests {
    private let now = Date(timeIntervalSince1970: 1_781_726_400)

    private func target(_ delay: TimeInterval, id: String = "a") -> ResetCreditTarget {
        ResetCreditTarget(id: id, expiry: self.now.addingTimeInterval(delay))
    }

    @Test
    func `fires ten minutes before the soonest expiry`() throws {
        let soon = self.target(3600, id: "soon")
        let plan = try #require(ResetCreditAutoApplyPlanner.plan(
            targets: [self.target(86400), soon],
            handled: [:],
            leadTime: 600,
            now: self.now))
        #expect(plan.target == soon)
        #expect(plan.fireDate == soon.expiry.addingTimeInterval(-600))
    }

    @Test
    func `fires immediately inside the lead window and skips only the handled reset`() throws {
        let handled = self.target(120, id: "account-a")
        // The same expiry on another account is another reset.
        let next = self.target(120, id: "account-b")
        let plan = try #require(ResetCreditAutoApplyPlanner.plan(
            targets: [handled, next],
            handled: [handled.id: handled.expiry],
            leadTime: 600,
            now: self.now))
        #expect(plan.target == next)
        #expect(plan.fireDate == self.now)
    }

    @Test
    func `expired or empty inventory has no plan`() {
        #expect(ResetCreditAutoApplyPlanner.plan(
            targets: [self.target(-1)],
            handled: [:],
            leadTime: 600,
            now: self.now) == nil)
        #expect(ResetCreditAutoApplyPlanner
            .plan(targets: [], handled: [:], leadTime: 600, now: self.now) == nil)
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

    @Test
    func `accounts with the same expiry each get their reminder and old receipts still count`() {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let snapshot = ClaudeRateLimitResetCreditsSnapshot(
            expirations: [now.addingTimeInterval(1800)], updatedAt: now)
        func posts(_ accounts: [String?]) -> Int {
            var posts = 0
            let notifier = CodexResetCreditExpiryNotifier(userDefaults: InMemoryUserDefaults()) { _, _, _ in
                posts += 1
            }
            for account in accounts {
                notifier.postExpiringClaudeCreditsIfNeeded(
                    snapshot: snapshot, account: account, countdownEnabled: true, resetStyle: .countdown, now: now)
            }
            return posts
        }
        #expect(posts(["a", "a", "b", "b"]) == 2)
        #expect(posts([nil, "a"]) == 1)
    }
}
