import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension KeyedDecodingContainer {
    func hasNonNilValue(_ key: Key) -> Bool {
        self.contains(key) && (try? self.decodeNil(forKey: key)) == false
    }
}

public struct CodexUsageResponse: Decodable, Sendable {
    public let accountId: String?
    public let planType: PlanType?
    public let rateLimit: RateLimitDetails?
    public let credits: CreditDetails?
    public let individualLimit: SpendControlLimitSnapshot?
    /// Team/enterprise workspaces report the monthly credit pool here instead of at the response root.
    /// Kept separate from `individualLimit` so the established root → `rate_limit` precedence is preserved;
    /// consumers select this only when both of those are absent.
    public let spendControlIndividualLimit: SpendControlLimitSnapshot?
    public let spendControlPresent: Bool
    /// Model-specific limits (e.g. GPT-5.3-Codex-Spark) that sit alongside the primary/weekly windows.
    public let additionalRateLimits: [AdditionalRateLimit]?
    let additionalRateLimitsDecodeFailed: Bool

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case accountIdCamel = "accountId"
        case planType = "plan_type"
        case rateLimit = "rate_limit"
        case credits
        case individualLimit = "individual_limit"
        case individualLimitCamel = "individualLimit"
        case spendControl = "spend_control"
        case spendControlCamel = "spendControl"
        case additionalRateLimits = "additional_rate_limits"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accountId = (try? container.decodeIfPresent(String.self, forKey: .accountId))
            ?? (try? container.decodeIfPresent(String.self, forKey: .accountIdCamel))
        self.planType = try? container.decodeIfPresent(PlanType.self, forKey: .planType)
        self.rateLimit = try? container.decodeIfPresent(RateLimitDetails.self, forKey: .rateLimit)
        self.credits = try? container.decodeIfPresent(CreditDetails.self, forKey: .credits)
        self.individualLimit = (try? container.decodeIfPresent(
            SpendControlLimitSnapshot.self,
            forKey: .individualLimit))
            ?? (try? container.decodeIfPresent(SpendControlLimitSnapshot.self, forKey: .individualLimitCamel))
        self.spendControlIndividualLimit = Self.decodeSpendControlIndividualLimit(container: container)
        self.spendControlPresent = container.contains(.spendControl) || container.contains(.spendControlCamel)
        // Optional and additive: missing/malformed extra limits must never disturb primary/weekly mapping.
        // Decode per element so a single malformed entry cannot discard its valid siblings; a non-array
        // value (or absent field) leaves `additionalRateLimits` nil and primary/weekly mapping untouched.
        let decoded = try? container.decodeIfPresent([LossyAdditionalRateLimit].self, forKey: .additionalRateLimits)
        self.additionalRateLimits = decoded?.compactMap(\.value)
        self.additionalRateLimitsDecodeFailed = decoded?.contains(where: \.decodeFailed)
            ?? container.hasNonNilValue(.additionalRateLimits)
    }

    var dataConfidence: UsageDataConfidence {
        self.rateLimit?.hasWindowDecodeFailure == true || self.additionalRateLimitsDecodeFailed ? .unknown : .exact
    }

    /// Credit-limit source precedence: response root, then `rate_limit`, then `spend_control`.
    public var resolvedIndividualLimit: SpendControlLimitSnapshot? {
        self.individualLimit ?? self.rateLimit?.individualLimit ?? self.spendControlIndividualLimit
    }

    private static func decodeSpendControlIndividualLimit(
        container: KeyedDecodingContainer<CodingKeys>) -> SpendControlLimitSnapshot?
    {
        let details = (try? container.decodeIfPresent(SpendControlDetails.self, forKey: .spendControl))
            ?? (try? container.decodeIfPresent(SpendControlDetails.self, forKey: .spendControlCamel))
        return details?.individualLimit
    }

    /// `spend_control` wrapper from `wham/usage`; only the individual limit is consumed today.
    public struct SpendControlDetails: Decodable, Sendable {
        public let individualLimit: SpendControlLimitSnapshot?

        enum CodingKeys: String, CodingKey {
            case individualLimit = "individual_limit"
            case individualLimitCamel = "individualLimit"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.individualLimit = (try? container.decodeIfPresent(
                SpendControlLimitSnapshot.self,
                forKey: .individualLimit))
                ?? (try? container.decodeIfPresent(SpendControlLimitSnapshot.self, forKey: .individualLimitCamel))
        }
    }

    public enum PlanType: Sendable, Decodable, Equatable {
        case guest
        case free
        case go
        case plus
        case pro
        case freeWorkspace
        case team
        case business
        case education
        case quorum
        case k12
        case enterprise
        case edu
        case unknown(String)

        public var rawValue: String {
            switch self {
            case .guest: "guest"
            case .free: "free"
            case .go: "go"
            case .plus: "plus"
            case .pro: "pro"
            case .freeWorkspace: "free_workspace"
            case .team: "team"
            case .business: "business"
            case .education: "education"
            case .quorum: "quorum"
            case .k12: "k12"
            case .enterprise: "enterprise"
            case .edu: "edu"
            case let .unknown(value): value
            }
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            switch value {
            case "guest": self = .guest
            case "free": self = .free
            case "go": self = .go
            case "plus": self = .plus
            case "pro": self = .pro
            case "free_workspace": self = .freeWorkspace
            case "team": self = .team
            case "business": self = .business
            case "education": self = .education
            case "quorum": self = .quorum
            case "k12": self = .k12
            case "enterprise": self = .enterprise
            case "edu": self = .edu
            default:
                self = .unknown(value)
            }
        }
    }

    public struct RateLimitDetails: Decodable, Sendable {
        public let primaryWindow: WindowSnapshot?
        public let secondaryWindow: WindowSnapshot?
        public let individualLimit: SpendControlLimitSnapshot?
        let hasWindowDecodeFailure: Bool

        enum CodingKeys: String, CodingKey {
            case primaryWindow = "primary_window"
            case secondaryWindow = "secondary_window"
            case individualLimit = "individual_limit"
            case individualLimitCamel = "individualLimit"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.primaryWindow = try? container.decodeIfPresent(WindowSnapshot.self, forKey: .primaryWindow)
            self.secondaryWindow = try? container.decodeIfPresent(WindowSnapshot.self, forKey: .secondaryWindow)
            let primaryFailed = self.primaryWindow == nil && container.hasNonNilValue(.primaryWindow)
            let secondaryFailed = self.secondaryWindow == nil && container.hasNonNilValue(.secondaryWindow)
            self.hasWindowDecodeFailure = primaryFailed || secondaryFailed
            self.individualLimit = (try? container.decodeIfPresent(
                SpendControlLimitSnapshot.self,
                forKey: .individualLimit))
                ?? (try? container.decodeIfPresent(SpendControlLimitSnapshot.self, forKey: .individualLimitCamel))
        }
    }

    public struct WindowSnapshot: Decodable, Sendable {
        public let usedPercent: Int
        public let resetAt: Int
        public let limitWindowSeconds: Int

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case resetAt = "reset_at"
            case limitWindowSeconds = "limit_window_seconds"
        }
    }

    /// One entry of `additional_rate_limits`: a named, model-specific limit (e.g. GPT-5.3-Codex-Spark)
    /// whose windows reuse the same shape as the primary/weekly `RateLimitDetails`.
    public struct AdditionalRateLimit: Decodable, Sendable {
        public let limitName: String?
        public let meteredFeature: String?
        public let rateLimit: RateLimitDetails?
        let hasWindowDecodeFailure: Bool

        enum CodingKeys: String, CodingKey {
            case limitName = "limit_name"
            case meteredFeature = "metered_feature"
            case rateLimit = "rate_limit"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.limitName = try? container.decodeIfPresent(String.self, forKey: .limitName)
            self.meteredFeature = try? container.decodeIfPresent(String.self, forKey: .meteredFeature)
            self.rateLimit = try? container.decodeIfPresent(RateLimitDetails.self, forKey: .rateLimit)
            self.hasWindowDecodeFailure = self.rateLimit?.hasWindowDecodeFailure ?? container.hasNonNilValue(.rateLimit)
        }
    }

    /// Decodes a single `additional_rate_limits` element without ever throwing, so one malformed
    /// entry cannot discard its valid siblings during array decoding.
    private struct LossyAdditionalRateLimit: Decodable {
        let value: AdditionalRateLimit?
        var decodeFailed: Bool {
            self.value?.hasWindowDecodeFailure ?? true
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            self.value = try? container.decode(AdditionalRateLimit.self)
        }
    }

    public struct SpendControlLimitSnapshot: Decodable, Sendable {
        public let limit: Double?
        public let used: Double?
        public let remainingPercent: Double?
        public let resetsAt: Int?

        enum CodingKeys: String, CodingKey {
            case limit
            case used
            case remainingPercent
            case remainingPercentSnake = "remaining_percent"
            case resetsAt
            case resetsAtSnake = "resets_at"
            case resetAtSnake = "reset_at"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.limit = CodexSpendControlNumber.double(container, forKey: .limit)
            self.used = CodexSpendControlNumber.double(container, forKey: .used)
            self.remainingPercent = CodexSpendControlNumber.double(container, forKey: .remainingPercent)
                ?? CodexSpendControlNumber.double(container, forKey: .remainingPercentSnake)
            // `wham/usage` spells this `reset_at` (matching `WindowSnapshot`), other shapes use `resets_at`.
            self.resetsAt = CodexSpendControlNumber.integer(container, forKey: .resetsAt)
                ?? CodexSpendControlNumber.integer(container, forKey: .resetsAtSnake)
                ?? CodexSpendControlNumber.integer(container, forKey: .resetAtSnake)
        }
    }

    public struct CreditDetails: Decodable, Sendable {
        public let hasCredits: Bool
        public let unlimited: Bool
        public let balance: Double?

        enum CodingKeys: String, CodingKey {
            case hasCredits = "has_credits"
            case unlimited
            case balance
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.hasCredits = (try? container.decode(Bool.self, forKey: .hasCredits)) ?? false
            self.unlimited = (try? container.decode(Bool.self, forKey: .unlimited)) ?? false
            if let balance = try? container.decode(Double.self, forKey: .balance) {
                self.balance = balance
            } else if let balance = try? container.decode(String.self, forKey: .balance),
                      let value = Double(balance)
            {
                self.balance = value
            } else {
                self.balance = nil
            }
        }
    }
}

