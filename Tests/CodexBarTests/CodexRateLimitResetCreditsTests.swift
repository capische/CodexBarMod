import Foundation
import Testing
@testable import CodexBarCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct CodexRateLimitResetCreditsTests {
    @Test
    func `resolves URL from chat GPT config`() {
        let config = "chatgpt_base_url = \"https://chatgpt.com/backend-api/\"\n"
        let url = CodexOAuthUsageFetcher.resolveRateLimitResetCreditsURL(configContents: config)
        #expect(url.absoluteString == "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")
    }

    @Test
    func `request scopes auth and account with bounded timeout`() async throws {
        let transport = ProviderHTTPTransportStub { request in
            #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")
            #expect(request.httpMethod == "GET")
            #expect(request.timeoutInterval == 4)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-ID") == "account-123")
            #expect(request.value(forHTTPHeaderField: "OpenAI-Beta") == "codex-1")
            #expect(request.value(forHTTPHeaderField: "originator") == "Codex Desktop")
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil))
            return (Data(#"{"credits":[],"available_count":0}"#.utf8), response)
        }

        let snapshot = try await CodexAuthenticatedHTTPTransport.$overrideForTesting.withValue(transport) {
            try await CodexOAuthUsageFetcher.fetchRateLimitResetCredits(
                accessToken: "test-token",
                accountId: "account-123",
                env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-request-test"])
        }

        #expect(snapshot.availableCount == 0)
        #expect(await transport.requests().count == 1)
    }

    @Test
    func `rejects negative available count`() async throws {
        let transport = ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil))
            return (Data(#"{"credits":[],"available_count":-1}"#.utf8), response)
        }

        do {
            _ = try await CodexOAuthUsageFetcher.fetchRateLimitResetCredits(
                accessToken: "test-token",
                accountId: nil,
                env: ["CODEX_HOME": "/tmp/codexbar-negative-reset-credit-test"],
                session: transport)
            Issue.record("Expected invalid response")
        } catch CodexOAuthFetchError.invalidResponse {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test
    func `decodes credits and skips stale available expiry`() throws {
        let json = """
        {
          "credits": [
            {
              "id": "RateLimitResetCredit_expired_available",
              "reset_type": "codex_rate_limits",
              "status": "available",
              "granted_at": "2026-05-18T00:39:53Z",
              "expires_at": "2026-06-17T00:39:53Z"
            },
            {
              "id": "RateLimitResetCredit_later",
              "reset_type": "codex_rate_limits",
              "status": "available",
              "granted_at": "2026-06-18T00:39:53.731630Z",
              "expires_at": "2026-07-18T00:39:53.731630Z",
              "redeem_started_at": null,
              "redeemed_at": null,
              "profile_image_url": "https://example.com/codex.png",
              "profile_user_id": "Codex Team",
              "title": "One free rate limit reset",
              "description": "Thanks for using Codex!"
            },
            {
              "id": "RateLimitResetCredit_earlier",
              "reset_type": "codex_rate_limits",
              "status": "available",
              "granted_at": "2026-06-12T04:03:43.263391Z",
              "expires_at": "2026-07-12T04:03:43.263391Z",
              "redeem_started_at": null,
              "redeemed_at": null,
              "title": "One free rate limit reset",
              "description": "Thanks for using Codex!"
            },
            {
              "id": "RateLimitResetCredit_future_status",
              "reset_type": "codex_rate_limits",
              "status": "future_status",
              "granted_at": "2026-06-12T04:03:43Z",
              "expires_at": "2026-07-10T04:03:43Z",
              "redeem_started_at": null,
              "redeemed_at": null,
              "title": "One free rate limit reset",
              "description": "Thanks for using Codex!"
            }
          ],
          "available_count": 2
        }
        """

        let now = try #require(ISO8601DateFormatter().date(from: "2026-07-01T00:00:00Z"))
        let snapshot = try CodexOAuthUsageFetcher.decodeRateLimitResetCredits(
            Data(json.utf8),
            now: now)

        #expect(snapshot.availableCount == 2)
        #expect(snapshot.credits.count == 4)
        #expect(snapshot.credits[0].resetType == "codex_rate_limits")
        #expect(snapshot.credits[3].status == .unknown("future_status"))
        #expect(snapshot.availableInventory(at: snapshot.updatedAt).nextExpiringCredit?.id == CodexRateLimitResetCredit
            .stableID(
                forProviderID: "RateLimitResetCredit_earlier"))
        #expect(snapshot.credits.allSatisfy { !$0.id.contains("RateLimitResetCredit_") })

        let usage = UsageSnapshot(
            primary: nil,
            secondary: nil,
            codexResetCredits: snapshot,
            updatedAt: now)
        let encoded = try JSONEncoder().encode(usage)
        let encodedText = try #require(String(data: encoded, encoding: .utf8))
        #expect(!encodedText.contains("RateLimitResetCredit_earlier"))
        #expect(!String(reflecting: usage).contains("RateLimitResetCredit_earlier"))

        let roundTripped = try JSONDecoder().decode(UsageSnapshot.self, from: encoded)
        #expect(roundTripped.codexResetCredits?.credits.map(\.id) == snapshot.credits.map(\.id))
    }

    @Test
    func `available inventory keeps no-expiry credits and sorts deterministically`() {
        let now = Date(timeIntervalSince1970: 1_788_134_400)
        let tiedExpiry = now.addingTimeInterval(3600)
        let snapshot = CodexRateLimitResetCreditsSnapshot(
            credits: [
                Self.credit(id: "nil-b", status: .available, expiresAt: nil),
                Self.credit(id: "expired", status: .available, expiresAt: now),
                Self.credit(id: "finite-b", status: .available, expiresAt: tiedExpiry),
                Self.credit(id: "redeemed", status: .redeemed, expiresAt: now.addingTimeInterval(7200)),
                Self.credit(id: "nil-a", status: .available, expiresAt: nil),
                Self.credit(id: "finite-a", status: .available, expiresAt: tiedExpiry),
            ],
            availableCount: 99,
            updatedAt: now)

        let inventory = snapshot.availableInventory(at: now)

        #expect(inventory.count == 4)
        let expectedFiniteIDs = ["finite-a", "finite-b"]
            .map(CodexRateLimitResetCredit.stableID(forProviderID:))
            .sorted()
        let expectedNoExpiryIDs = ["nil-a", "nil-b"]
            .map(CodexRateLimitResetCredit.stableID(forProviderID:))
            .sorted()
        #expect(inventory.credits.map(\.id) == expectedFiniteIDs + expectedNoExpiryIDs)
        #expect(inventory.nextExpiringCredit?.id == expectedFiniteIDs.first)
    }

    @Test
    func `provider IDs always hash even when shaped like persisted stable IDs`() throws {
        let canonicalLookingRawID = "codex-reset-credit-v1-" + String(repeating: "a", count: 64)
        let json = """
        {
          "credits": [{
            "id": "\(canonicalLookingRawID)",
            "reset_type": "codex_rate_limits",
            "status": "available",
            "granted_at": "2026-06-18T00:39:53Z",
            "expires_at": null
          }],
          "available_count": 1
        }
        """
        let now = Date(timeIntervalSince1970: 1_788_134_400)

        let decoded = try CodexOAuthUsageFetcher.decodeRateLimitResetCredits(
            Data(json.utf8),
            now: now)
        let decodedID = try #require(decoded.credits.first?.id)
        let expectedID = CodexRateLimitResetCredit.stableID(forProviderID: canonicalLookingRawID)

        #expect(decodedID == expectedID)
        #expect(decodedID != canonicalLookingRawID)

        let publicModel = Self.credit(id: canonicalLookingRawID, status: .available, expiresAt: nil)
        #expect(publicModel.id == expectedID)
        #expect(publicModel.id != canonicalLookingRawID)

        let encoded = try JSONEncoder().encode(publicModel)
        let roundTripped = try JSONDecoder().decode(CodexRateLimitResetCredit.self, from: encoded)
        #expect(roundTripped.id == expectedID)

        let ordinaryFirst = Self.credit(id: "ordinary-provider-id", status: .available, expiresAt: nil)
        let ordinarySecond = Self.credit(id: "ordinary-provider-id", status: .available, expiresAt: nil)
        #expect(ordinaryFirst.id == ordinarySecond.id)
        #expect(ordinaryFirst.id != "ordinary-provider-id")
    }

    @Test
    func `reset credit GET preserves transport cancellation`() async throws {
        let transport = ProviderHTTPTransportStub { request in
            #expect(request.httpMethod == "GET")
            throw URLError(.cancelled)
        }

        await #expect(throws: CancellationError.self) {
            _ = try await CodexOAuthUsageFetcher.fetchRateLimitResetCredits(
                accessToken: "test-token",
                accountId: "account-123",
                env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-cancellation-test"],
                session: transport)
        }
    }

    private static func credit(
        id: String,
        status: CodexRateLimitResetCreditStatus,
        expiresAt: Date?) -> CodexRateLimitResetCredit
    {
        CodexRateLimitResetCredit(
            id: id,
            resetType: "codex_rate_limits",
            status: status,
            grantedAt: Date(timeIntervalSince1970: 1_788_000_000),
            expiresAt: expiresAt,
            redeemStartedAt: nil,
            redeemedAt: nil,
            title: nil,
            description: nil)
    }
}

