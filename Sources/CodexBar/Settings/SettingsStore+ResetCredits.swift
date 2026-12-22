import CodexBarCore
import Foundation
import SwiftUI

/// What CodexBar may do about a saved limit reset that is about to expire. Both are opt-in, per provider.
enum ResetCreditOption: String, CaseIterable {
    case autoApply
    case reminder

    var title: String {
        switch self {
        case .autoApply: L("limits_auto_reset_title")
        case .reminder: L("limits_reminder_title")
        }
    }

    /// Selectable times before expiry, in minutes. A reminder choice can hold several.
    var choices: [[Int]] {
        switch self {
        case .autoApply: [[5], [10], [15], [30], [60]]
        case .reminder: [[1440, 60], [1440], [60], [30]]
        }
    }

    var defaultChoice: [Int] {
        switch self {
        case .autoApply: [10]
        case .reminder: [1440, 60]
        }
    }

    /// The submenu sits on the Limit Reset Credits row, so it can stay short.
    func menuTitle(minutes: [Int]) -> String {
        switch self {
        case .autoApply: L("reset_credits_menu_auto", minutes.first ?? 0)
        case .reminder: L("reset_credits_menu_reminder", Self.shortChoiceTitle(minutes))
        }
    }

    static func choiceID(_ minutes: [Int]) -> String {
        minutes.map(String.init).joined(separator: ",")
    }

    static func choiceTitle(_ minutes: [Int]) -> String {
        minutes.compactMap { self.duration($0, style: .full) }.joined(separator: ", ")
    }

    /// For the menu, such as "1 day 1h".
    static func shortChoiceTitle(_ minutes: [Int]) -> String {
        minutes.compactMap { self.duration($0, style: $0 < 1440 ? .abbreviated : .full) }.joined(separator: " ")
    }

    private static func duration(_ minutes: Int, style: DateComponentsFormatter.UnitsStyle) -> String? {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = style
        formatter.allowedUnits = [.day, .hour, .minute]
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = codexBarLocalizedLocale()
        formatter.calendar = calendar
        return formatter.string(from: TimeInterval(minutes * 60))
    }

    var subtitle: String {
        switch self {
        case .autoApply: L("auto_apply_reset_credits_subtitle")
        case .reminder: L("codex_reset_credit_expiry_notifications_subtitle")
        }
    }
}

extension SettingsStore {
    /// Provider-specific by design: only Codex and Claude have saved resets CodexBar can act on.
    static let resetCreditProviders: [UsageProvider] = [.codex, .claude]

    func isResetCreditOptionEnabled(_ option: ResetCreditOption, for provider: UsageProvider) -> Bool {
        guard Self.resetCreditProviders.contains(provider) else { return false }
        return switch option {
        case .autoApply:
            self.defaultsState.resetCreditAutoApplyByProvider[provider.rawValue]
                ?? self.autoApplyResetCreditsBeforeExpiryEnabled
        case .reminder:
            self.defaultsState.resetCreditRemindersByProvider[provider.rawValue]
                ?? self.codexResetCreditExpiryNotificationsEnabled
        }
    }

    /// The chosen times stay stored while the option is off, so turning it on again restores them.
    func resetCreditMinutes(_ option: ResetCreditOption, for provider: UsageProvider) -> [Int] {
        let stored = self.defaultsState.resetCreditTimes["\(option.rawValue).\(provider.rawValue)"]
        return option.choices.first { ResetCreditOption.choiceID($0) == stored } ?? option.defaultChoice
    }

    func setResetCreditMinutes(_ option: ResetCreditOption, minutes: [Int], for provider: UsageProvider) {
        guard Self.resetCreditProviders.contains(provider), option.choices.contains(minutes) else { return }
        var times = self.defaultsState.resetCreditTimes
        times["\(option.rawValue).\(provider.rawValue)"] = ResetCreditOption.choiceID(minutes)
        guard times != self.defaultsState.resetCreditTimes else { return }
        self.setDefault(\.resetCreditTimes, times, key: "resetCreditTimes")
    }

    /// The shared switch in Notifications stays on only while every provider is on, so per-provider choices are
    /// stored only while the providers differ.
    func setResetCreditOption(_ option: ResetCreditOption, enabled: Bool, for provider: UsageProvider) {
        guard Self.resetCreditProviders.contains(provider) else { return }
        var choices = Dictionary(uniqueKeysWithValues: Self.resetCreditProviders.map {
            ($0.rawValue, self.isResetCreditOptionEnabled(option, for: $0))
        })
        choices[provider.rawValue] = enabled
        let allEnabled = choices.values.allSatisfy(\.self)
        let differ = Set(choices.values).count > 1
        switch option {
        case .autoApply:
            self.autoApplyResetCreditsBeforeExpiryEnabled = allEnabled
            if differ { self.setResetCreditAutoApplyByProvider(choices) }
        case .reminder:
            self.codexResetCreditExpiryNotificationsEnabled = allEnabled
            if differ { self.setResetCreditRemindersByProvider(choices) }
        }
    }

    func setResetCreditAutoApplyByProvider(_ choices: [String: Bool]) {
        guard choices != self.defaultsState.resetCreditAutoApplyByProvider else { return }
        self.setDefault(\.resetCreditAutoApplyByProvider, choices, key: "resetCreditAutoApplyByProvider")
    }

    func setResetCreditRemindersByProvider(_ choices: [String: Bool]) {
        guard choices != self.defaultsState.resetCreditRemindersByProvider else { return }
        self.setDefault(\.resetCreditRemindersByProvider, choices, key: "resetCreditRemindersByProvider")
    }
}

extension ProviderSettingsContext {
    private static let resetCreditOffID = "off"

    @MainActor
    func resetCreditPickers() -> [ProviderSettingsPickerDescriptor] {
        ResetCreditOption.allCases.map { option in
            ProviderSettingsPickerDescriptor(
                id: "\(self.provider.rawValue)-reset-credit-\(option.rawValue)",
                title: option.title,
                subtitle: option.subtitle,
                placement: .options,
                binding: Binding(
                    get: {
                        self.settings.isResetCreditOptionEnabled(option, for: self.provider)
                            ? ResetCreditOption.choiceID(self.settings.resetCreditMinutes(option, for: self.provider))
                            : Self.resetCreditOffID
                    },
                    set: { selection in
                        self.store.setResetCreditOption(
                            option,
                            enabled: selection != Self.resetCreditOffID,
                            minutes: option.choices.first { ResetCreditOption.choiceID($0) == selection },
                            for: self.provider)
                    }),
                options: [ProviderSettingsPickerOption(id: Self.resetCreditOffID, title: "Off")]
                    + option.choices.map {
                        ProviderSettingsPickerOption(
                            id: ResetCreditOption.choiceID($0),
                            title: ResetCreditOption.choiceTitle($0),
                            localizesTitle: false)
                    },
                isVisible: nil,
                onChange: nil)
        }
    }
}