public enum CodexOAuthFetchError: LocalizedError, Sendable, ProviderAuthenticationFailure {
    case unauthorized
    case invalidResponse
    case serverError(Int, String?)
    case networkError(Error)

    static func allowsCredentialFallback(_ error: Error) -> Bool {
        if case .unauthorized = error as? Self { return true }
        switch error as? CodexOAuthCredentialsError {
        case .notFound, .unreadable, .missingTokens: return true
        case .decodeFailed, .readOnlySource, .nativeRefreshRequired, .none: return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Codex OAuth token expired or invalid. Run `codex login` to re-authenticate."
        case .invalidResponse:
            return "Invalid response from Codex usage API."
        case let .serverError(code, message):
            if let message, !message.isEmpty {
                return "Codex API error \(code): \(message)"
            }
            return "Codex API error \(code)."
        case let .networkError(error):
            return "Network error: \(error.localizedDescription)"
        }
    }

    package var isAuthenticationFailure: Bool {
        if case .unauthorized = self { return true }
        return false
    }
}

struct CodexWorkspaceRemainingBalanceResponse: Decodable, Sendable {
    let balance: Double?

    private enum CodingKeys: String, CodingKey {
        case balance
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded: Double? = if let value = try? container.decodeIfPresent(Double.self, forKey: .balance) {
            value
        } else if let value = try? container.decodeIfPresent(String.self, forKey: .balance) {
            Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            nil
        }
        self.balance = decoded.flatMap { $0.isFinite ? max(0, $0) : nil }
    }
}