struct CodexRateLimitResetCreditAutoRedeemTests {
    private static func response(_ request: URLRequest, _ body: String) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }

    @Test
    func `redeems only the soonest credit inside the lead window`() async throws {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let soon = ISO8601DateFormatter().string(from: now.addingTimeInterval(9 * 60))
        let later = ISO8601DateFormatter().string(from: now.addingTimeInterval(2 * 86400))
        let list = """
        {"credits":[
          {"id":"later-credit","reset_type":"weekly","status":"available",\
          "granted_at":"2026-01-01T00:00:00Z","expires_at":"\(later)"},
          {"id":"soon-credit","reset_type":"weekly","status":"available",\
          "granted_at":"2026-01-01T00:00:00Z","expires_at":"\(soon)"}
        ],"available_count":2}
        """
        let transport = ProviderHTTPTransportStub { request in
            if request.httpMethod == "POST" {
                #expect(request.url?.absoluteString ==
                    "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume")
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "account-123")
                let body = try #require(request.httpBody)
                let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
                #expect(Set(fields.keys) == ["redeem_request_id", "credit_id"])
                #expect(fields["credit_id"] == "soon-credit")
                #expect(UUID(uuidString: fields["redeem_request_id"] ?? "") != nil)
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
                return try Self.response(
                    request, #"{"code":"reset","credit":{"id":"ignored"},"windows_reset":2}"#)
            }
            return try Self.response(request, list)
        }

        let redeemed = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: "test-token",
            accountId: "account-123",
            leadTime: 12 * 60,
            now: now,
            env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-redeem-test"],
            session: transport)

        #expect(redeemed == .reset)
        let requests = await transport.requests()
        #expect(requests.map(\.httpMethod) == ["GET", "POST"])
    }

    @Test
    func `a reset the user asked for is redeemed long before it expires`() async throws {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let expiry = ISO8601DateFormatter().string(from: now.addingTimeInterval(20 * 86400))
        let dated = #"{"id":"dated","reset_type":"weekly","status":"available","granted_at":"2026-01-01T00:00:00Z","#
            + #""expires_at":"\#(expiry)"}"#
        let undated = #"{"id":"undated","reset_type":"weekly","status":"available","#
            + #""granted_at":"2026-01-01T00:00:00Z"}"#
        for (credits, expected) in [("\(undated),\(dated)", "dated"), (undated, "undated")] {
            let transport = ProviderHTTPTransportStub { request in
                guard request.httpMethod == "POST" else {
                    return try Self.response(request, #"{"credits":[\#(credits)],"available_count":1}"#)
                }
                let body = try #require(request.httpBody)
                let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
                #expect(fields["credit_id"] == expected)
                return try Self.response(request, #"{"code":"reset"}"#)
            }
            let outcome = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
                accessToken: "test-token",
                accountId: nil,
                leadTime: nil,
                now: now,
                env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-use-test"],
                session: transport)
            #expect(outcome == .reset)
            #expect(await transport.requests().map(\.httpMethod) == ["GET", "POST"])
        }
    }

    @Test
    func `only the confirmed credit is redeemed`() async throws {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        func credit(_ id: String, days: Double) -> String {
            let expiry = ISO8601DateFormatter().string(from: now.addingTimeInterval(days * 86400))
            return #"{"id":"\#(id)","reset_type":"weekly","status":"available","#
                + #""granted_at":"2026-01-01T00:00:00Z","expires_at":"\#(expiry)"}"#
        }
        let list = #"{"credits":[\#(credit("soon", days: 1)),\#(credit("later", days: 9))],"available_count":2}"#
        for (id, allowed, expected) in [("later", true, ["later"]), ("gone", true, []), ("later", false, [])] {
            let transport = ProviderHTTPTransportStub { request in
                try Self.response(request, request.httpMethod == "POST" ? #"{"code":"reset"}"# : list)
            }
            let outcome = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
                accessToken: "test-token",
                accountId: nil,
                leadTime: nil,
                creditID: CodexRateLimitResetCredit.stableID(forProviderID: id),
                isAllowed: { allowed },
                now: now,
                env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-target-test"],
                session: transport)
            #expect(outcome == (expected.isEmpty ? nil : .reset))
            let sent = try await transport.requests().compactMap(\.httpBody).compactMap {
                try JSONDecoder().decode([String: String].self, from: $0)["credit_id"]
            }
            #expect(sent == expected)
        }
    }

    @Test
    func `a redemption the backend turned down spent nothing`() async {
        for (status, isOpen) in [(400, false), (401, false), (429, true), (503, true)] {
            let now = Date(timeIntervalSince1970: 1_781_726_400)
            let expiry = ISO8601DateFormatter().string(from: now.addingTimeInterval(300))
            let list = #"{"credits":[{"id":"a","reset_type":"weekly","status":"available","#
                + #""granted_at":"2026-01-01T00:00:00Z","expires_at":"\#(expiry)"}],"available_count":1}"#
            let transport = ProviderHTTPTransportStub { request in
                guard request.httpMethod == "POST" else { return try Self.response(request, list) }
                let url = try #require(request.url)
                return try (Data(), #require(HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
            }
            do {
                _ = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
                    accessToken: "test-token",
                    accountId: nil,
                    leadTime: nil,
                    now: now,
                    env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-refused-test"],
                    session: transport)
                Issue.record("Expected an error")
            } catch {
                #expect((error is CodexResetCreditUnconfirmedError) == isOpen)
            }
        }
    }

    private static func redeem(consumeBody: String) async throws -> CodexRateLimitResetCreditRedemption? {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let soon = ISO8601DateFormatter().string(from: now.addingTimeInterval(9 * 60))
        let list = """
        {"credits":[{"id":"soon-credit","reset_type":"weekly","status":"available",\
        "granted_at":"2026-01-01T00:00:00Z","expires_at":"\(soon)"}],"available_count":1}
        """
        let transport = ProviderHTTPTransportStub { request in
            try Self.response(request, request.httpMethod == "POST" ? consumeBody : list)
        }
        return try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: "test-token",
            accountId: nil,
            leadTime: 12 * 60,
            now: now,
            env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-redeem-outcome-test"],
            session: transport)
    }

    @Test(arguments: [
        ("reset", CodexRateLimitResetCreditRedemption.reset),
        ("nothing_to_reset", .nothingToReset),
        ("no_credit", .noCredit),
        ("already_redeemed", .alreadyRedeemed),
    ])
    func `reports the backend redemption outcome`(
        code: String,
        expected: CodexRateLimitResetCreditRedemption) async throws
    {
        #expect(try await Self.redeem(consumeBody: #"{"code":"\#(code)"}"#) == expected)
    }

    private static func redeemOffline(
        failures: Int,
        answer: String,
        status: Int = 200) async throws -> (outcome: CodexRateLimitResetCreditRedemption?, posts: [URLRequest])
    {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let soon = ISO8601DateFormatter().string(from: now.addingTimeInterval(9 * 60))
        let list = """
        {"credits":[{"id":"soon-credit","reset_type":"weekly","status":"available",\
        "granted_at":"2026-01-01T00:00:00Z","expires_at":"\(soon)"}],"available_count":1}
        """
        let remaining = RemainingFailures(failures)
        let transport = ProviderHTTPTransportStub { request in
            guard request.httpMethod == "POST" else { return try Self.response(request, list) }
            if await remaining.take() { throw URLError(.networkConnectionLost) }
            let url = try #require(request.url)
            return try (Data(answer.utf8), #require(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        let outcome = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: "test-token",
            accountId: nil,
            leadTime: 12 * 60,
            connectionRetryDelays: [.zero, .zero],
            now: now,
            env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-redeem-retry-test"],
            session: transport)
        return await (outcome, transport.requests().filter { $0.httpMethod == "POST" })
    }

    private actor RemainingFailures {
        private var remaining: Int

        init(_ remaining: Int) {
            self.remaining = remaining
        }

        func take() -> Bool {
            self.remaining -= 1
            return self.remaining >= 0
        }
    }

    @Test
    func `a lost connection resends the same redemption request`() async throws {
        let result = try await Self.redeemOffline(failures: 2, answer: #"{"code":"already_redeemed"}"#)
        #expect(result.outcome == .reset)
        #expect(result.posts.count == 3)
        #expect(Set(result.posts.map(\.httpBody)).count == 1)
    }

    @Test
    func `a rejected retry leaves a lost redemption open`() async {
        await #expect(throws: CodexResetCreditUnconfirmedError.self) {
            _ = try await Self.redeemOffline(failures: 1, answer: "{}", status: 400)
        }
    }

    @Test
    func `a connection that never returns is reported`() async {
        await #expect(throws: CodexResetCreditUnconfirmedError.self) {
            _ = try await Self.redeemOffline(failures: 3, answer: #"{"code":"reset"}"#)
        }
    }

    @Test(arguments: [#"{"code":"something_new"}"#, "{}"])
    func `an unrecognized redemption response is an error`(body: String) async {
        await #expect(throws: CodexResetCreditUnconfirmedError.self) {
            try await Self.redeem(consumeBody: body)
        }
    }

    @Test
    func `does not redeem when no credit is inside the lead window`() async throws {
        let now = Date(timeIntervalSince1970: 1_781_726_400)
        let later = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let list = """
        {"credits":[{"id":"later-credit","reset_type":"weekly","status":"available",\
        "granted_at":"2026-01-01T00:00:00Z","expires_at":"\(later)"}],"available_count":1}
        """
        let transport = ProviderHTTPTransportStub { request in try Self.response(request, list) }

        let redeemed = try await CodexOAuthUsageFetcher.redeemExpiringRateLimitResetCredit(
            accessToken: "test-token",
            accountId: nil,
            leadTime: 12 * 60,
            now: now,
            env: ["CODEX_HOME": "/tmp/codexbar-reset-credit-redeem-none-test"],
            session: transport)

        #expect(redeemed == nil)
        #expect(await transport.requests().count == 1)
    }
}
