import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CodexBarCore

struct ClaudeLimitResetClaimTests {
    private actor Server {
        private(set) var bodies: [[String: String]] = []
        private var replies: [ClaudeLimitResetClaim.Reply?]

        init(_ replies: [ClaudeLimitResetClaim.Reply?]) {
            self.replies = replies
        }

        func send(_ body: Data) throws -> ClaudeLimitResetClaim.Reply {
            let json = try JSONSerialization.jsonObject(with: body) as? [String: String]
            self.bodies.append(json ?? [:])
            guard let reply = self.replies.removeFirst() else { throw URLError(.networkConnectionLost) }
            return reply
        }
    }

    private let now = Date(timeIntervalSince1970: 1_781_726_400)

    private var expiry: Date {
        self.now.addingTimeInterval(600)
    }

    private static func reply(_ status: Int, _ json: String) -> ClaudeLimitResetClaim.Reply {
        .init(statusCode: status, data: Data(json.utf8))
    }

    private func status(
        resetsLeft: Int = 1,
        usableNow: String = "true",
        eligible: Bool = true,
        expiry: Date? = nil) throws -> ClaudeLimitResetStatusResponse
    {
        let endsAt = ISO8601DateFormatter().string(from: expiry ?? self.expiry)
        return try JSONDecoder().decode(ClaudeLimitResetStatusResponse.self, from: Data("""
        {"eligible": \(eligible), "grants": [{"id": "grant-1", "resets_left": \(resetsLeft), "resets_total": 2,
          "ends_at": "\(endsAt)", "paused": false, "usable_now": \(usableNow)}]}
        """.utf8))
    }

    private func makeClaim(source: ClaudeLimitResetClaim.Source = .oauth) -> ClaudeLimitResetClaim {
        ClaudeLimitResetClaim(expiry: self.expiry, source: source, now: { [now] in now })
    }

    private func pass(
        _ claim: ClaudeLimitResetClaim,
        _ status: ClaudeLimitResetStatusResponse?,
        _ server: Server) async -> ClaudeLimitResetClaimOutcome?
    {
        await claim.pass {
            await ClaudeLimitResetClaim.current?.claim(from: status, source: .oauth) { try await server.send($0) }
        }
    }