/// The backend's answer to a reset credit redemption. Only `reset` means usage windows were actually reset;
/// the other codes also arrive with HTTP 200.
public enum CodexRateLimitResetCreditRedemption: String, Decodable, Sendable {
    case reset
    case nothingToReset = "nothing_to_reset"
    case noCredit = "no_credit"
    case alreadyRedeemed = "already_redeemed"
}

/// A redemption was sent, but no readable answer says whether it spent the credit.
public struct CodexResetCreditUnconfirmedError: Error {
    public init() {}
}

public enum CodexOAuthUsageFetcher {
    private static let defaultChatGPTBaseURL = "https://chatgpt.com/backend-api/"
    private static let chatGPTUsagePath = "/wham/usage"
    private static let codexUsagePath = "/api/codex/usage"
    private static let rateLimitResetCreditsPath = "/wham/rate-limit-reset-credits"
    private static let spendControlsMonthlyUsagePathSuffix = "/spend-controls/current-user/monthly-usage"
    private static let workspaceRemainingBalancePathSuffix = "/remaining_balance"

    public static func fetchUsage(
        accessToken: String,
        accountId: String?,
        env: [String: String] = ProcessInfo.processInfo.environment,
        session transport: (any ProviderHTTPTransport)? = nil) async throws -> CodexUsageResponse
    {
        let transport = transport ?? CodexAuthenticatedHTTPTransport.current
        return try await CodexAuthenticatedHTTPTransport.decode(
            request: self.request(
                url: Self.resolveUsageURL(env: env), accessToken: accessToken, accountId: accountId, timeout: 30),
            transport: transport)
    }

