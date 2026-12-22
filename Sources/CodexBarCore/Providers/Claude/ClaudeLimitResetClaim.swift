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

    @TaskLocal static var current: ClaudeLimitResetClaim?

    private enum Target {
        case expiry(Date)
        /// Any available reset of this kind, chosen by the user.
        case kind(ClaudeLimitResetKind?)
    }

    private let target: Target
    private let source: Source
    private let now: @Sendable () -> Date
    private let requestID = UUID().uuidString.lowercased()
    private var resetsLeftBeforeClaim: Int?
    /// The grant a claim was sent for, so a later pass never switches to another one.
    private var claimedGrantID: String?
    private var outcome: ClaudeLimitResetClaimOutcome?

    public init(expiry: Date, source: Source, now: @escaping @Sendable () -> Date = { Date() }) {
        self.target = .expiry(expiry)
        self.source = source
        self.now = now
    }

    public init(kind: ClaudeLimitResetKind?, source: Source, now: @escaping @Sendable () -> Date = { Date() }) {
        self.target = .kind(kind)
        self.source = source
        self.now = now
    }

    /// Runs one fetch that may spend the reset. Nil when the fetch never reported the expected reset.
    public func pass(_ fetch: @Sendable () async -> Void) async -> ClaudeLimitResetClaimOutcome? {
        self.outcome = nil
        await Self.$current.withValue(self) { await fetch() }
        return self.outcome
    }

    /// Called by the fetchers with the inventory they just read. A source other than the one that scheduled the
    /// claim may belong to a different account, so it is ignored.
    func claim(
        from status: ClaudeLimitResetStatusResponse?,
        source: Source,
        send: @Sendable (Data) async throws -> Reply) async
    {
        let now = self.now()
        guard source == self.source, self.outcome == nil, let status, status.eligible else { return }
        if case let .expiry(expiry) = self.target, now >= expiry { return }
        if self.nextGrantIsAnotherKind(in: status, now: now) {
            self.outcome = .refused
            return
        }
        let grant = self.grant(in: status, now: now)
        if let resetsLeftBeforeClaim, (grant?.resetsLeft ?? 0) < resetsLeftBeforeClaim {
            self.outcome = .reset
            return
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
        let isRetry = self.resetsLeftBeforeClaim != nil
        self.resetsLeftBeforeClaim = grant.resetsLeft
        self.claimedGrantID = id
        guard let reply = try? await send(body) else { return }
        self.outcome = Self.outcome(of: reply, isRetry: isRetry)
    }

    /// Claude names the one reset it accepts next. When that is not the kind the user chose, nothing may be sent: a
    /// server that ignored `grant_id` would spend the wrong one.
    private func nextGrantIsAnotherKind(in status: ClaudeLimitResetStatusResponse, now: Date) -> Bool {
        guard case let .kind(kind) = self.target, self.claimedGrantID == nil, let nextID = status.nextGrantID,
              let next = status.grants.first(where: { $0.id == nextID })
        else { return false }
        return next.isAvailable(at: now) && next.kind != kind
    }

    /// Several grants can share an expiry. Claude only accepts the one it names as next, so that one wins.
    private func grant(in status: ClaudeLimitResetStatusResponse, now: Date) -> ClaudeLimitResetGrantResponse? {
        if let claimedGrantID { return status.grants.first { $0.id == claimedGrantID } }
        // Whole-second tolerance: fractional ISO-8601 bounds do not survive every parser unchanged.
        let candidates = status.grants.filter { grant in
            guard grant.isAvailable(at: now) else { return false }
            return switch self.target {
            case let .expiry(expiry): grant.endsAt.map { abs($0.timeIntervalSince(expiry)) < 1 } ?? false
            case let .kind(kind): grant.kind == kind
            }
        }
        return candidates.first { $0.id != nil && $0.id == status.nextGrantID }
            ?? candidates.min { ($0.endsAt ?? .distantFuture) < ($1.endsAt ?? .distantFuture) }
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