    @Test
    func `claims the expiring grant once per pass`() async throws {
        let server = Server([Self.reply(200, #"{"result":"reset"}"#)])
        let status = try self.status()
        let outcome = await self.makeClaim().pass {
            for _ in 0..<2 {
                await ClaudeLimitResetClaim.current?.claim(from: status, source: .oauth) { try await server.send($0) }
            }
        }
        #expect(outcome == .reset)
        let bodies = await server.bodies
        #expect(bodies.count == 1)
        #expect(bodies.first?["program"] == "cedar_ember")
        #expect(bodies.first?["grant_id"] == "grant-1")
        #expect(bodies.first?["request_id"].flatMap(UUID.init(uuidString:)) != nil)
    }

    @Test
    func `claims the grant Claude names next and stays with it`() async throws {
        let endsAt = ISO8601DateFormatter().string(from: self.expiry)
        func status(next: String, secondLeft: Int) throws -> ClaudeLimitResetStatusResponse {
            let grants = [("grant-1", 1), ("grant-2", secondLeft)].map { id, left in
                #"{"id":"\#(id)","resets_left":\#(left),"resets_total":1,"ends_at":"\#(endsAt)","paused":false}"#
            }.joined(separator: ",")
            return try JSONDecoder().decode(
                ClaudeLimitResetStatusResponse.self,
                from: Data(#"{"eligible":true,"next_grant_id":"\#(next)","grants":[\#(grants)]}"#.utf8))
        }
        let server = Server([nil])
        let claim = self.makeClaim()
        #expect(try await self.pass(claim, status(next: "grant-2", secondLeft: 1), server) == .unconfirmed)
        // The lost answer had used grant-2; grant-1 must not be spent as well.
        #expect(try await self.pass(claim, status(next: "grant-1", secondLeft: 0), server) == .reset)
        #expect(await server.bodies.map { $0["grant_id"] } == ["grant-2"])
    }

    @Test
    func `a chosen kind never spends the other kind`() async throws {
        func status(_ clears: String) throws -> ClaudeLimitResetStatusResponse {
            let grants = #"{"id":"grant-1","resets_left":1,"paused":false,"clears":[\#(clears)]}"#
            return try JSONDecoder().decode(
                ClaudeLimitResetStatusResponse.self,
                from: Data(#"{"eligible":true,"next_grant_id":"grant-1","grants":[\#(grants)]}"#.utf8))
        }
        let server = Server([Self.reply(200, #"{"result":"reset"}"#)])
        let claim = ClaudeLimitResetClaim(kind: .limits, expiry: nil, source: .oauth, now: { [now] in now })
        #expect(try await self.pass(claim, status(#""seven_day_overage_included""#), server) == .refused)
        #expect(await server.bodies.isEmpty)
        #expect(try await self.pass(claim, status(#""seven_day""#), server) == .reset)
        #expect(await server.bodies.count == 1)
    }

    @Test
    func `nothing is sent when claude would use the other kind next`() async throws {
        let status = try JSONDecoder().decode(ClaudeLimitResetStatusResponse.self, from: Data("""
        {"eligible":true,"next_grant_id":"fable","grants":[
          {"id":"weekly","resets_left":1,"paused":false,"clears":["seven_day"]},
          {"id":"fable","resets_left":1,"paused":false,"clears":["seven_day_overage_included"]}]}
        """.utf8))
        let server = Server([Self.reply(200, #"{"result":"reset"}"#)])
        let weekly = ClaudeLimitResetClaim(kind: .limits, expiry: nil, source: .oauth, now: { [now] in now })
        #expect(await self.pass(weekly, status, server) == .refused)
        #expect(await server.bodies.isEmpty)
        let fable = ClaudeLimitResetClaim(kind: .fable, expiry: nil, source: .oauth, now: { [now] in now })
        #expect(await self.pass(fable, status, server) == .reset)
        #expect(await server.bodies.count == 1)
    }

    @Test
    func `never sends for another source, another reset, or a reset Claude will not accept`() async throws {
        let server = Server([])
        let other = try self.status(expiry: self.expiry.addingTimeInterval(3600))
        #expect(try await self.pass(self.makeClaim(source: .web), self.status(), server) == nil)
        #expect(await self.pass(self.makeClaim(), other, server) == nil)
        #expect(await self.pass(self.makeClaim(), nil, server) == nil)
        #expect(try await self.pass(self.makeClaim(), self.status(eligible: false), server) == nil)
        #expect(try await self.pass(self.makeClaim(), self.status(usableNow: "false"), server) == .needsLimit)
        #expect(await server.bodies.isEmpty)
    }

    private final class LogLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        var text: String {
            self.lock.withLock { self.lines.joined(separator: "\n") }
        }

        /// Only keeps what macOS would keep on disk.
        var logger: CodexBarLogger {
            CodexBarLogger(minimumLevel: .warning) { _, message, metadata in
                self.lock.withLock { self.lines.append("\(message) \(metadata ?? [:])") }
            }
        }
    }

    @Test
    func `the log says why a reset was not used and holds no identifiers`() async throws {
        let organization = "11111111-1111-4111-8111-111111111111"
        let refusal = Self.reply(
            403, #"{"error":{"type":"permission_error","message":"grant-1 of \#(organization) is not allowed"}}"#)
        func log(
            _ status: ClaudeLimitResetStatusResponse?,
            source: ClaudeLimitResetClaim.Source = .oauth) async -> String
        {
            let lines = LogLines()
            let claim = ClaudeLimitResetClaim(
                expiry: self.expiry, source: source, now: { [now] in now }, log: lines.logger)
            _ = await self.pass(claim, status, Server([refusal]))
            #expect(!lines.text.contains("grant-1"))
            #expect(!lines.text.contains(organization))
            return lines.text
        }
        let refused = try await log(self.status())
        #expect(refused.contains("403"))
        #expect(refused.contains("permission_error"))
        #expect(refused.contains("<id> of <id> is not allowed"))
        #expect(try await log(self.status(usableNow: "false")).contains("usable_now is false"))
        #expect(try await log(self.status(eligible: false)).contains("not eligible"))
        #expect(try await log(self.status(), source: .web).contains("other source"))
        #expect(await log(nil).contains("no reset block"))

        let gated = try JSONDecoder().decode(ClaudeLimitResetStatusResponse.self, from: Data("""
        {"eligible":true,"use_requires_limit":true,"grants":[
          {"id":"grant-1","resets_left":1,"paused":false,"cooldown_until":"2026-12-26T00:00:00Z"}]}
        """.utf8))
        let gates = await log(gated)
        #expect(gates.contains("use_requires_limit=true"))
        #expect(gates.contains("cooldown_until=2026-12-26T00:00:00Z"))

        let unread = LogLines()
        let claim = ClaudeLimitResetClaim(expiry: self.expiry, source: .oauth, log: unread.logger)
        #expect(await claim.pass {} == nil)
        #expect(unread.text.contains("\"inventoryRead\": \"false\""))
    }

    @Test
    func `an ordinary refresh has no claim to run`() {
        #expect(ClaudeLimitResetClaim.current == nil)
    }

    @Test
    func `a lost answer is settled from the inventory instead of claiming again`() async throws {
        let server = Server([nil])
        let claim = self.makeClaim()
        #expect(try await self.pass(claim, self.status(resetsLeft: 2), server) == .unconfirmed)
        #expect(try await self.pass(claim, self.status(resetsLeft: 1), server) == .reset)
        #expect(await server.bodies.count == 1)
    }

    @Test
    func `a claim that never arrived is repeated with the same request ID`() async throws {
        let server = Server([nil, Self.reply(200, #"{"result":"reset"}"#)])
        let claim = self.makeClaim()
        #expect(try await self.pass(claim, self.status(), server) == .unconfirmed)
        #expect(try await self.pass(claim, self.status(), server) == .reset)
        let ids = await server.bodies.compactMap { $0["request_id"] }
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
    }

    @Test
    func `a claim that stopped before its request was sent never counts as applied`() async throws {
        let claim = self.makeClaim()
        let status = try self.status()
        let empty = try JSONDecoder().decode(
            ClaudeLimitResetStatusResponse.self, from: Data(#"{"eligible":true,"grants":[]}"#.utf8))
        #expect(await claim.pass {
            await ClaudeLimitResetClaim.current?.claim(from: status, source: .oauth) { _ in
                throw ClaudeLimitResetClaim.NotSentError(reason: "fixture")
            }
        } == nil)
        let server = Server([nil])
        #expect(await self.pass(claim, empty, server) == nil)
        // Once a request did go out, a reset that is no longer listed may or may not have been used.
        #expect(await self.pass(claim, status, server) == .unconfirmed)
        #expect(await self.pass(claim, empty, server) == .unconfirmed)
        #expect(await server.bodies.count == 1)
    }

    @Test
    func `nothing is sent once the claim is no longer allowed`() async throws {
        let server = Server([])
        let claim = ClaudeLimitResetClaim(
            expiry: self.expiry, source: .oauth, isAllowed: { false }, now: { [now] in now })
        #expect(try await self.pass(claim, self.status(), server) == nil)
        #expect(await server.bodies.isEmpty)
    }

    @Test
    func `a confirmed reset is not replaced by one that expires later`() async throws {
        let server = Server([])
        let claim = ClaudeLimitResetClaim(
            kind: nil, expiry: self.expiry, source: .oauth, now: { [now] in now })
        let later = try self.status(expiry: self.expiry.addingTimeInterval(86400))
        #expect(await self.pass(claim, later, server) == nil)
        #expect(await server.bodies.isEmpty)
    }

    @Test(arguments: [
        (200, #"{"result":"reset"}"#, ClaudeLimitResetClaimOutcome.reset),
        (200, #"{"result":"not_limited"}"#, .needsLimit),
        (200, #"{"result":"already_used"}"#, .refused),
        (200, #"{"result":"something_new"}"#, .unconfirmed),
        (200, "{}", .unconfirmed),
        (400, #"{"error":{"message":"grant_id_required"}}"#, .refused),
        (429, "{}", .unconfirmed),
        (503, "", .unconfirmed),
    ])
    func `only an explicit reset counts as applied`(
        status: Int,
        body: String,
        expected: ClaudeLimitResetClaimOutcome)
    {
        #expect(ClaudeLimitResetClaim.outcome(of: Self.reply(status, body), isRetry: false) == expected)
    }

    @Test
    func `OAuth claim matches the request Claude Code sends`() async {
        let organization = "11111111-1111-4111-8111-111111111111"
        let transport = ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            #expect(url.absoluteString ==
                "https://api.anthropic.com/api/organizations/\(organization)/reset_rate_limits")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-claim")
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
            return try (Data("{}".utf8), #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        for id in [organization, "../evil", nil] {
            _ = try? await ClaudeOAuthUsageFetcher.sendResetClaim(
                Data("{}".utf8),
                organizationID: id,
                accessToken: "synthetic-claim",
                environment: ["CLAUDE_CLI_PATH": "/bin/sh"],
                transport: transport)
        }
        #expect(await transport.requests().count == 1)
    }

    @Test
    func `web usage fetch claims with its own session and organization`() async {
        let endsAt = ISO8601DateFormatter().string(from: self.expiry)
        let transport = ProviderHTTPTransportStub { request in
            let url = try #require(request.url)
            let body = switch url.path {
            case "/api/organizations": #"[{"uuid":"org-1","name":"Fixture","capabilities":["chat"]}]"#
            case "/api/organizations/org-1/usage": """
                {"five_hour":{"utilization":12},"cedar_ember":{"eligible":true,"grants":[{"id":"grant-1",
                "resets_left":1,"resets_total":1,"ends_at":"\(endsAt)","paused":false,"usable_now":true}]}}
                """
            case "/api/organizations/org-1/reset_rate_limits": #"{"result":"reset"}"#
            default: "{}"
            }
            return try (Data(body.utf8), #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let fetch: @Sendable () async -> Void = {
            await ClaudeWebHTTPTransport.$overrideForTesting.withValue(transport) {
                _ = try? await ClaudeWebAPIFetcher.fetchUsage(cookieHeader: "sessionKey=sk-ant-fixture-token")
            }
        }
        await fetch()
        #expect(await transport.requests().allSatisfy { $0.httpMethod == "GET" })
        let other = ClaudeLimitResetClaim(
            expiry: self.expiry, source: .web, owner: .organization("org-2"), now: { [now] in now })
        #expect(await other.pass(fetch) == nil)
        #expect(await transport.requests().allSatisfy { $0.httpMethod == "GET" })
        let claim = ClaudeLimitResetClaim(
            expiry: self.expiry, source: .web, owner: .organization("ORG-1"), now: { [now] in now })
        #expect(await claim.pass(fetch) == .reset)
        let claims = await transport.requests().filter { $0.httpMethod == "POST" }
        #expect(claims.count == 1)
        #expect(claims.first?.value(forHTTPHeaderField: "Cookie") == "sessionKey=sk-ant-fixture-token")
    }
}