    static func fetchWorkspaceRemainingBalance(
        accessToken: String,
        accountId: String,
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 4,
        session transport: (any ProviderHTTPTransport)? = nil) async throws -> CodexWorkspaceRemainingBalanceResponse
    {
        let transport = transport ?? CodexAuthenticatedHTTPTransport.current
        guard let url = self.resolveWorkspaceRemainingBalanceURL(env: env, accountId: accountId) else {
            throw CodexOAuthFetchError.invalidResponse
        }
        return try await CodexAuthenticatedHTTPTransport.decode(
            request: self.request(url: url, accessToken: accessToken, accountId: accountId, timeout: timeout),
            transport: transport)
    }

    public static func fetchSpendControlsMonthlyUsage(
        accessToken: String,
        accountId: String,
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 4,
        session transport: (any ProviderHTTPTransport)? = nil) async throws -> CodexSpendControlsMonthlyUsageResponse
    {
        let transport = transport ?? CodexAuthenticatedHTTPTransport.current
        guard let url = self.resolveSpendControlsMonthlyUsageURL(env: env, accountId: accountId) else {
            throw CodexOAuthFetchError.invalidResponse
        }
        return try await CodexAuthenticatedHTTPTransport.decode(
            request: self.request(url: url, accessToken: accessToken, accountId: accountId, timeout: timeout),
            transport: transport)
    }

    public static func fetchRateLimitResetCredits(
        accessToken: String,
        accountId: String?,
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 4,
        session transport: (any ProviderHTTPTransport)? = nil) async throws
        -> CodexRateLimitResetCreditsSnapshot
    {
        let transport = transport ?? CodexAuthenticatedHTTPTransport.current
        var request = self.request(
            url: Self.resolveRateLimitResetCreditsURL(env: env),
            accessToken: accessToken,
            accountId: accountId,
            timeout: timeout)
        request.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        request.setValue("Codex Desktop", forHTTPHeaderField: "originator")

        let data = try await CodexAuthenticatedHTTPTransport.perform(request: request, transport: transport)
        guard let snapshot = try? self.decodeRateLimitResetCredits(data) else {
            throw CodexOAuthFetchError.invalidResponse
        }
        return snapshot
    }

