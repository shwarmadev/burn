import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude usage API")
struct ClaudeAPIClientTests {
    @Test("decodes usage windows and sends OAuth headers")
    func fetchesUsage() async throws {
        let transport = StubHTTPTransport(response: #"{"five_hour":{"utilization":17.5,"resets_at":"2026-09-02T10:00:00Z"},"seven_day":{"utilization":82,"resets_at":"2026-09-03T10:00:00Z"},"limits":[{"type":"fable","utilization":25,"resets_at":"2026-09-04T10:00:00Z"}]}"#)
        let client = ClaudeAPIClient(transport: transport)

        let usage = try await client.usage(accessToken: "secret")

        #expect(usage.fiveHour?.utilization == 17.5)
        #expect(usage.weekly?.utilization == 82)
        #expect(usage.fable?.utilization == 25)
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
    }

    @Test("refreshes OAuth tokens while retaining a rotated refresh token")
    func refreshesTokens() async throws {
        let transport = StubHTTPTransport(response: #"{"access_token":"new-access","expires_in":3600}"#)
        let client = ClaudeAPIClient(transport: transport)
        let existing = ClaudeOAuthCredential(
            accessToken: "old-access",
            refreshToken: "keep-refresh",
            expiresAtMilliseconds: 1
        )

        let refreshed = try await client.refresh(existing, now: Date(timeIntervalSince1970: 1_800_000_000))

        #expect(refreshed.accessToken == "new-access")
        #expect(refreshed.refreshToken == "keep-refresh")
        #expect(refreshed.expiresAtMilliseconds == 1_800_003_600_000)
    }

    @Test("a refresh token the server says is invalid is reported as a dead grant")
    func invalidGrantIsDistinct() async throws {
        let client = ClaudeAPIClient(transport: StubHTTPTransport(
            response: #"{"error":"invalid_grant","error_description":"Refresh token not found or invalid"}"#,
            statusCode: 400
        ))

        await #expect(throws: ProviderAPIError.invalidGrant) {
            try await client.refresh(Self.expired, now: Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    @Test("other refresh errors keep their HTTP status", arguments: [
        (400, #"{"error":"invalid_request"}"#),
        (400, #"{"error":"invalid_client"}"#),
        (400, "not json"),
        (401, #"{"error":"invalid_grant"}"#),
        (503, ""),
    ])
    func otherRefreshErrorsKeepStatus(status: Int, body: String) async throws {
        let client = ClaudeAPIClient(transport: StubHTTPTransport(response: body, statusCode: status))

        await #expect(throws: ProviderAPIError.httpStatus(status)) {
            try await client.refresh(Self.expired, now: Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    private static let expired = ClaudeOAuthCredential(
        accessToken: "old-access",
        refreshToken: "superseded",
        expiresAtMilliseconds: 1
    )
}

private actor StubHTTPTransport: HTTPTransport {
    private let data: Data
    private let statusCode: Int
    private(set) var requests: [URLRequest] = []

    init(response: String, statusCode: Int = 200) {
        data = Data(response.utf8)
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (data, response)
    }
}
