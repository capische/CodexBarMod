import CodexBarCore
import Foundation
import Testing
import UserNotifications
@testable import CodexBar

@MainActor
struct ResetCreditWakeCoordinatorTests {
    @MainActor
    private final class Harness {
        private final class Assertions: @unchecked Sendable {
            private let lock = NSLock()
            private var next: UInt32 = 0
            private var active: Set<UInt32> = []

            var activeCount: Int {
                self.lock.withLock { self.active.count }
            }

            var api: AgentSessionPowerAssertion {
                AgentSessionPowerAssertion(acquire: {
                    self.lock.withLock {
                        self.next += 1
                        self.active.insert(self.next)
                        return self.next
                    }
                }, release: { id in self.lock.withLock { _ = self.active.remove(id) } })
            }
        }

        private actor WakeRequests {
            private(set) var dates: [Date] = []
            private let error: (any Error)?

            init(error: (any Error)?) {
                self.error = error
            }

            func request(_ date: Date) throws {
                self.dates.append(date)
                if let error { throw error }
            }
        }

        let defaults: InMemoryUserDefaults
        private let assertions = Assertions()
        private let wakeRequests: WakeRequests
        private(set) var offers: [Bool] = []
        private(set) var coordinator: ResetCreditWakeCoordinator!

        init(
            provider: UsageProvider = .codex,
            now: Date,
            defaults: InMemoryUserDefaults = InMemoryUserDefaults(),
            wakeError: (any Error)? = nil,
            delivers: Bool = true)
        {
            self.defaults = defaults
            let wakeRequests = WakeRequests(error: wakeError)
            self.wakeRequests = wakeRequests
            self.coordinator = ResetCreditWakeCoordinator(provider: provider, dependencies: .init(
                userDefaults: defaults,
                powerAssertion: self.assertions.api,
                scheduleWake: { try await wakeRequests.request($0) },
                postOffer: { [weak self] _, wakeFailed, completion in
                    self?.offers.append(wakeFailed)
                    completion(delivers)
                },
                isEnabled: { true },
                now: { now }))
        }

        var activeAssertions: Int {
            self.assertions.activeCount
        }

        func wakeDates() async -> [Date] {
            await self.wakeRequests.dates
        }

        func waitUntil(_ condition: () async -> Bool) async -> Bool {
            for _ in 0..<500 {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
    }

    private let now = Date(timeIntervalSince1970: 1_781_726_400)

    private func identifier(_ expiry: Date) -> String {
        ResetCreditWakePlan(provider: .codex, expiry: expiry, leadTime: 600).identifier
    }

    @Test
    func `plan offers a day ahead and wakes before the redemption`() {
        let plan = ResetCreditWakePlan(provider: .codex, expiry: self.now, leadTime: 600)
        #expect(plan.offerDate == self.now.addingTimeInterval(-86400))
        #expect(plan.wakeDate == self.now.addingTimeInterval(-12 * 60))
        #expect(ResetCreditWakePlan.expiry(identifier: plan.identifier, provider: .codex) == self.now)
        #expect(ResetCreditWakePlan.expiry(identifier: "something-else", provider: .codex) == nil)
    }

    @Test
    func `offers once per credit even after a relaunch`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let first = Harness(now: self.now)
        first.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(await first.waitUntil { first.offers == [false] })

        let relaunched = Harness(now: self.now, defaults: first.defaults)
        relaunched.coordinator.update(expiry: expiry, leadTime: 600)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(relaunched.offers.isEmpty)
        #expect(relaunched.activeAssertions == 0)
    }

    @Test
    func `an offer that was never shown is made again after a relaunch`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let first = Harness(now: self.now, delivers: false)
        first.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(await first.waitUntil { first.offers == [false] })

        let relaunched = Harness(now: self.now, defaults: first.defaults)
        relaunched.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(await relaunched.waitUntil { relaunched.offers == [false] })
    }

