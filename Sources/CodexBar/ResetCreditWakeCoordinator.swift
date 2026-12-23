import CodexBarCore
import Foundation
import Observation

enum ResetCreditWakeChoice: String {
    case keepAwake
    case scheduleWake
}

/// One reset that auto-apply will use, with the moments that matter for a sleeping Mac.
struct ResetCreditWakePlan: Equatable {
    static let offerLeadTime: TimeInterval = 24 * 60 * 60
    /// Wake slightly before the redemption so the network is back when the request goes out.
    static let wakeLeadTime: TimeInterval = 2 * 60
    /// How long to wait before showing an offer again that macOS did not accept, e.g. while notifications are off.
    static let offerRetryDelay: TimeInterval = 30 * 60

    let provider: UsageProvider
    let expiry: Date
    /// How long before expiry the reset is used.
    let leadTime: TimeInterval
    /// Tells resets of different accounts with the same expiry apart.
    var tag = ""

    private static func identifierPrefix(_ provider: UsageProvider) -> String {
        "codexbar-\(provider.rawValue)-reset-wake-"
    }

    var offerDate: Date {
        self.expiry.addingTimeInterval(-Self.offerLeadTime)
    }

    var wakeDate: Date {
        self.expiry.addingTimeInterval(-self.leadTime - Self.wakeLeadTime)
    }

    /// Doubles as the notification identifier, so a click can be matched even after a relaunch.
    var identifier: String {
        self.tag.isEmpty ? self.untaggedIdentifier : "\(self.untaggedIdentifier)-\(self.tag)"
    }

    /// Used before resets had tags. An offer or a choice from then still counts.
    var untaggedIdentifier: String {
        "\(Self.identifierPrefix(self.provider))\(Int(self.expiry.timeIntervalSince1970))"
    }