    /// Redeems the soonest-expiring available reset credit whose expiry falls within `leadTime` of `now`.
    /// Without a `leadTime`, any available credit qualifies; that is for a reset the user asked for.
    /// `creditID` is a `CodexRateLimitResetCredit.id`. When given, only that credit qualifies: it may have been used
    /// meanwhile, or the login may now be another account's, whose credits have other IDs.
    ///
    /// Opt-in only (Settings → Notifications → auto-apply). The credit list is fetched fresh here so raw provider
    /// credit IDs (redemption handles) stay inside this call and never enter a `UsageSnapshot`.
    /// Connection failures are repeated after `connectionRetryDelays`; every backend answer is final.
    /// `isAllowed` is asked before each attempt to send, so turning auto-apply off stops one that has not gone out.
    /// Throws `CodexResetCreditUnconfirmedError` when the credit may have been spent, any other error when it was not.
    /// Returns the backend's outcome, or nil when no credit is inside the window and nothing was sent.
    public static func redeemExpiringRateLimitResetCredit(
        accessToken: String,
        accountId: String?,
        leadTime: TimeInterval?,
        creditID: String? = nil,
        isAllowed: @Sendable () async -> Bool = { true },
        connectionRetryDelays: [Duration] = [],
        now: Date = Date(),
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 15,
        session transport: (any ProviderHTTPTransport)? = nil) async throws -> CodexRateLimitResetCreditRedemption?
    {
        let transport = transport ?? CodexAuthenticatedHTTPTransport.current
        let listURL = Self.resolveRateLimitResetCreditsURL(env: env)
        var listRequest = self.request(url: listURL, accessToken: accessToken, accountId: accountId, timeout: timeout)
        listRequest.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        listRequest.setValue("Codex Desktop", forHTTPHeaderField: "originator")
        let (data, _) = try await Self.performRetryingConnection(
            request: listRequest,
            transport: transport,
            delays: connectionRetryDelays)
        let payload: RateLimitResetCreditsResponse
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom(Self.decodeISO8601Date)
            payload = try decoder.decode(RateLimitResetCreditsResponse.self, from: data)
        } catch {
            throw CodexOAuthFetchError.invalidResponse
        }
        guard let target = Self.autoRedeemCandidate(
            in: payload.credits, creditID: creditID, leadTime: leadTime, now: now), await isAllowed()
        else { return nil }

