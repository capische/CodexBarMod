import Foundation

/// What a saved Claude reset gives back.
public enum ClaudeLimitResetKind: Sendable, Equatable {
    /// Returns what Fable used, to its own limit and to the weekly limit.
    case fable
    /// Refills the whole weekly limit along with the 5-hour one.
    case limits
}

/// Whose resets an inventory lists, as a one-way hash. A claim is only sent for the owner it was confirmed for.
public struct ClaudeResetCreditOwner: Sendable, Equatable {
    public let id: String
    /// False when only the login itself could be identified. Such an owner changes when that login is renewed, so it
    /// must not key anything that outlives one refresh.
    public let isStable: Bool

    private init(kind: String, value: String, isStable: Bool) {
        self.id = ClaudeOAuthCredentialsStore.sha256Hex(Data("codexbar:claude-reset-owner:v1\0\(kind)\0\(value)".utf8))
        self.isStable = isStable
    }

    /// Web and OAuth report the same organization for one account, so both give the same owner.
    public static func organization(_ uuid: String) -> Self {
        Self(kind: "organization", value: uuid.lowercased(), isStable: true)
    }

    static func credential(_ identifier: String) -> Self {
        Self(kind: "credential", value: identifier, isStable: false)
    }
}

/// Claude usage-limit resets ("Reset for free" in Claude Settings > Usage), read from the `cedar_ember`
/// block of the Claude Web or OAuth usage response.
///
/// Display-safe, live-only inventory. Grant identifiers are redemption handles; they stay in the internal response
/// types for `ClaudeLimitResetClaim`, so they never enter a UsageSnapshot, its persisted JSON, or CLI output. The
/// usage request skips the URL cache, so the raw response is not kept on disk either.
public struct ClaudeRateLimitResetCreditsSnapshot: Sendable, Equatable {
    static let detailLabel = "Limit Reset Credits"

    public struct Reset: Sendable, Equatable {
        /// Nil means the reset has no expiry.
        public let expiresAt: Date?
        /// Nil when Claude did not say which limits it clears.
        public let kind: ClaudeLimitResetKind?

        public init(expiresAt: Date?, kind: ClaudeLimitResetKind? = nil) {
            self.expiresAt = expiresAt
            self.kind = kind
        }
    }

    /// Each reset available at `updatedAt`; a grant with `resets_left: 2` contributes two entries.
    public let resets: [Reset]
    public let updatedAt: Date
    public let owner: ClaudeResetCreditOwner?

    public var expirations: [Date?] {
        self.resets.map(\.expiresAt)
    }

    public init(resets: [Reset], updatedAt: Date, owner: ClaudeResetCreditOwner? = nil) {
        self.resets = resets
        self.updatedAt = updatedAt
        self.owner = owner
    }

    public init(expirations: [Date?], updatedAt: Date) {
        self.init(resets: expirations.map { Reset(expiresAt: $0) }, updatedAt: updatedAt)
    }

    public func availableExpirations(at date: Date) -> [Date?] {
        self.availableResets(at: date).map(\.expiresAt)
    }

    /// Each reset still available at `date`, soonest expiry first; resets without an expiry sort last.
    public func availableResets(at date: Date) -> [Reset] {
        self.resets
            .filter { reset in reset.expiresAt.map { $0 > date } ?? true }
            .sorted { lhs, rhs in
                switch (lhs.expiresAt, rhs.expiresAt) {
                case let (lhs?, rhs?): lhs < rhs
                case (_?, nil): true
                default: false
                }
            }
    }

    /// CLI text, CLI JSON, and `codexbar serve` read reset inventory from the generic `usage.details`
    /// surface; the app renders the typed snapshot instead.
    func detailSections(now: Date) -> [ProviderDetailSection] {
        let resets = self.availableResets(at: now)
        guard !resets.isEmpty else { return [] }
        let kinds = [(ClaudeLimitResetKind.fable, "Fable"), (.limits, "weekly")].compactMap { kind, name in
            let count = resets.count { $0.kind == kind }
            return count > 0 ? "\(name): \(count)" : nil
        }
        let value = "\(resets.count) available" + (kinds.isEmpty ? "" : " (\(kinds.joined(separator: ", ")))")
        let nextExpiry = resets.first?.expiresAt
        return [
            .makeSection(rows: [
                .makeRow(
                    label: Self.detailLabel,
                    value: value,
                    secondaryValue: nextExpiry.map {
                        "Expires \(UsageFormatter.resetDescription(from: $0, now: now))"
                    }),
            ]),
        ]
    }
}

/// Raw `cedar_ember` block. Only `eligible: true` yields an inventory. A malformed grant is dropped
/// without hiding the rest; an implausibly large inventory yields nothing.
struct ClaudeLimitResetStatusResponse: Decodable {
    /// Observed grants hold one reset each. Each reset renders as its own row, so a larger total is
    /// treated as malformed instead of allocated.
    static let maximumResets = 50
    /// Upper bound on grant records, checked before the block is decoded.
    static let maximumGrantRecords = 200

    let eligible: Bool
    let grants: [ClaudeLimitResetGrantResponse]
    /// The grant Claude expects to be used next; it turns down a claim for another one.
    let nextGrantID: String?
    let gates: [String: String]

    private enum CodingKeys: String, CodingKey {
        case eligible
        case grants
        case nextGrantID = "next_grant_id"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.eligible = try container.decode(Bool.self, forKey: .eligible)
        self.nextGrantID = try? container.decodeIfPresent(String.self, forKey: .nextGrantID)
        self.gates = ClaudeLimitResetGates.read(from: decoder)
        var records = try container.nestedUnkeyedContainer(forKey: .grants)
        var grants: [ClaudeLimitResetGrantResponse] = []
        while !records.isAtEnd {
            guard records.currentIndex < Self.maximumGrantRecords else {
                throw DecodingError.dataCorruptedError(
                    forKey: .grants,
                    in: container,
                    debugDescription: "Too many reset grants")
            }
            if let grant = try records.decode(LossyGrant.self).grant {
                grants.append(grant)
            }
        }
        self.grants = grants
    }