    @Test
    func `accounts with the same expiry get their own offer and older choices still count`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let first = Harness(now: self.now)
        first.coordinator.update(expiry: expiry, leadTime: 600, tag: "a")
        #expect(await first.waitUntil { first.offers == [false] })
        first.coordinator.update(expiry: expiry, leadTime: 600, tag: "b")
        #expect(await first.waitUntil { first.offers == [false, false] })
        let tagged = ResetCreditWakePlan(provider: .codex, expiry: expiry, leadTime: 600, tag: "b")
        #expect(ResetCreditWakePlan.expiry(identifier: tagged.identifier, provider: .codex) == expiry)

        let upgraded = Harness(now: self.now)
        upgraded.coordinator.handle(.keepAwake, identifier: self.identifier(expiry))
        upgraded.coordinator.update(expiry: expiry, leadTime: 600, tag: "a")
        #expect(upgraded.activeAssertions == 1)
    }

    @Test
    func `does not offer more than a day ahead or once it is too late to act`() async {
        let delays: [TimeInterval] = [25 * 3600, 11 * 60]
        for delay in delays {
            let harness = Harness(now: self.now)
            harness.coordinator.update(expiry: self.now.addingTimeInterval(delay), leadTime: 600)
            try? await Task.sleep(for: .milliseconds(50))
            #expect(harness.offers.isEmpty)
        }
    }

    @Test
    func `keep awake holds until the credit is gone and survives a relaunch`() {
        let expiry = self.now.addingTimeInterval(3600)
        let harness = Harness(now: self.now)
        harness.coordinator.update(expiry: expiry, leadTime: 600)
        harness.coordinator.handle(.keepAwake, identifier: self.identifier(expiry))
        #expect(harness.activeAssertions == 1)

        let relaunched = Harness(now: self.now, defaults: harness.defaults)
        relaunched.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(relaunched.activeAssertions == 1)

        relaunched.coordinator.update(expiry: nil)
        #expect(relaunched.activeAssertions == 0)
    }

    @Test
    func `a click that arrives before the plan is applied once the plan is known`() {
        let expiry = self.now.addingTimeInterval(3600)
        let harness = Harness(now: self.now)
        harness.coordinator.handle(.keepAwake, identifier: self.identifier(expiry))
        #expect(harness.activeAssertions == 0)
        harness.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(harness.activeAssertions == 1)
    }

    @Test
    func `wake is scheduled before the redemption without holding the Mac awake meanwhile`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let harness = Harness(now: self.now)
        harness.coordinator.update(expiry: expiry, leadTime: 600)
        harness.coordinator.handle(.scheduleWake, identifier: self.identifier(expiry))
        #expect(await harness.waitUntil { await harness.wakeDates() == [expiry.addingTimeInterval(-12 * 60)] })
        #expect(harness.activeAssertions == 0)
    }

    @Test
    func `once the scheduled wake time is reached the Mac is held awake`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let defaults = InMemoryUserDefaults()
        let scheduling = Harness(now: self.now, defaults: defaults)
        scheduling.coordinator.update(expiry: expiry, leadTime: 600)
        scheduling.coordinator.handle(.scheduleWake, identifier: self.identifier(expiry))
        let key = ResetCreditWakeCoordinator.progressKey(.codex)
        #expect(await scheduling.waitUntil {
            (defaults.object(forKey: key) as? [String: String])?.values.first?.hasPrefix("wakeScheduled@") == true
        })

        let woken = Harness(now: expiry.addingTimeInterval(-11 * 60), defaults: defaults)
        woken.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(woken.activeAssertions == 1)
        #expect(await woken.wakeDates().isEmpty)
    }

    @Test
    func `a wake scheduled for another time is offered again`() async {
        let expiry = self.now.addingTimeInterval(3 * 3600)
        let defaults = InMemoryUserDefaults()
        let scheduling = Harness(now: self.now, defaults: defaults)
        scheduling.coordinator.update(expiry: expiry, leadTime: 600)
        scheduling.coordinator.handle(.scheduleWake, identifier: self.identifier(expiry))
        let key = ResetCreditWakeCoordinator.progressKey(.codex)
        func progress() -> String? {
            (defaults.object(forKey: key) as? [String: String])?.values.first
        }
        #expect(await scheduling.waitUntil { progress()?.hasPrefix("wakeScheduled@") == true })

        let same = Harness(now: self.now, defaults: defaults)
        same.coordinator.update(expiry: expiry, leadTime: 600)
        #expect(progress()?.hasPrefix("wakeScheduled@") == true)

        let changed = Harness(now: self.now, defaults: defaults)
        changed.coordinator.update(expiry: expiry, leadTime: 3600)
        #expect(await changed.waitUntil { progress() == "offered" })
    }

    @Test
    func `a declined administrator prompt offers keep awake again`() async {
        let expiry = self.now.addingTimeInterval(3600)
        let harness = Harness(now: self.now, wakeError: CancellationError())
        harness.coordinator.update(expiry: expiry, leadTime: 600)
        harness.coordinator.handle(.scheduleWake, identifier: self.identifier(expiry))
        #expect(await harness.waitUntil { harness.offers.contains(true) })
        #expect(harness.activeAssertions == 0)
    }

    @Test
    func `providers with the same expiry keep separate choices`() {
        let expiry = self.now.addingTimeInterval(3600)
        let defaults = InMemoryUserDefaults()
        let codex = Harness(now: self.now, defaults: defaults)
        let claude = Harness(provider: .claude, now: self.now, defaults: defaults)
        codex.coordinator.update(expiry: expiry, leadTime: 600)
        claude.coordinator.update(expiry: expiry, leadTime: 600)
        let claudeOffer = ResetCreditWakePlan(provider: .claude, expiry: expiry, leadTime: 600).identifier
        for harness in [codex, claude] {
            harness.coordinator.handle(.keepAwake, identifier: claudeOffer)
        }
        #expect(codex.activeAssertions == 0)
        #expect(claude.activeAssertions == 1)
    }

    @Test
    func `wake command contains only a fixed format date`() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(SystemWakeScheduler.command(wakeDate: self.now, timeZone: utc) ==
            "/usr/bin/pmset schedule wake '06/17/26 20:00:00' CodexBar")
    }

    @Test
    func `notification buttons reach the handler even when it is configured later`() {
        let notifications = AppNotifications()
        var received: [String] = []
        notifications.handleResponse(
            categoryIdentifier: AppNotifications.resetWakeCategoryIdentifier,
            actionIdentifier: ResetCreditWakeChoice.keepAwake.rawValue,
            requestIdentifier: "early")
        notifications.configureResetWakeActions { choice, identifier in
            received.append("\(choice.rawValue):\(identifier)")
        }
        notifications.handleResponse(
            categoryIdentifier: AppNotifications.resetWakeCategoryIdentifier,
            actionIdentifier: ResetCreditWakeChoice.scheduleWake.rawValue,
            requestIdentifier: "late")
        notifications.handleResponse(
            categoryIdentifier: AppNotifications.resetWakeCategoryIdentifier,
            actionIdentifier: "dismissed",
            requestIdentifier: "ignored")
        #expect(received == ["keepAwake:early", "scheduleWake:late"])
    }

    @Test
    func `clicking the banner itself asks which option to use`() {
        let notifications = AppNotifications()
        var received: [ResetCreditWakeChoice] = []
        notifications.configureResetWakeActions { choice, _ in received.append(choice) }
        for answer in [ResetCreditWakeChoice.scheduleWake, nil] {
            notifications.resetWakeChoicePrompt = { _ in answer }
            notifications.handleResponse(
                categoryIdentifier: AppNotifications.resetWakeCategoryIdentifier,
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                requestIdentifier: "offer")
        }
        #expect(received == [.scheduleWake])
    }
}
