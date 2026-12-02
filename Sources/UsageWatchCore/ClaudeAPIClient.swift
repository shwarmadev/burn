import Foundation
import UsageWatchModels

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw ProviderAPIError.invalidResponse
        }
        return (data, response)
    }
}

public struct ClaudeOAuthCredential: Codable, Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAtMilliseconds: Int64?

    public init(
        accessToken: String,
        refreshToken: String,
        expiresAtMilliseconds: Int64?
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAtMilliseconds = expiresAtMilliseconds
    }

    enum CodingKeys: String, CodingKey {
        case accessToken
        case refreshToken
        case expiresAtMilliseconds = "expiresAt"
    }

    public func expiresSoon(at now: Date, leeway: TimeInterval = 60) -> Bool {
        guard let expiresAtMilliseconds else {
            return false
        }
        return Double(expiresAtMilliseconds) <= (now.timeIntervalSince1970 + leeway) * 1_000
    }
}

public struct ClaudeUsageSnapshot: Codable, Equatable, Sendable {
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let fable: UsageWindow?

    public init(fiveHour: UsageWindow?, weekly: UsageWindow?, fable: UsageWindow?) {
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.fable = fable
    }
}

public protocol ClaudeUsageAPI: Sendable {
    func usage(accessToken: String) async throws -> ClaudeUsageSnapshot
    func refresh(_ credential: ClaudeOAuthCredential, now: Date) async throws -> ClaudeOAuthCredential
}

public struct ClaudeAPIClient: ClaudeUsageAPI, Sendable {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"

    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func usage(accessToken: String) async throws -> ClaudeUsageSnapshot {
        var request = URLRequest(url: Self.usageURL, timeoutInterval: 20)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await responseData(for: request)
        let payload = try JSONDecoder().decode(ClaudeUsagePayload.self, from: data)
        return ClaudeUsageSnapshot(
            fiveHour: payload.fiveHour?.window,
            weekly: payload.sevenDay?.window,
            fable: payload.fableWindow
        )
    }

    public func refresh(
        _ credential: ClaudeOAuthCredential,
        now: Date
    ) async throws -> ClaudeOAuthCredential {
        var request = URLRequest(url: Self.tokenURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-plan-watch/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(
            RefreshRequest(
                grantType: "refresh_token",
                refreshToken: credential.refreshToken,
                clientID: Self.clientID
            )
        )
        let (data, response) = try await transport.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            // OAuth's invalid_grant is the only answer that means this refresh token is dead for good.
            if response.statusCode == 400,
               (try? JSONDecoder().decode(OAuthErrorResponse.self, from: data))?.error == "invalid_grant" {
                throw ProviderAPIError.invalidGrant
            }
            throw ProviderAPIError.httpStatus(response.statusCode)
        }
        let payload = try JSONDecoder().decode(RefreshResponse.self, from: data)
        guard let accessToken = payload.accessToken, !accessToken.isEmpty else {
            throw ProviderAPIError.invalidCredential
        }
        let expiresAt = payload.expiresAt ?? Int64(
            (now.timeIntervalSince1970 + Double(payload.expiresIn ?? 3_600)) * 1_000
        )
        return ClaudeOAuthCredential(
            accessToken: accessToken,
            refreshToken: payload.refreshToken ?? credential.refreshToken,
            expiresAtMilliseconds: expiresAt
        )
    }

    private func responseData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderAPIError.httpStatus(response.statusCode)
        }
        return data
    }
}

public enum ProviderAPIError: Error, Equatable, Sendable {
    case invalidResponse
    case invalidCredential
    /// The refresh token was superseded or revoked; only a new sign-in recovers.
    case invalidGrant
    case httpStatus(Int)
}

private struct OAuthErrorResponse: Decodable {
    let error: String?
}

private struct RefreshRequest: Encodable {
    let grantType: String
    let refreshToken: String
    let clientID: String

    enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case refreshToken = "refresh_token"
        case clientID = "client_id"
    }
}

private struct RefreshResponse: Decodable {
    let accessToken: String?
    let refreshToken: String?
    let expiresAt: Int64?
    let expiresIn: Int64?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case expiresIn = "expires_in"
    }
}

private struct ClaudeUsagePayload: Decodable {
    let fiveHour: WindowPayload?
    let sevenDay: WindowPayload?
    let limits: [LimitPayload]

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case limits
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try values.decodeIfPresent(WindowPayload.self, forKey: .fiveHour)
        sevenDay = try values.decodeIfPresent(WindowPayload.self, forKey: .sevenDay)
        limits = try values.decodeIfPresent([LimitPayload].self, forKey: .limits) ?? []
    }

    var fableWindow: UsageWindow? {
        limits.first(where: \.isFable)?.window
    }
}

private struct WindowPayload: Decodable {
    let utilization: Double?
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }

    var window: UsageWindow? {
        guard let utilization, utilization.isFinite, utilization >= 0 else {
            return nil
        }
        return UsageWindow(
            utilization: utilization,
            resetsAt: resetsAt.flatMap(ProviderDateParser.parse)
        )
    }
}

private struct LimitPayload: Decodable {
    let kind: String?
    let type: String?
    let percent: Double?
    let utilization: Double?
    let resetsAt: String?
    let scope: ScopePayload?

    enum CodingKeys: String, CodingKey {
        case kind
        case type
        case percent
        case utilization
        case resetsAt = "resets_at"
        case scope
    }

    var isFable: Bool {
        type?.localizedCaseInsensitiveContains("fable") == true
            || (kind == "weekly_scoped"
                && scope?.model?.displayName.localizedCaseInsensitiveContains("fable") == true)
    }

    var window: UsageWindow? {
        guard let value = percent ?? utilization, value.isFinite, value >= 0 else {
            return nil
        }
        return UsageWindow(
            utilization: value,
            resetsAt: resetsAt.flatMap(ProviderDateParser.parse)
        )
    }
}

private struct ScopePayload: Decodable {
    let model: ScopedModelPayload?
}

private struct ScopedModelPayload: Decodable {
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
    }
}

private enum ProviderDateParser {
    static func parse(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}
