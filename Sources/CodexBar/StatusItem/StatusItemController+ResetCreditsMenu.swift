import AppKit
import CodexBarCore
import SwiftUI

extension StatusItemController {
    static let resetCreditsRowID = "menuCardResetCredits"

    /// Saved resets CodexBar can act on get their own card row, so the row itself can open the options.
    static func showsResetCreditsRow(_ model: UsageMenuCardView.Model) -> Bool {
        SettingsStore.resetCreditProviders.contains(model.provider) && model.limitResetCredits != nil
    }

    func makeResetCreditsMenuCardItem(
        model: UsageMenuCardView.Model,
        layoutModel: UsageMenuCardView.Model,
        width: CGFloat) -> NSMenuItem
    {
        self.makeMenuCardItem(
            UsageMenuCardResetCreditsSectionView(model: model, width: width),
            id: Self.resetCreditsRowID,
            width: width,
            heightCacheScope: layoutModel.provider.rawValue,
            heightCacheFingerprint: layoutModel.heightFingerprint(section: "resetCredits"),
            submenu: self.makeResetCreditsSubmenu(provider: layoutModel.provider))
    }

    func makeResetCreditsSubmenu(provider: UsageProvider) -> NSMenu {
        let submenu = NSMenu(title: L("Limit Reset Credits"))
        submenu.autoenablesItems = false
        for credit in self.store.usableResetCredits(for: provider) {
            let child = NSMenuItem(
                title: credit.title,
                action: #selector(self.useResetCredit(_:)),
                keyEquivalent: "")
            child.target = self
            child.isEnabled = credit.isUsable
            child.representedObject = credit
            if let nextExpiry = credit.nextExpiry {
                child.badge = NSMenuItemBadge(string: L(UsageFormatter.resetCountdownDuration(from: nextExpiry)))
            }
            submenu.addItem(child)
        }
        submenu.addItem(.separator())
        for option in ResetCreditOption.allCases {
            let child = NSMenuItem(
                title: option.menuTitle(minutes: self.settings.resetCreditMinutes(option, for: provider)),
                action: #selector(self.toggleResetCreditOption(_:)),
                keyEquivalent: "")
            child.target = self
            child.state = self.settings.isResetCreditOptionEnabled(option, for: provider) ? .on : .off
            child.representedObject = [option.rawValue, provider.rawValue]
            submenu.addItem(child)
        }
        return submenu
    }

    @objc func useResetCredit(_ sender: NSMenuItem) {
        guard let credit = sender.representedObject as? UsableResetCredit, credit.isUsable else { return }
        NSApp.activate(ignoringOtherApps: true)
        // Cancel is the default button there, so a stray Return cannot spend a reset.
        guard self.presentLoginConfirmation(
            title: credit.title + "?",
            message: credit.confirmationText(),
            confirmButtonTitle: L("reset_use_button"))
        else { return }
        Task { @MainActor [weak self] in
            guard let self, let message = await self.store.useResetCredit(credit)?.message else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.presentLoginAlert(title: credit.title, message: message)
        }
    }

    @objc func toggleResetCreditOption(_ sender: NSMenuItem) {
        guard let represented = sender.representedObject as? [String], represented.count == 2,
              let option = ResetCreditOption(rawValue: represented[0]),
              let provider = UsageProvider(rawValue: represented[1])
        else { return }
        let enabled = !self.settings.isResetCreditOptionEnabled(option, for: provider)
        self.store.setResetCreditOption(option, enabled: enabled, for: provider)
        sender.state = enabled ? .on : .off
    }
}

struct UsageMenuCardResetCreditsSectionView: View {
    let model: UsageMenuCardView.Model
    let width: CGFloat
    @Environment(\.menuCardRefreshMonitor) private var refreshMonitor

    var body: some View {
        // Keep the measured row when a live update no longer has credits; the next rebuild removes it.
        if let presentation = self.liveModel.limitResetCredits ?? self.model.limitResetCredits {
            LimitResetCreditsContent(presentation: presentation)
                .padding(.horizontal, UsageMenuCardLayout.horizontalPadding)
                .padding(.top, UsageMenuCardLayout.sectionTopPadding)
                .padding(.bottom, UsageMenuCardLayout.sectionBottomPadding)
                .frame(width: self.width, alignment: .leading)
        }
    }

    private var liveModel: UsageMenuCardView.Model {
        guard self.model.usesLiveSubtitle else { return self.model }
        return self.refreshMonitor?.model(for: self.model.provider, fallback: self.model) ?? self.model
    }
}
