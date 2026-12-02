import Foundation

public enum ClaudeResetOutcome: String, Decodable, Equatable, Sendable {
    case reset
    case alreadyUsed = "already_used"
    case notLimited = "not_limited"
    case cooldown
    case ineligible
    case unavailable
}

public struct ClaudeResetGrant: Equatable, Sendable {
    public let id: String
    public let expiresAt: Date?
    public let resetsLeft: Int
    public let usableNow: Bool
    public let useRequiresLimit: Bool
}

public struct ClaudeResetSnapshot: Equatable, Sendable {
    public let accountUUID: String
    public let weeklyUsed: Double?
    public let grants: [ClaudeResetGrant]
}

public enum ClaudeResetClientError: Error, Equatable, Sendable {
    case invalidProfile
    case invalidIdentifier
    case invalidResponse
    case httpStatus(Int)
}

/// Uses an existing vault credential only. Callers retain a request ID across ambiguous retries.
public struct ClaudeResetClient: Sendable {
    private let session: URLSession
    private let now: @Sendable () -> Date

    public init(session: URLSession = .shared, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.now = now
    }

    public func reset(profileData: Data, grantID: String, requestID: String) async throws -> ClaudeResetOutcome {
        let profile = try profile(from: profileData)
        guard Self.matches(grantID, pattern: "^[a-z0-9_-]{1,40}$"),
              Self.matches(requestID, pattern: "^[A-Za-z0-9_-]{1,64}$") else {
            throw ClaudeResetClientError.invalidIdentifier
        }
        var request = request(path: "/api/organizations/\(profile.identity.organizationUUID)/reset_rate_limits", token: profile.oauth.accessToken)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(ResetRequest(grantID: grantID, requestID: requestID))
        let data = try await responseData(for: request)
        guard let payload = try? JSONDecoder().decode(ResetResponse.self, from: data) else {
            throw ClaudeResetClientError.invalidResponse
        }
        return payload.result
    }

    public func inspect(profileData: Data) async throws -> ClaudeResetSnapshot {
        let profile = try profile(from: profileData)
        let request = request(path: "/api/oauth/usage?cedar_ember=1&skip_spend=1", token: profile.oauth.accessToken)
        let data = try await responseData(for: request)
        guard let payload = try? JSONDecoder().decode(UsageResponse.self, from: data) else {
            throw ClaudeResetClientError.invalidResponse
        }
        let time = now()
        let grants = payload.cedarEmber?.eligible == true ? (payload.cedarEmber?.grants ?? []).compactMap { grant -> ClaudeResetGrant? in
            guard Self.matches(grant.id, pattern: "^[a-z0-9_-]{1,40}$"), grant.resetsLeft > 0, !grant.paused,
                  grant.clears.contains("seven_day") else { return nil }
            let expiry: Date?
            if let raw = grant.endsAt {
                guard let parsed = Self.date(raw), parsed > time else { return nil }
                expiry = parsed
            } else {
                expiry = nil
            }
            return ClaudeResetGrant(id: grant.id, expiresAt: expiry, resetsLeft: grant.resetsLeft,
                                    usableNow: grant.usableNow, useRequiresLimit: grant.useRequiresLimit)
        } : []
        let weekly = payload.sevenDay?.utilization
        return ClaudeResetSnapshot(accountUUID: profile.identity.accountUUID,
                                   weeklyUsed: weekly.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }, grants: grants)
    }

    private func profile(from data: Data) throws -> Profile {
        guard let profile = try? JSONDecoder().decode(Profile.self, from: data),
              !profile.oauth.accessToken.isEmpty,
              profile.oauth.expiresAt.isFinite,
              profile.oauth.expiresAt > now().timeIntervalSince1970 * 1_000,
              UUID(uuidString: profile.identity.accountUUID) != nil,
              UUID(uuidString: profile.identity.organizationUUID) != nil,
              profile.accountUUID.map({ $0.caseInsensitiveCompare(profile.identity.accountUUID) == .orderedSame }) ?? true else {
            throw ClaudeResetClientError.invalidProfile
        }
        return profile
    }

    private func request(path: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com\(path)")!, timeoutInterval: 25)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-cli/2.1.322 (external, cli)", forHTTPHeaderField: "User-Agent")
        request.setValue("cli", forHTTPHeaderField: "x-app")
        return request
    }

    private func responseData(for request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ClaudeResetClientError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw ClaudeResetClientError.httpStatus(response.statusCode) }
        return data
    }

    private static func matches(_ value: String, pattern: String) -> Bool {
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == value.startIndex..<value.endIndex
    }

    private static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

private struct Profile: Decodable {
    let accountUUID: String?
    let oauth: OAuth
    let identity: Identity
    enum CodingKeys: String, CodingKey {
        case accountUUID = "account_uuid"
        case oauth = "claude_ai_oauth"
        case identity = "oauth_account"
    }
    struct OAuth: Decodable { let accessToken: String; let expiresAt: Double }
    struct Identity: Decodable {
        let accountUUID: String
        let organizationUUID: String
        enum CodingKeys: String, CodingKey {
            case accountUUID = "accountUuid"
            case organizationUUID = "organizationUuid"
        }
    }
}

private struct ResetRequest: Encodable {
    let program = "cedar_ember"
    let grantID: String
    let requestID: String
    enum CodingKeys: String, CodingKey { case program; case grantID = "grant_id"; case requestID = "request_id" }
}
private struct ResetResponse: Decodable { let result: ClaudeResetOutcome }
private struct UsageResponse: Decodable {
    let sevenDay: Window?
    let cedarEmber: Status?
    enum CodingKeys: String, CodingKey { case sevenDay = "seven_day"; case cedarEmber = "cedar_ember" }
    struct Window: Decodable { let utilization: Double? }
    struct Status: Decodable { let eligible: Bool; let grants: [Grant]? }
    struct Grant: Decodable {
        let id: String
        let resetsLeft: Int
        let endsAt: String?
        let paused: Bool
        let usableNow: Bool
        let useRequiresLimit: Bool
        let clears: [String]
        enum CodingKeys: String, CodingKey {
            case id, paused, clears
            case resetsLeft = "resets_left"
            case endsAt = "ends_at"
            case usableNow = "usable_now"
            case useRequiresLimit = "use_requires_limit"
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            resetsLeft = try values.decode(Int.self, forKey: .resetsLeft)
            endsAt = try values.decodeIfPresent(String.self, forKey: .endsAt)
            paused = try values.decodeIfPresent(Bool.self, forKey: .paused) ?? false
            usableNow = try values.decodeIfPresent(Bool.self, forKey: .usableNow) ?? false
            useRequiresLimit = try values.decodeIfPresent(Bool.self, forKey: .useRequiresLimit) ?? true
            clears = try values.decodeIfPresent([String].self, forKey: .clears) ?? []
        }
    }
}
