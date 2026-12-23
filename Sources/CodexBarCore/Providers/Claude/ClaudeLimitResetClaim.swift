import Foundation

public enum ClaudeLimitResetClaimOutcome: Sendable, Equatable {
    case reset
    /// Claude only accepts this reset while a usage limit is reached. Nothing was spent.
    case needsLimit
    /// Claude turned the claim down for another reason. Nothing was spent.
    case refused
    /// No readable answer. The next pass compares the inventory before it sends anything again.
    case unconfirmed
}

/// Spends one saved Claude reset as part of an ordinary usage fetch, so the claim always uses the credential and
/// organization that reported the reset. Bind it with `withCurrent` around a fetch; every bound fetch is one pass.
///
/// Contract: `POST /api/organizations/{org}/reset_rate_limits`, answered with `{"result": "reset" | ...}`. Path,
/// headers, `program` and `result` were observed from Claude Code 2.1.346 for its sibling `juniper_tide` program.
/// `grant_id` and `request_id` are inferred from that client's strings and have not been confirmed for `cedar_ember`.
public actor ClaudeLimitResetClaim {
    public enum Source: String, Sendable {
        case oauth
        case web
    }

    struct Reply {
        let statusCode: Int
        let data: Data
    }

    /// Thrown by a sender that stopped before its request went out, so nothing can have been spent.
    struct NotSentError: Error {}

    @TaskLocal static var current: ClaudeLimitResetClaim?

    private enum Target {
        case expiry(Date)
        /// The reset the user confirmed: its kind and when it expires, if it does.
        case confirmed(ClaudeLimitResetKind?, expiry: Date?)
    }

    private let target: Target
    private let source: Source
    private let owner: ClaudeResetCreditOwner?
    private let isAllowed: @Sendable () async -> Bool
    private let now: @Sendable () -> Date
    private let requestID = UUID().uuidString.lowercased()
    private var resetsLeftBeforeClaim: Int?
    /// The grant a claim was sent for, so a later pass never switches to another one.
    private var claimedGrantID: String?
    private var outcome: ClaudeLimitResetClaimOutcome?

    /// `isAllowed` is asked right before anything is sent, e.g. whether the setting is still on.
    public init(
        expiry: Date,
        source: Source,
        owner: ClaudeResetCreditOwner? = nil,
        isAllowed: @escaping @Sendable () async -> Bool = { true },
        now: @escaping @Sendable () -> Date = { Date() })
    {
        self.target = .expiry(expiry)
        self.source = source
        self.owner = owner
        self.isAllowed = isAllowed
        self.now = now
    }

    public init(
        kind: ClaudeLimitResetKind?,
        expiry: Date?,
        source: Source,
        owner: ClaudeResetCreditOwner? = nil,
        now: @escaping @Sendable () -> Date = { Date() })
    {
        self.target = .confirmed(kind, expiry: expiry)
        self.source = source
        self.owner = owner
        self.isAllowed = { true }
        self.now = now
    }

    /// Runs one fetch that may spend the reset. Nil when the fetch never reported the expected reset.
    public func pass(_ fetch: @Sendable () async -> Void) async -> ClaudeLimitResetClaimOutcome? {
        self.outcome = nil
        await Self.$current.withValue(self) { await fetch() }
        return self.outcome
    }

    /// Called by the fetchers with the inventory they just read. Another source or owner than the one that scheduled
    /// the claim may be a different account, so it is ignored.
    func claim(
        from status: ClaudeLimitResetStatusResponse?,
        source: Source,
        owner: ClaudeResetCreditOwner? = nil,
        send: @Sendable (Data) async throws -> Reply) async
    {
        let now = self.now()
        guard source == self.source, owner == self.owner, self.outcome == nil, let status,
              status.eligible else { return }
        if case let .expiry(expiry) = self.target, now >= expiry { return }
        if self.nextGrantIsAnother(in: status, now: now) {
            self.outcome = .refused
            return
        }
        let grant = self.grant(in: status, now: now)
        if let resetsLeftBeforeClaim {
            guard let grant else {
                // No longer listed: used, or just not readable this time.
                self.outcome = .unconfirmed
                return
            }
            if grant.resetsLeft < resetsLeftBeforeClaim {
                self.outcome = .reset
                return
            }
        }
        guard let grant, grant.isAvailable(at: now) else { return }
        guard grant.usableNow != false else {
            self.outcome = .needsLimit
            return
        }
        guard let id = grant.id, !id.isEmpty, let body = try? JSONSerialization.data(withJSONObject: [
            "program": "cedar_ember",
            "grant_id": id,
            "request_id": self.requestID,
        ]) else {
            self.outcome = .refused
            return
        }
        // Set before suspending, so nothing else in this fetch can send a second claim.
        self.outcome = .unconfirmed
        guard await self.isAllowed() else {
            self.outcome = nil
            return
        }
        let isRetry = self.resetsLeftBeforeClaim != nil
        do {
            let reply = try await send(body)
            self.outcome = Self.outcome(of: reply, isRetry: isRetry)
        } catch is NotSentError {
            self.outcome = nil
            return
        } catch {
            // The request may have arrived even though its answer did not.
        }
        self.resetsLeftBeforeClaim = grant.resetsLeft
        self.claimedGrantID = id
    }

    /// Claude names the one reset it accepts next. When that is not the one the user confirmed, nothing may be sent: a
    /// server that ignored `grant_id` would spend the wrong one.
    private func nextGrantIsAnother(in status: ClaudeLimitResetStatusResponse, now: Date) -> Bool {
        guard case let .confirmed(kind, expiry) = self.target, self.claimedGrantID == nil,
              let nextID = status.nextGrantID,
              let next = status.grants.first(where: { $0.id == nextID })
        else { return false }
        return next.isAvailable(at: now) && !(next.kind == kind && Self.isSame(next.endsAt, expiry))
    }

    /// Several grants can share an expiry. Claude only accepts the one it names as next, so that one wins.
    private func grant(in status: ClaudeLimitResetStatusResponse, now: Date) -> ClaudeLimitResetGrantResponse? {
        if let claimedGrantID { return status.grants.first { $0.id == claimedGrantID } }
        let candidates = status.grants.filter { grant in
            guard grant.isAvailable(at: now) else { return false }
            return switch self.target {
            case let .expiry(expiry): Self.isSame(grant.endsAt, expiry)
            case let .confirmed(kind, expiry): grant.kind == kind && Self.isSame(grant.endsAt, expiry)
            }
        }
        return candidates.first { $0.id != nil && $0.id == status.nextGrantID }
            ?? candidates.min { ($0.endsAt ?? .distantFuture) < ($1.endsAt ?? .distantFuture) }
    }

    /// Whole-second tolerance: fractional ISO-8601 bounds do not survive every parser unchanged.
    private static func isSame(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return abs(lhs.timeIntervalSince(rhs)) < 1
    }

    static func outcome(of reply: Reply, isRetry: Bool) -> ClaudeLimitResetClaimOutcome {
        let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any]
        switch (reply.statusCode, json?["result"] as? String) {
        case (200, "reset"): return .reset
        case (200, "not_limited"): return .needsLimit
        // An earlier attempt of this same claim may be what used it; the next inventory read settles that.
        case (200, "already_used"): return isRetry ? .unconfirmed : .refused
        case (200, "ineligible"), (200, "cooldown"), (200, "not_next_grant"), (200, "unknown_grant"),
             (200, "grant_id_required"): return .refused
        case (408, _), (429, _): return .unconfirmed
        case (400..<500, _): return .refused
        default: return .unconfirmed
        }
    }
}