    static func expiry(identifier: String, provider: UsageProvider) -> Date? {
        let prefix = self.identifierPrefix(provider)
        guard identifier.hasPrefix(prefix),
              let seconds = TimeInterval(identifier.dropFirst(prefix.count).prefix { $0 != "-" })
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// Auto-apply only works while the Mac is awake. A day before one provider's reset expires, this offers to keep the
/// Mac awake until it is used or to schedule a wake-up for it, and carries out the choice.
@MainActor
final class ResetCreditWakeCoordinator {
    struct Dependencies {
        var userDefaults: UserDefaults
        var powerAssertion: AgentSessionPowerAssertion
        var scheduleWake: @Sendable (Date) async throws -> Void
        /// Posts the offer; `wakeFailed` selects the follow-up shown when scheduling a wake-up did not work.
        /// `completion` tells whether macOS accepted it.
        var postOffer: @MainActor (
            _ plan: ResetCreditWakePlan,
            _ wakeFailed: Bool,
            _ completion: @escaping @MainActor (Bool) -> Void) -> Void
        var isEnabled: @MainActor () -> Bool
        var now: @MainActor () -> Date = { Date() }
    }

    private enum Progress: String {
        case offered
        case keepAwake
        case wakeRequested
        case wakeScheduled
    }

    private let provider: UsageProvider
    private let dependencies: Dependencies
    private(set) var plan: ResetCreditWakePlan?
    private var offerTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var assertionID: UInt32?

    init(provider: UsageProvider, dependencies: Dependencies) {
        self.provider = provider
        self.dependencies = dependencies
    }

    static func progressKey(_ provider: UsageProvider) -> String {
        "\(provider.rawValue)ResetCreditWakeProgress"
    }

    var isHoldingAwake: Bool {
        self.assertionID != nil
    }

    /// Follows the credit auto-apply is armed for. `nil` (redeemed, expired, or turned off) lets the Mac sleep again.
    func update(expiry: Date?, leadTime: TimeInterval = 0, tag: String = "") {
        let plan = expiry.map {
            ResetCreditWakePlan(provider: self.provider, expiry: $0, leadTime: leadTime, tag: tag)
        }
        guard plan != self.plan else { return }
        self.stop()
        self.plan = plan
        guard let plan else { return }
        self.observeEnabled()
        self.resume(plan)
    }

    /// Ignores offers that belong to another provider.
    func handle(_ choice: ResetCreditWakeChoice, identifier: String) {
        guard let expiry = ResetCreditWakePlan.expiry(identifier: identifier, provider: self.provider),
              expiry > self.dependencies.now()
        else { return }
        self.setProgress(choice == .keepAwake ? .keepAwake : .wakeRequested, identifier: identifier)
        // After a relaunch the plan is not known yet; the stored choice is picked up by the first refresh.
        guard let plan = self.plan, [plan.identifier, plan.untaggedIdentifier].contains(identifier)
        else { return }
        self.resume(plan)
    }

    private func resume(_ plan: ResetCreditWakePlan) {
        var progress = self.progress(plan)
        // A wake-up scheduled for another time would miss the reset, so ask again.
        if progress == .wakeScheduled, self.scheduledWakeDate(plan) != plan.wakeDate {
            progress = nil
        }
        switch progress {
        case nil:
            self.scheduleOffer(plan, at: plan.offerDate)
        case .offered:
            break
        case .keepAwake:
            self.hold(plan, from: self.dependencies.now())
        case .wakeRequested:
            self.requestWake(plan)
        case .wakeScheduled:
            self.hold(plan, from: plan.wakeDate)
        }
    }

    private func offer(_ plan: ResetCreditWakePlan, wakeFailed: Bool = false) {
        guard self.plan == plan, self.dependencies.isEnabled(), self.dependencies.now() < plan.wakeDate else { return }
        // Not remembered as offered until it is on screen; a relaunch must not repeat a declined wake-up either.
        self.setProgress(nil, identifier: plan.identifier)
        self.setProgress(nil, identifier: plan.untaggedIdentifier)
        self.dependencies.postOffer(plan, wakeFailed) { [weak self] delivered in
            // A choice can arrive before this does.
            guard let self, self.progress(plan) == nil else { return }
            if delivered {
                self.setProgress(.offered, identifier: plan.identifier)
            } else if self.plan == plan {
                let retry = self.dependencies.now().addingTimeInterval(ResetCreditWakePlan.offerRetryDelay)
                self.scheduleOffer(plan, at: retry)
            }
        }
    }

    private func scheduleOffer(_ plan: ResetCreditWakePlan, at date: Date) {
        self.offerTask?.cancel()
        self.offerTask = Task { [weak self] in
            guard await self?.sleep(until: date) == true else { return }
            self?.offer(plan)
        }
    }

    private func requestWake(_ plan: ResetCreditWakePlan) {
        guard self.wakeTask == nil else { return }
        // Too late for a wake-up to be scheduled reliably, so stay awake for the few minutes that are left.
        guard plan.wakeDate.timeIntervalSince(self.dependencies.now()) > 60 else {
            self.hold(plan, from: self.dependencies.now())
            return
        }
        self.wakeTask = Task { [weak self, scheduleWake = self.dependencies.scheduleWake] in
            let succeeded: Bool
            do {
                try await scheduleWake(plan.wakeDate)
                succeeded = true
            } catch {
                succeeded = false
            }
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            if succeeded {
                self.setProgress(.wakeScheduled, identifier: plan.identifier, wakeDate: plan.wakeDate)
                self.resume(plan)
            } else {
                self.offer(plan, wakeFailed: true)
            }
        }
    }

    /// Blocks idle sleep from `start` until the credit expires. Closing the lid still sleeps the Mac.
    private func hold(_ plan: ResetCreditWakePlan, from start: Date) {
        self.holdTask?.cancel()
        if start <= self.dependencies.now() { self.acquire() }
        self.holdTask = Task { [weak self] in
            guard await self?.sleep(until: start) == true else { return }
            self?.acquire()
            guard await self?.sleep(until: plan.expiry) == true else { return }
            self?.release()
        }
    }

    /// False when cancelled. The continuous clock keeps counting through system sleep, so this is due on wake.
    private func sleep(until date: Date) async -> Bool {
        let delay = date.timeIntervalSince(self.dependencies.now())
        if delay > 0 { try? await Task.sleep(for: .seconds(delay), clock: .continuous) }
        return !Task.isCancelled
    }

    private func observeEnabled() {
        withObservationTracking {
            _ = self.dependencies.isEnabled()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.plan != nil else { return }
                if self.dependencies.isEnabled() {
                    self.observeEnabled()
                } else {
                    self.update(expiry: nil)
                }
            }
        }
    }

    private func stop() {
        self.offerTask?.cancel()
        self.offerTask = nil
        self.holdTask?.cancel()
        self.holdTask = nil
        self.wakeTask?.cancel()
        self.wakeTask = nil
        self.release()
    }

    private func acquire() {
        guard self.assertionID == nil else { return }
        self.assertionID = self.dependencies.powerAssertion.acquire()
    }

    private func release() {
        guard let assertionID = self.assertionID else { return }
        self.assertionID = nil
        self.dependencies.powerAssertion.release(assertionID)
    }

    private func stored(_ plan: ResetCreditWakePlan) -> String? {
        self.storedProgress[plan.identifier] ?? self.storedProgress[plan.untaggedIdentifier]
    }

    private func progress(_ plan: ResetCreditWakePlan) -> Progress? {
        self.stored(plan)?.split(separator: "@").first.flatMap { Progress(rawValue: String($0)) }
    }

    private func scheduledWakeDate(_ plan: ResetCreditWakePlan) -> Date? {
        self.stored(plan)?.split(separator: "@").dropFirst().first
            .flatMap { TimeInterval($0) }
            .map(Date.init(timeIntervalSinceReferenceDate:))
    }

    private func setProgress(_ progress: Progress?, identifier: String, wakeDate: Date? = nil) {
        let now = self.dependencies.now()
        var stored = self.storedProgress.filter { key, _ in
            ResetCreditWakePlan.expiry(identifier: key, provider: self.provider).map { $0 > now } ?? false
        }
        stored[identifier] = progress.map {
            $0.rawValue + (wakeDate.map { "@\($0.timeIntervalSinceReferenceDate)" } ?? "")
        }
        self.dependencies.userDefaults.set(stored, forKey: Self.progressKey(self.provider))
    }

    private var storedProgress: [String: String] {
        self.dependencies.userDefaults.object(forKey: Self.progressKey(self.provider)) as? [String: String] ?? [:]
    }
}

/// Schedules a one-time wake-up. macOS only accepts this from root, so it shows the system administrator prompt.
enum SystemWakeScheduler {
    private static let script = """
    on run argv
        do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges
    end run
    """

    /// The date is the only variable part of a command that runs as root.
    static func command(wakeDate: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM/dd/yy HH:mm:ss"
        return "/usr/bin/pmset schedule wake '\(formatter.string(from: wakeDate))' CodexBar"
    }

    static func schedule(wakeDate: Date, prompt: String) async throws {
        _ = try await SubprocessRunner.run(
            binary: "/usr/bin/osascript",
            arguments: ["-e", self.script, self.command(wakeDate: wakeDate), prompt],
            environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"],
            timeout: 5 * 60,
            label: "schedule-reset-wake")
    }
}
