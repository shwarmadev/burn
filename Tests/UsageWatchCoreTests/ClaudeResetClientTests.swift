import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude reset API", .serialized)
struct ClaudeResetClientTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let account = "11111111-1111-4111-8111-111111111111"
    private static let org = "22222222-2222-4222-8222-222222222222"

    @Test("sends exact grant and request IDs without refreshing credentials")
    func resetContract() async throws {
        let session = fixture(#"{"result":"reset"}"#)
        defer { session.invalidateAndCancel() }
        let client = ClaudeResetClient(session: session, now: { Self.now })
        for _ in 0..<2 {
            let outcome = try await client.reset(profileData: profile(), grantID: "grant_1", requestID: "same-attempt-1")
            #expect(outcome == .reset)
        }
        #expect(ResetFixtureProtocol.requests.count == 2)
        #expect(ResetFixtureProtocol.bodies.count == 2)
        // Bodies are decoded before comparing: JSONEncoder key order is not stable, so raw bytes can differ.
        for (request, body) in zip(ResetFixtureProtocol.requests, ResetFixtureProtocol.bodies) {
            #expect(request.url?.absoluteString == "https://api.anthropic.com/api/organizations/\(Self.org)/reset_rate_limits")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let values = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
            #expect(values == ["program": "cedar_ember", "grant_id": "grant_1", "request_id": "same-attempt-1"])
        }
    }

    @Test("decodes every provider outcome", arguments: ["reset", "already_used", "not_limited", "cooldown", "ineligible", "unavailable"])
    func outcomes(_ value: String) async throws {
        let session = fixture("{\"result\":\"\(value)\"}")
        defer { session.invalidateAndCancel() }
        let outcome = try await ClaudeResetClient(session: session, now: { Self.now })
            .reset(profileData: profile(), grantID: "grant", requestID: "request")
        #expect(outcome.rawValue == value)
    }

    @Test("inspects grants without spending and preserves usability for the executor")
    func inspect() async throws {
        let session = fixture(#"{"seven_day":{"utilization":97},"cedar_ember":{"eligible":true,"grants":[{"id":"ready","clears":["seven_day"],"resets_left":2,"ends_at":"2030-01-01T00:00:00.000Z","usable_now":true,"use_requires_limit":false},{"id":"wait","clears":["seven_day"],"resets_left":1,"usable_now":false},{"id":"model-only","clears":["seven_day_opus"],"resets_left":1},{"id":"paused","clears":["seven_day"],"resets_left":1,"paused":true},{"id":"empty","clears":["seven_day"],"resets_left":0},{"id":"expired","clears":["seven_day"],"resets_left":1,"ends_at":"2020-01-01T00:00:00Z"},{"id":"bad-date","clears":["seven_day"],"resets_left":1,"ends_at":"invalid"}]}}"#)
        defer { session.invalidateAndCancel() }
        let snapshot = try await ClaudeResetClient(session: session, now: { Self.now }).inspect(profileData: profile())
        #expect(snapshot.accountUUID == Self.account)
        #expect(snapshot.weeklyUsed == 97)
        #expect(snapshot.grants.map(\.id) == ["ready", "wait"])
        #expect(snapshot.grants[0].resetsLeft == 2)
        #expect(snapshot.grants[0].expiresAt != nil)
        #expect(snapshot.grants[0].usableNow)
        #expect(!snapshot.grants[0].useRequiresLimit)
        #expect(!snapshot.grants[1].usableNow)
        #expect(snapshot.grants[1].useRequiresLimit)
        let request = try #require(ResetFixtureProtocol.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "x-app") == "cli")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "claude-cli/2.1.322 (external, cli)")
        #expect(request.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")
        #expect(ResetFixtureProtocol.bodies.isEmpty)
    }

    @Test("ineligible and absent grant programs expose no credits")
    func noGrants() async throws {
        for body in [#"{"seven_day":{"utilization":100},"cedar_ember":{"eligible":false,"grants":[{"id":"g","resets_left":2}]}}"#, #"{"seven_day":{"utilization":1}}"#] {
            let session = fixture(body)
            let snapshot = try await ClaudeResetClient(session: session, now: { Self.now }).inspect(profileData: profile())
            session.invalidateAndCancel()
            #expect(snapshot.grants.isEmpty)
        }
    }

    @Test("rejects expired, missing, and mismatched profile identity before HTTP")
    func invalidProfiles() async throws {
        let session = fixture(#"{"result":"reset"}"#)
        defer { session.invalidateAndCancel() }
        let client = ClaudeResetClient(session: session, now: { Self.now })
        let mismatched = profile(account: "33333333-3333-4333-8333-333333333333")
        for data in [profile(expiry: 1), Data("{}".utf8), profile(token: ""), profile(org: "../wrong"), mismatched] {
            await #expect(throws: ClaudeResetClientError.invalidProfile) {
                try await client.reset(profileData: data, grantID: "grant", requestID: "request")
            }
        }
        #expect(ResetFixtureProtocol.requests.isEmpty)
    }

    @Test("rejects malformed grant and request IDs before HTTP")
    func invalidIDs() async throws {
        let session = fixture(#"{"result":"reset"}"#)
        defer { session.invalidateAndCancel() }
        let client = ClaudeResetClient(session: session, now: { Self.now })
        for (grant, request) in [("", "r"), ("Grant", "r"), ("grant\n", "r"), (String(repeating: "g", count: 41), "r"), ("g", "../r"), ("g", String(repeating: "r", count: 65))] {
            await #expect(throws: ClaudeResetClientError.invalidIdentifier) {
                try await client.reset(profileData: profile(), grantID: grant, requestID: request)
            }
        }
        #expect(ResetFixtureProtocol.requests.isEmpty)
    }

    @Test("auth rejection and malformed responses fail without retry or refresh")
    func errors() async throws {
        let rejected = fixture("{}", status: 401)
        await #expect(throws: ClaudeResetClientError.httpStatus(401)) {
            try await ClaudeResetClient(session: rejected, now: { Self.now }).reset(profileData: profile(), grantID: "g", requestID: "r")
        }
        #expect(ResetFixtureProtocol.requests.count == 1)
        rejected.invalidateAndCancel()
        let malformed = fixture(#"{"result":"unknown"}"#)
        defer { malformed.invalidateAndCancel() }
        await #expect(throws: ClaudeResetClientError.invalidResponse) {
            try await ClaudeResetClient(session: malformed, now: { Self.now }).reset(profileData: profile(), grantID: "g", requestID: "r")
        }
    }

    private func profile(expiry: Double = 1_800_003_600_000, token: String = "fixture-token", org: String = Self.org, account: String = Self.account) -> Data {
        Data("{\"account_uuid\":\"\(account)\",\"oauth_account\":{\"accountUuid\":\"\(Self.account)\",\"organizationUuid\":\"\(org)\"},\"claude_ai_oauth\":{\"accessToken\":\"\(token)\",\"expiresAt\":\(expiry)}}".utf8)
    }

    private func fixture(_ body: String, status: Int = 200) -> URLSession {
        ResetFixtureProtocol.requests = []
        ResetFixtureProtocol.bodies = []
        ResetFixtureProtocol.response = (status, Data(body.utf8))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResetFixtureProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class ResetFixtureProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []
    nonisolated(unsafe) static var response = (200, Data())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        if let data = request.httpBody {
            Self.bodies.append(data)
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            if !data.isEmpty { Self.bodies.append(data) }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.response.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.response.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
