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
    struct NotSentError: Error {
        let reason: String
    }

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
    /// Every step is logged as a warning, because macOS does not keep quieter lines. Grant and organization
    /// identifiers never go in.
    private let log: CodexBarLogger
    private var sawInventory = false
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
        now: @escaping @Sendable () -> Date = { Date() },
        log: CodexBarLogger = CodexBarLog.logger(LogCategories.resetCredits))
    {
        self.target = .expiry(expiry)
        self.source = source
        self.owner = owner
        self.isAllowed = isAllowed
        self.now = now
        self.log = log
    }

    public init(
        kind: ClaudeLimitResetKind?,
        expiry: Date?,
        source: Source,
        owner: ClaudeResetCreditOwner? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        log: CodexBarLogger = CodexBarLog.logger(LogCategories.resetCredits))
    {
        self.target = .confirmed(kind, expiry: expiry)
        self.source = source
        self.owner = owner
        self.isAllowed = { true }
        self.now = now
        self.log = log
    }

    /// Runs one fetch that may spend the reset. Nil when the fetch never reported the expected reset.
    public func pass(_ fetch: @Sendable () async -> Void) async -> ClaudeLimitResetClaimOutcome? {
        self.outcome = nil
        self.sawInventory = false
        await Self.$current.withValue(self) { await fetch() }
        self.log.warning("Claude reset pass finished", metadata: [
            "outcome": self.outcome.map { "\($0)" } ?? "none",
            "inventoryRead": "\(self.sawInventory)",
        ])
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
        self.sawInventory = true
        self.logInventory(status, now: now)
        guard source == self.source else {
            return self.logStop("other source", ["expected": self.source.rawValue, "actual": source.rawValue])
        }
        guard owner == self.owner else {
            return self.logStop("other owner", [
                "expectedStable": self.owner.map { "\($0.isStable)" } ?? "none",
                "actualStable": owner.map { "\($0.isStable)" } ?? "none",
            ])
        }
        guard self.outcome == nil else { return self.logStop("already handled in this pass") }
        guard let status else { return self.logStop("no reset block in the usage response") }
        guard status.eligible else { return self.logStop("not eligible") }
        if case let .expiry(expiry) = self.target, now >= expiry { return self.logStop("expired") }
        if self.nextGrantIsAnother(in: status, now: now) {
            self.logStop("Claude names another reset as next")
            self.outcome = .refused
            return
        }
        let grant = self.grant(in: status, now: now)
        if let resetsLeftBeforeClaim {
            guard let grant else {
                // No longer listed: used, or just not readable this time.
                self.logStop("claimed reset is no longer listed")
                self.outcome = .unconfirmed
                return
            }
            if grant.resetsLeft < resetsLeftBeforeClaim {
                self.logStop("an earlier claim used it")
                self.outcome = .reset
                return
            }
        }
        guard let grant, grant.isAvailable(at: now) else { return self.logStop("no matching reset") }
        guard grant.usableNow != false else {
            self.logStop("usable_now is false")
            self.outcome = .needsLimit
            return
        }
        guard let id = grant.id, !id.isEmpty, let body = try? JSONSerialization.data(withJSONObject: [
            "program": "cedar_ember",
            "grant_id": id,
            "request_id": self.requestID,
        ]) else {
            self.logStop("reset has no id")
            self.outcome = .refused
            return
        }
        // Set before suspending, so nothing else in this fetch can send a second claim.
        self.outcome = .unconfirmed
        guard await self.isAllowed() else {
            self.logStop("no longer allowed")
            self.outcome = nil
            return
        }
        let isRetry = self.resetsLeftBeforeClaim != nil
        do {
            let reply = try await send(body)
            let outcome = Self.outcome(of: reply, isRetry: isRetry)
            self.outcome = outcome
            self.log.warning(
                "Claude reset claim answered",
                metadata: Self.describe(reply, hiding: id)
                    .merging(["outcome": "\(outcome)", "retry": "\(isRetry)"]) { first, _ in first })
        } catch let error as NotSentError {
            self.logStop(error.reason)
            self.outcome = nil
            return
        } catch {
            // The request may have arrived even though its answer did not.
            let error = error as NSError
            self.log.warning("Claude reset claim got no answer", metadata: [
                "error": "\(error.domain) \(error.code)",
                "retry": "\(isRetry)",
            ])
        }
        self.resetsLeftBeforeClaim = grant.resetsLeft
        self.claimedGrantID = id
    }

    private func logStop(_ reason: String, _ details: [String: String] = [:]) {
        self.log.warning(
            "Claude reset claim stopped",
            metadata: details.merging(["reason": reason]) { _, new in new })
    }

    private func logInventory(_ status: ClaudeLimitResetStatusResponse?, now: Date) {
        let target = switch self.target {
        case let .expiry(expiry): "any kind, expires \(Self.text(expiry))"
        case let .confirmed(kind, expiry): "\(Self.text(kind)), expires \(Self.text(expiry))"
        }
        var metadata = ["target": target]
        if let status {
            metadata["eligible"] = "\(status.eligible)"
            metadata["gates"] = Self.text(status.gates)
            metadata["namesNext"] = "\(status.nextGrantID != nil)"
            metadata["grants"] = status.grants.map { grant in
                let isNext = grant.id != nil && grant.id == status.nextGrantID
                return "[\(Self.text(grant.kind)), expires \(Self.text(grant.endsAt)), left \(grant.resetsLeft), "
                    + "available \(grant.isAvailable(at: now)), paused \(grant.paused), "
                    + "usableNow \(grant.usableNow.map { "\($0)" } ?? "none"), next \(isNext), "
                    + "hasID \(grant.id?.isEmpty == false), gates \(Self.text(grant.gates))]"
            }.joined(separator: " ")
        }
        self.log.warning("Claude reset inventory read", metadata: metadata)
    }

    private static func text(_ kind: ClaudeLimitResetKind?) -> String {
        kind.map { "\($0)" } ?? "unknown kind"
    }

    private static func text(_ date: Date?) -> String {
        date.map { $0.ISO8601Format() } ?? "never"
    }

    private static func text(_ gates: [String: String]) -> String {
        gates.isEmpty ? "none" : gates.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    /// The parts of an answer that explain it. An error text can quote the request, so identifiers are taken out.
    static func describe(_ reply: Reply, hiding grantID: String) -> [String: String] {
        let json = try? JSONSerialization.jsonObject(with: reply.data) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        func clean(_ text: String) -> String {
            String(text.replacingOccurrences(of: grantID, with: "<id>")
                .replacingOccurrences(
                    of: "[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}",
                    with: "<id>",
                    options: .regularExpression)
                .prefix(200))
        }
        var result = [
            "status": "\(reply.statusCode)",
            "keys": json.map { $0.keys.sorted().joined(separator: ",") } ?? "not JSON",
        ]
        result["result"] = (json?["result"] as? String).map(clean)
        result["errorType"] = (error?["type"] as? String).map(clean)
        result["errorMessage"] = ((error?["message"] ?? json?["message"]) as? String).map(clean)
        return result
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
