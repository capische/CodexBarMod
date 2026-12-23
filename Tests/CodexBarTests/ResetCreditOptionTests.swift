import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

@MainActor
@Suite(.serialized)
struct ResetCreditOptionTests {
    private func makeStore(_ settings: SettingsStore) -> UsageStore {
        UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }

    private func claudeSnapshot(expiry: Date?) -> UsageSnapshot {
        UsageSnapshot(
            primary: RateWindow(usedPercent: 10, windowMinutes: 300, resetsAt: nil, resetDescription: nil),
            secondary: nil,
            claudeResetCredits: expiry.map {
                ClaudeRateLimitResetCreditsSnapshot(expirations: [$0], updatedAt: Date())
            },
            updatedAt: Date())
    }

    @Test(arguments: ResetCreditOption.allCases)
    func `one provider can be enabled without the other and survives a restart`(option: ResetCreditOption) {
        let defaults = InMemoryUserDefaults()
        let settings = testSettingsStore(suiteName: #function, userDefaults: defaults)
        #expect(!settings.isResetCreditOptionEnabled(option, for: .codex))
        #expect(!settings.isResetCreditOptionEnabled(option, for: .claude))

        settings.setResetCreditOption(option, enabled: true, for: .codex)
        let reloaded = testSettingsStore(suiteName: #function, userDefaults: defaults)
        #expect(reloaded.isResetCreditOptionEnabled(option, for: .codex))
        #expect(!reloaded.isResetCreditOptionEnabled(option, for: .claude))
        #expect(!self.sharedSwitch(option, reloaded))

        reloaded.setResetCreditOption(option, enabled: true, for: .claude)
        #expect(self.sharedSwitch(option, reloaded))

        reloaded.setResetCreditOption(option, enabled: false, for: .codex)
        #expect(!self.sharedSwitch(option, reloaded))
        #expect(reloaded.isResetCreditOptionEnabled(option, for: .claude))
    }

    @Test
    func `the shared switches set both providers and options stay independent`() {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        settings.setResetCreditOption(.autoApply, enabled: true, for: .claude)
        #expect(!settings.isResetCreditOptionEnabled(.reminder, for: .claude))
        settings.autoApplyResetCreditsBeforeExpiryEnabled = false
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        settings.autoApplyResetCreditsBeforeExpiryEnabled = true
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .codex))
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .grok))
    }

    @Test
    func `turning auto apply off disarms a scheduled reset at once`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        let metadata = try #require(ProviderDefaults.metadata[.claude])
        settings.setProviderEnabled(provider: .claude, metadata: metadata, enabled: true)
        let store = self.makeStore(settings)
        store.setResetCreditOption(.autoApply, enabled: true, for: .claude)
        let expiry = Date().addingTimeInterval(48 * 3600)
        store.scheduleResetCreditAutoApply(
            provider: .claude,
            snapshot: self.claudeSnapshot(expiry: expiry),
            sourceLabel: "oauth")
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == expiry)

        store.setResetCreditOption(.autoApply, enabled: false, for: .claude)
        #expect(store.resetCreditAutoApplyStates[.claude]?.targetExpiry == nil)
        #expect(store.resetCreditAutoApplyStates[.claude]?.task == nil)
    }

    @Test
    func `reset credits row opens the options and toggles one provider`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        settings.providerDetectionCompleted = true
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        settings.mergeIcons = false
        for provider in UsageProvider.allCases {
            guard let metadata = ProviderDefaults.metadata[provider] else { continue }
            settings.setProviderEnabled(provider: provider, metadata: metadata, enabled: provider == .claude)
        }
        let store = self.makeStore(settings)
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: UsageFetcher(environment: [:]).loadAccountInfo(),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer { controller.releaseStatusItemsForTesting() }
        func ids(_ menu: NSMenu) -> [String] {
            menu.items.compactMap { $0.representedObject as? String }
        }

        store._setSnapshotForTesting(self.claudeSnapshot(expiry: nil), provider: .claude)
        let empty = controller.makeMenu(for: .claude)
        controller.menuWillOpen(empty)
        #expect(!ids(empty).contains(StatusItemController.resetCreditsRowID))
        controller.menuDidClose(empty)

        store._setSnapshotForTesting(
            self.claudeSnapshot(expiry: Date().addingTimeInterval(48 * 3600)),
            provider: .claude)
        let menu = controller.makeMenu(for: .claude)
        controller.menuWillOpen(menu)
        #expect(ids(menu).count(where: { $0 == StatusItemController.resetCreditsRowID }) == 1)
        let rowIndex = try #require(menu.items.firstIndex {
            ($0.representedObject as? String) == StatusItemController.resetCreditsRowID
        })
        #expect(menu.items[rowIndex - 1].isSeparatorItem)
        #expect(menu.items[rowIndex + 1].isSeparatorItem)
        #expect(!zip(menu.items, menu.items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem })

        let items = try #require(menu.items[rowIndex].submenu?.items).filter { $0.representedObject is [String] }
        #expect(items.map(\.state) == [.off, .off])
        controller.toggleResetCreditOption(items[0])
        #expect(items.map(\.state) == [.on, .off])
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: .codex))
        #expect(!settings.isResetCreditOptionEnabled(.reminder, for: .claude))
    }

    @Test(arguments: [UsageProvider.codex, .claude])
    func `settings dropdown offers off and times and remembers the time`(provider: UsageProvider) throws {
        let defaults = InMemoryUserDefaults()
        let settings = testSettingsStore(suiteName: #function, userDefaults: defaults)
        let store = self.makeStore(settings)
        let context = ProviderSettingsContext(
            provider: provider,
            settings: settings,
            store: store,
            statusText: { _ in nil },
            setStatusText: { _, _ in },
            lastAppActiveRunAt: { _ in nil },
            setLastAppActiveRunAt: { _, _ in },
            requestConfirmation: { _ in },
            runLoginFlow: {})
        let implementation = try #require(ProviderCatalog.implementation(for: provider))
        let pickers = implementation.settingsPickers(context: context).filter { $0.placement == .options }
        try #require(pickers.count == 2)
        #expect(pickers[0].options.map(\.id) == ["off", "5", "10", "15", "30", "60"])
        #expect(pickers[1].options.map(\.id) == ["off", "1440,60", "1440", "60", "30"])
        #expect(pickers.map(\.binding.wrappedValue) == ["off", "off"])

        pickers[0].binding.wrappedValue = "30"
        #expect(pickers.map(\.binding.wrappedValue) == ["30", "off"])
        #expect(store.resetCreditAutoApplyLeadTime(for: provider) == 1800)
        pickers[0].binding.wrappedValue = "off"
        #expect(!settings.isResetCreditOptionEnabled(.autoApply, for: provider))
        let reloaded = testSettingsStore(suiteName: #function, userDefaults: defaults)
        #expect(reloaded.resetCreditMinutes(.autoApply, for: provider) == [30])
        #expect(reloaded.resetCreditMinutes(.reminder, for: provider) == [1440, 60])
    }

    @Test
    func `the chosen time decides when a reset is used`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        let metadata = try #require(ProviderDefaults.metadata[.claude])
        settings.setProviderEnabled(provider: .claude, metadata: metadata, enabled: true)
        let store = self.makeStore(settings)
        let expiry = Date().addingTimeInterval(48 * 3600)
        for minutes in [10, 60] {
            store.setResetCreditOption(.autoApply, enabled: true, minutes: [minutes], for: .claude)
            #expect(store.resetCreditAutoApplyStates[.claude]?.fireDate == nil)
            store.scheduleResetCreditAutoApply(
                provider: .claude,
                snapshot: self.claudeSnapshot(expiry: expiry),
                sourceLabel: "oauth")
            #expect(store.resetCreditAutoApplyStates[.claude]?.fireDate ==
                expiry.addingTimeInterval(TimeInterval(-minutes * 60)))
        }
        store.setResetCreditOption(.autoApply, enabled: false, for: .claude)
    }

    @Test
    func `menu titles stay short`() {
        #expect(ResetCreditOption.autoApply.menuTitle(minutes: [10]) == "Auto-reset 10 min before expiry")
        #expect(ResetCreditOption.reminder.choices.map { ResetCreditOption.reminder.menuTitle(minutes: $0) }
            == ["Remind in 1 day 1h", "Remind in 1 day", "Remind in 1h", "Remind in 30m"])
    }

    @Test
    func `a single reminder time skips the other stages`() {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        var posts = 0
        let notifier = CodexResetCreditExpiryNotifier(
            reminderThresholds: [3600],
            userDefaults: InMemoryUserDefaults())
        { _, _, _ in posts += 1 }
        let snapshot = ClaudeRateLimitResetCreditsSnapshot(
            expirations: [now.addingTimeInterval(20 * 3600)],
            updatedAt: now)
        for (offset, expected) in [(0.0, 0), (19.5 * 3600, 1), (19.7 * 3600, 1)] {
            notifier.postExpiringClaudeCreditsIfNeeded(
                snapshot: snapshot,
                summaryEnabled: false,
                countdownEnabled: true,
                resetStyle: .countdown,
                now: now.addingTimeInterval(offset))
            #expect(posts == expected)
        }
    }

    @Test
    func `the shared switch arms and disarms through the store`() throws {
        let settings = testSettingsStore(suiteName: #function, userDefaults: InMemoryUserDefaults())
        let metadata = try #require(ProviderDefaults.metadata[.claude])
        settings.setProviderEnabled(provider: .claude, metadata: metadata, enabled: true)
        let store = self.makeStore(settings)
        store.setResetCreditOptionForAllProviders(.autoApply, enabled: true)
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .codex))
        #expect(settings.isResetCreditOptionEnabled(.autoApply, for: .claude))
        store.scheduleResetCreditAutoApply(
            provider: .claude,
            snapshot: self.claudeSnapshot(expiry: Date().addingTimeInterval(48 * 3600)),
            sourceLabel: "oauth")
        #expect(store.resetCreditAutoApplyStates[.claude]?.task != nil)
        store.setResetCreditOptionForAllProviders(.autoApply, enabled: false)
        #expect(store.resetCreditAutoApplyStates[.claude]?.task == nil)
    }

    @Test
    func `exported preferences keep different reminder choices and never auto apply`() throws {
        let source = testSettingsStore(suiteName: "source", userDefaults: InMemoryUserDefaults())
        let untouched = try source.exportPreferences().encoded()
        #expect(untouched.range(of: Data("resetCredit".utf8)) == nil)
        source.setResetCreditOption(.reminder, enabled: true, for: .codex)
        source.setResetCreditMinutes(.reminder, minutes: [60], for: .codex)
        source.setResetCreditOption(.autoApply, enabled: true, for: .claude)
        source.setResetCreditMinutes(.autoApply, minutes: [30], for: .claude)
        let document = try PreferencesDocument(data: source.exportPreferences().encoded())

        let target = testSettingsStore(suiteName: "target", userDefaults: InMemoryUserDefaults())
        try target.importPreferences(document)
        #expect(target.isResetCreditOptionEnabled(.reminder, for: .codex))
        #expect(!target.isResetCreditOptionEnabled(.reminder, for: .claude))
        #expect(target.resetCreditMinutes(.reminder, for: .codex) == [60])
        #expect(!target.isResetCreditOptionEnabled(.autoApply, for: .claude))
        #expect(target.resetCreditMinutes(.autoApply, for: .claude) == [10])

        // A later document that only knows the shared switch replaces the choices per provider.
        var shared = PreferencesDocument()
        try shared.set("codexResetCreditExpiryNotificationsEnabled", true)
        try target.importPreferences(document.merging(shared))
        #expect(target.isResetCreditOptionEnabled(.reminder, for: .claude))
    }

    private func sharedSwitch(_ option: ResetCreditOption, _ settings: SettingsStore) -> Bool {
        switch option {
        case .autoApply: settings.autoApplyResetCreditsBeforeExpiryEnabled
        case .reminder: settings.codexResetCreditExpiryNotificationsEnabled
        }
    }
}