        try Task.checkCancellation()
        var redeemRequest = self.request(
            url: listURL.appendingPathComponent("consume", isDirectory: false),
            accessToken: accessToken,
            accountId: accountId,
            timeout: timeout)
        redeemRequest.httpMethod = "POST"
        redeemRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        redeemRequest.setValue("codex-1", forHTTPHeaderField: "OpenAI-Beta")
        redeemRequest.setValue("Codex Desktop", forHTTPHeaderField: "originator")
        // Same contract as the Codex CLI: the request ID is an idempotency key, the credit ID pins the target.
        redeemRequest.httpBody = try JSONEncoder().encode(ConsumeRateLimitResetCreditRequest(
            redeemRequestID: UUID().uuidString.lowercased(),
            creditID: target.id))
        // Retries resend this exact request, so a credit can only be used once.
        let responseData: Data
        let attempts: Int
        do {
            (responseData, attempts) = try await Self.performRetryingConnection(
                request: redeemRequest,
                transport: transport,
                delays: connectionRetryDelays,
                isAllowed: isAllowed)
        } catch {
            throw Self.leavesRedemptionOpen(error) ? CodexResetCreditUnconfirmedError() : error
        }
        guard let response = try? JSONDecoder().decode(ConsumeRateLimitResetCreditResponse.self, from: responseData)
        else { throw CodexResetCreditUnconfirmedError() }
        // An earlier attempt reached the backend and only its answer was lost.
        if attempts > 1, response.code == .alreadyRedeemed { return .reset }
        return response.code
    }

    /// A request that was turned down spent nothing. Without an answer, or after a server failure, nobody knows.
    private static func leavesRedemptionOpen(_ error: any Error) -> Bool {
        switch error as? CodexOAuthFetchError {
        case .unauthorized: false
        case let .serverError(code, _): !(400..<500).contains(code) || code == 408 || code == 429
        default: true
        }
    }

    private static func performRetryingConnection(
        request: URLRequest,
        transport: any ProviderHTTPTransport,
        delays: [Duration],
        isAllowed: @Sendable () async -> Bool = { true }) async throws -> (data: Data, attempts: Int)
    {
        var lostAnswer: CodexOAuthFetchError?
        for attempt in 1...(delays.count + 1) {
            do {
                let data = try await CodexAuthenticatedHTTPTransport.perform(request: request, transport: transport)
                return (data, attempt)
            } catch let error as CodexOAuthFetchError {
                // A later rejection does not settle whether an earlier attempt arrived, so the lost answer wins.
                guard case .networkError = error else { throw lostAnswer ?? error }
                lostAnswer = error
                guard attempt <= delays.count else { throw error }
                try await Task.sleep(for: delays[attempt - 1])
                guard await isAllowed() else { throw error }
            }
        }
        throw lostAnswer ?? .invalidResponse
    }

    private static func autoRedeemCandidate(
        in credits: [RateLimitResetCreditResponse],
        creditID: String?,
        leadTime: TimeInterval?,
        now: Date) -> RateLimitResetCreditResponse?
    {
        credits
            .filter { credit in
                guard credit.status == .available else { return false }
                if let creditID, CodexRateLimitResetCredit.stableID(forProviderID: credit.id) != creditID {
                    return false
                }
                guard let leadTime else { return credit.expiresAt.map { $0 > now } ?? true }
                guard let expiresAt = credit.expiresAt else { return false }
                return expiresAt > now && expiresAt.timeIntervalSince(now) <= leadTime
            }
            .min { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
    }

    static func request(
        url: URL,
        accessToken: String,
        accountId: String?,
        timeout: TimeInterval,
        userAgent: String = "CodexBar") -> URLRequest
    {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        return request
    }

    static func resolveUsageURL(env: [String: String] = [:], configContents: String? = nil) -> URL {
        let baseURL = self.resolveChatGPTBaseURL(env: env, configContents: configContents)
        let normalized = self.normalizeChatGPTBaseURL(baseURL)
        let path = normalized.contains("/backend-api") ? Self.chatGPTUsagePath : Self.codexUsagePath
        let full = normalized + path
        return URL(string: full) ?? URL(string: Self.defaultChatGPTBaseURL + Self.chatGPTUsagePath)!
    }

    static func resolveRateLimitResetCreditsURL(env: [String: String] = [:], configContents: String? = nil) -> URL {
        let baseURL = self.resolveChatGPTBaseURL(env: env, configContents: configContents)
        let normalized = self.normalizeChatGPTBaseURL(baseURL)
        let full = normalized + Self.rateLimitResetCreditsPath
        return URL(string: full) ?? URL(string: Self.defaultChatGPTBaseURL + Self.rateLimitResetCreditsPath)!
    }

    static func resolveWorkspaceRemainingBalanceURL(
        env: [String: String] = [:],
        configContents: String? = nil,
        accountId: String) -> URL?
    {
        self.resolveAccountURL(
            env: env,
            configContents: configContents,
            accountId: accountId,
            suffix: self.workspaceRemainingBalancePathSuffix)
    }

    static func resolveSpendControlsMonthlyUsageURL(
        env: [String: String] = [:],
        configContents: String? = nil,
        accountId: String) -> URL?
    {
        self.resolveAccountURL(
            env: env,
            configContents: configContents,
            accountId: accountId,
            suffix: self.spendControlsMonthlyUsagePathSuffix)
    }

    private static func resolveAccountURL(
        env: [String: String], configContents: String?, accountId: String, suffix: String) -> URL?
    {
        let normalized = self.normalizeChatGPTBaseURL(self.resolveChatGPTBaseURL(
            env: env,
            configContents: configContents))
        guard normalized.contains("/backend-api") else { return nil }
        var allowedCharacters = CharacterSet.urlPathAllowed
        allowedCharacters.subtract(CharacterSet(charactersIn: "/?#%"))
        guard let encodedAccountId = accountId.addingPercentEncoding(withAllowedCharacters: allowedCharacters),
              !encodedAccountId.isEmpty else { return nil }
        return URL(string: normalized + "/accounts/\(encodedAccountId)" + suffix)
    }

    private static func resolveChatGPTBaseURL(env: [String: String], configContents: String?) -> String {
        if let configContents, let parsed = self.parseChatGPTBaseURL(from: configContents) {
            return parsed
        }
        if let contents = self.loadConfigContents(env: env),
           let parsed = self.parseChatGPTBaseURL(from: contents)
        {
            return parsed
        }
        return Self.defaultChatGPTBaseURL
    }

    private static func normalizeChatGPTBaseURL(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            trimmed = Self.defaultChatGPTBaseURL
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.hasPrefix("https://chatgpt.com") || trimmed.hasPrefix("https://chat.openai.com"),
           !trimmed.contains("/backend-api")
        {
            trimmed += "/backend-api"
        }
        return trimmed
    }

    private static func parseChatGPTBaseURL(from contents: String) -> String? {
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            let trimmed = line?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard key == "chatgpt_base_url" else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            } else if value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast())
            }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func loadConfigContents(env: [String: String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let codexHome = env["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = (codexHome?.isEmpty == false) ? URL(fileURLWithPath: codexHome!) : home
            .appendingPathComponent(".codex")
        let url = root.appendingPathComponent("config.toml")
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private struct RateLimitResetCreditsResponse: Decodable {
        let credits: [RateLimitResetCreditResponse]
        let availableCount: Int

        private enum CodingKeys: String, CodingKey {
            case credits
            case availableCount = "available_count"
        }
    }

    private struct RateLimitResetCreditResponse: Decodable {
        let id: String
        let resetType: String
        let status: CodexRateLimitResetCreditStatus
        let grantedAt: Date
        let expiresAt: Date?
        let redeemStartedAt: Date?
        let redeemedAt: Date?
        let title: String?
        let description: String?

        private enum CodingKeys: String, CodingKey {
            case id
            case resetType = "reset_type"
            case status
            case grantedAt = "granted_at"
            case expiresAt = "expires_at"
            case redeemStartedAt = "redeem_started_at"
            case redeemedAt = "redeemed_at"
            case title
            case description
        }

        var model: CodexRateLimitResetCredit {
            CodexRateLimitResetCredit(
                id: self.id,
                resetType: self.resetType,
                status: self.status,
                grantedAt: self.grantedAt,
                expiresAt: self.expiresAt,
                redeemStartedAt: self.redeemStartedAt,
                redeemedAt: self.redeemedAt,
                title: self.title,
                description: self.description)
        }
    }

    private struct ConsumeRateLimitResetCreditRequest: Encodable {
        let redeemRequestID: String
        let creditID: String

        private enum CodingKeys: String, CodingKey {
            case redeemRequestID = "redeem_request_id"
            case creditID = "credit_id"
        }
    }

    private struct ConsumeRateLimitResetCreditResponse: Decodable {
        let code: CodexRateLimitResetCreditRedemption
    }

    static func decodeRateLimitResetCredits(
        _ data: Data, now: Date? = nil) throws -> CodexRateLimitResetCreditsSnapshot
    {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(Self.decodeISO8601Date)
        let payload = try decoder.decode(RateLimitResetCreditsResponse.self, from: data)
        guard payload.availableCount >= 0 else { throw CodexOAuthFetchError.invalidResponse }
        return CodexRateLimitResetCreditsSnapshot(
            credits: payload.credits.map(\.model),
            availableCount: payload.availableCount,
            updatedAt: now ?? Date())
    }

    private static func decodeISO8601Date(from decoder: Decoder) throws -> Date {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let date = ISO8601DateParser.parse(raw) {
            return date
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Invalid ISO-8601 date: \(raw)")
    }
}

#if DEBUG
extension CodexOAuthUsageFetcher {
    static func _decodeUsageResponseForTesting(_ data: Data) throws -> CodexUsageResponse {
        try JSONDecoder().decode(CodexUsageResponse.self, from: data)
    }
}
#endif