    /// `usable_now` is not consulted: a saved reset counts even while Claude gates redemption. A grant that has
    /// not started yet is left out until a refresh after its start.
    func snapshot(updatedAt: Date, owner: ClaudeResetCreditOwner? = nil) -> ClaudeRateLimitResetCreditsSnapshot? {
        guard self.eligible else { return nil }
        var resets: [ClaudeRateLimitResetCreditsSnapshot.Reset] = []
        for grant in self.grants where grant.isAvailable(at: updatedAt) {
            guard grant.resetsLeft <= Self.maximumResets - resets.count else { return nil }
            resets.append(contentsOf: repeatElement(
                .init(expiresAt: grant.endsAt, kind: grant.kind),
                count: grant.resetsLeft))
        }
        guard !resets.isEmpty else { return nil }
        return ClaudeRateLimitResetCreditsSnapshot(resets: resets, updatedAt: updatedAt, owner: owner)
    }

    private struct LossyGrant: Decodable {
        let grant: ClaudeLimitResetGrantResponse?

        init(from decoder: Decoder) throws {
            self.grant = try? ClaudeLimitResetGrantResponse(from: decoder)
        }
    }
}

/// Fields that say why Claude would refuse a reset. Only logged, because their exact meaning is not confirmed.
private enum ClaudeLimitResetGates: String, CodingKey, CaseIterable {
    case useRequiresLimit = "use_requires_limit"
    case cooldownUntil = "cooldown_until"
    case authUnavailableReason = "auth_unavailable_reason"
    case atLimit = "at_limit"

    static func read(from decoder: Decoder) -> [String: String] {
        guard let container = try? decoder.container(keyedBy: Self.self) else { return [:] }
        return self.allCases.reduce(into: [:]) { gates, key in
            if let flag = try? container.decode(Bool.self, forKey: key) {
                gates[key.rawValue] = "\(flag)"
            } else if let text = try? container.decode(String.self, forKey: key) {
                gates[key.rawValue] = String(text.prefix(80))
            }
        }
    }
}

struct ClaudeLimitResetGrantResponse: Decodable {
    /// Redemption handle. Optional, because a grant without one can still be displayed.
    let id: String?
    /// False while Claude would refuse to redeem the grant. Does not affect the displayed inventory.
    let usableNow: Bool?
    let resetsLeft: Int
    let resetsTotal: Int?
    let startsAt: Date?
    let endsAt: Date?
    /// Required: a grant whose pause state is unknown is dropped rather than counted.
    let paused: Bool
    /// Nil when Claude does not say, so the reset keeps its general label.
    let kind: ClaudeLimitResetKind?
    let gates: [String: String]

    private enum CodingKeys: String, CodingKey {
        case id
        case usableNow = "usable_now"
        case resetsLeft = "resets_left"
        case resetsTotal = "resets_total"
        case startsAt = "starts_at"
        case endsAt = "ends_at"
        case paused
        case clears
        case givesBackWeekly = "gives_back_weekly"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try? container.decodeIfPresent(String.self, forKey: .id)
        self.usableNow = try? container.decodeIfPresent(Bool.self, forKey: .usableNow)
        self.resetsLeft = try container.decode(Int.self, forKey: .resetsLeft)
        self.resetsTotal = try container.decodeIfPresent(Int.self, forKey: .resetsTotal)
        self.startsAt = try Self.decodeBound(container, forKey: .startsAt)
        self.endsAt = try Self.decodeBound(container, forKey: .endsAt)
        self.paused = try container.decode(Bool.self, forKey: .paused)
        self.kind = Self.kind(
            clears: (try? container.decodeIfPresent([String].self, forKey: .clears)) ?? [],
            givesBackWeekly: (try? container.decodeIfPresent(Bool.self, forKey: .givesBackWeekly)) ?? false)
        self.gates = ClaudeLimitResetGates.read(from: decoder)
        guard self.resetsLeft >= 0, self.resetsTotal.map({ $0 >= self.resetsLeft }) ?? true else {
            throw DecodingError.dataCorruptedError(
                forKey: .resetsLeft,
                in: container,
                debugDescription: "resets_left must be between 0 and resets_total")
        }
    }

    /// A Fable reset was observed to clear `five_hour` and `seven_day_overage_included` (the Fable limit) with
    /// `gives_back_weekly: true`. Clearing the whole week makes it an ordinary limits reset.
    private static func kind(clears: [String], givesBackWeekly: Bool) -> ClaudeLimitResetKind? {
        if clears.contains("seven_day") { return .limits }
        if givesBackWeekly || clears.contains("seven_day_overage_included") { return .fable }
        return nil
    }

    /// True when the grant offers a reset at `date`: not paused, not used up, started, and not expired.
    func isAvailable(at date: Date) -> Bool {
        guard !self.paused, self.resetsLeft > 0 else { return false }
        if let startsAt = self.startsAt, startsAt > date { return false }
        if let endsAt = self.endsAt, endsAt <= date { return false }
        return true
    }

    /// An absent or null bound is open; a supplied but unreadable bound is malformed, never unbounded.
    private static func decodeBound(
        _ container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys) throws -> Date?
    {
        guard let raw = try container.decodeIfPresent(String.self, forKey: key) else { return nil }
        guard let date = ISO8601DateParser.parse(raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "Unreadable ISO-8601 bound")
        }
        return date
    }
}
