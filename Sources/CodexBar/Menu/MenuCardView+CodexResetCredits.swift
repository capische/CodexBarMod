import CodexBarCore
import SwiftUI

extension ClaudeLimitResetKind {
    var title: String {
        switch self {
        case .fable: L("reset_kind_fable")
        case .limits: L("reset_kind_limits")
        }
    }
}

struct LimitResetCreditPresentationItem: Equatable {
    let expiryText: String
    let compactExpiryText: String
}

struct LimitResetCreditsPresentation: Equatable {
    let text: String
    let items: [LimitResetCreditPresentationItem]

    var expirySummaryText: String {
        let visibleItems = self.items.prefix(4).map(\.compactExpiryText)
        let hiddenCount = self.items.count - visibleItems.count
        let suffix = hiddenCount > 0 ? ["+\(hiddenCount)"] : []
        return (visibleItems + suffix).joined(separator: " · ")
    }

    var helpText: String {
        self.items.enumerated().map { index, item in
            "\(index + 1). \(item.expiryText)"
        }.joined(separator: "\n")
    }

    var accessibilityLabel: String {
        [L("Limit Reset Credits"), self.text, self.helpText]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    static func make(
        snapshot: CodexRateLimitResetCreditsSnapshot,
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> LimitResetCreditsPresentation?
    {
        let inventory = snapshot.availableInventory(at: now)
        guard !inventory.credits.isEmpty else { return nil }
        return Self.make(
            expirations: inventory.credits.map(\.expiresAt),
            resetStyle: resetStyle,
            now: now)
    }

    static func make(
        snapshot: GrokRateLimitResetCreditsSnapshot,
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> LimitResetCreditsPresentation?
    {
        self.make(
            expirations: snapshot.availableExpirations(at: now).map(Optional.some),
            resetStyle: resetStyle,
            now: now)
    }

    /// Claude resets name their kind. Kinds Claude did not describe keep the general "available" wording.
    static func make(
        resets: [ClaudeRateLimitResetCreditsSnapshot.Reset],
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> LimitResetCreditsPresentation?
    {
        guard let base = self.make(expirations: resets.map(\.expiresAt), resetStyle: resetStyle, now: now)
        else { return nil }
        let kinds: [ClaudeLimitResetKind?] = [.fable, .limits, nil]
        let counts = kinds.compactMap { kind -> String? in
            let count = resets.count { $0.kind == kind }
            return count > 0 ? "\(kind?.title ?? L("reset_kind_other")): \(count)" : nil
        }
        return LimitResetCreditsPresentation(
            text: resets.contains { $0.kind != nil } ? counts.joined(separator: " · ") : base.text,
            items: zip(resets, base.items).map { reset, item in
                guard let kind = reset.kind else { return item }
                return LimitResetCreditPresentationItem(
                    expiryText: "\(kind.title): \(item.expiryText)",
                    compactExpiryText: item.compactExpiryText)
            })
    }

    private static func availableText(count: Int) -> String {
        count == 1 ? L("1 available") : String(format: L("%d available"), count)
    }

    static func make(
        expirations: [Date?],
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> LimitResetCreditsPresentation?
    {
        guard !expirations.isEmpty else { return nil }
        return LimitResetCreditsPresentation(
            text: self.availableText(count: expirations.count),
            items: expirations.map { expiration in
                Self.presentationItem(expiresAt: expiration, resetStyle: resetStyle, now: now)
            })
    }

    private static func presentationItem(
        expiresAt: Date?,
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> LimitResetCreditPresentationItem
    {
        guard let expiresAt else {
            return LimitResetCreditPresentationItem(expiryText: L("No expiry"), compactExpiryText: L("No expiry"))
        }
        let formattedTime = Self.formattedTime(expiresAt, resetStyle: resetStyle, now: now)
        let compactExpiryText = resetStyle == .countdown
            ? L(UsageFormatter.resetCountdownDuration(from: expiresAt, now: now))
            : formattedTime
        return LimitResetCreditPresentationItem(
            expiryText: String(format: L("Expires %@"), formattedTime),
            compactExpiryText: compactExpiryText)
    }

    private static func formattedTime(
        _ expiresAt: Date,
        resetStyle: ResetTimeDisplayStyle,
        now: Date) -> String
    {
        switch resetStyle {
        case .absolute:
            UsageFormatter.resetDescription(from: expiresAt, now: now)
        case .countdown:
            UsageFormatter.resetCountdownDescription(from: expiresAt, now: now)
        }
    }
}

struct LimitResetCreditsContent: View {
    let presentation: LimitResetCreditsPresentation
    @Environment(\.menuItemHighlighted) private var isHighlighted

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Limit Reset Credits"))
                .font(.body)
                .fontWeight(.medium)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(self.presentation.text)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(MenuHighlightStyle.primary(self.isHighlighted))
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "clock")
                        .font(.caption2)
                    // The tooltip lists the others.
                    Text(self.presentation.items.first?.compactExpiryText ?? "")
                        .font(.caption)
                        .foregroundStyle(MenuHighlightStyle.secondary(self.isHighlighted))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(MenuHighlightStyle.secondary(self.isHighlighted))
                .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(self.presentation.helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(self.presentation.accessibilityLabel)
    }
}

extension UsageMenuCardView.Model {
    static func limitResetCredits(input: Input) -> LimitResetCreditsPresentation? {
        switch input.provider {
        case .codex:
            guard let resetCredits = input.snapshot?.codexResetCredits else { return nil }
            return LimitResetCreditsPresentation.make(
                snapshot: resetCredits,
                resetStyle: input.resetTimeDisplayStyle,
                now: input.now)
        case .grok:
            guard input.showOptionalCreditsAndExtraUsage else { return nil }
            guard let resetCredits = input.snapshot?.grokResetCredits else { return nil }
            return LimitResetCreditsPresentation.make(
                snapshot: resetCredits,
                resetStyle: input.resetTimeDisplayStyle,
                now: input.now)
        case .claude:
            guard let resetCredits = input.snapshot?.claudeResetCredits else { return nil }
            return LimitResetCreditsPresentation.make(
                resets: resetCredits.availableResets(at: input.now),
                resetStyle: input.resetTimeDisplayStyle,
                now: input.now)
        default:
            return nil
        }
    }
}
