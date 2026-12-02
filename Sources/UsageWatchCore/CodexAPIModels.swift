import Foundation
import UsageWatchModels

/// Result of `account/rateLimitResetCredit/consume`. Only `reset` spends a credit.
public enum CodexResetCreditOutcome: String, Equatable, Sendable {
    case reset
    case nothingToReset
    case noCredit
    case alreadyRedeemed
}

public struct CodexUsageSnapshot: Codable, Equatable, Sendable {
    public let shortWindow: UsageWindow?
    public let weekly: UsageWindow?
    public let availableResetCredits: Int?
    /// Expiries of available credits, soonest first. `nil` when the backend only reported a
    /// count; credits without an expiry are omitted, so this can be shorter than the count.
    public let resetCreditExpiries: [Date]?
    /// The window that runs exactly 5 hours (300 minutes), for the engine's 5 hour meter.
    /// `shortWindow` can be any sub-week window (the app-server documents a 15 minute one),
    /// so it is not used for that. `nil` when no window is 5 hours.
    public let fiveHour: UsageWindow?

    public init(
        shortWindow: UsageWindow?,
        weekly: UsageWindow?,
        availableResetCredits: Int? = nil,
        resetCreditExpiries: [Date]? = nil,
        fiveHour: UsageWindow? = nil
    ) {
        self.shortWindow = shortWindow
        self.weekly = weekly
        self.availableResetCredits = availableResetCredits
        self.resetCreditExpiries = resetCreditExpiries
        self.fiveHour = fiveHour
    }

    public static func decode(_ data: Data) throws -> Self {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        let windows = [payload.rateLimits.primary, payload.rateLimits.secondary]
            .compactMap { $0 }
        let short = windows
            .filter { ($0.windowDurationMinutes ?? .max) < 10_080 }
            .min { ($0.windowDurationMinutes ?? .max) < ($1.windowDurationMinutes ?? .max) }
            ?? payload.rateLimits.primary.flatMap {
                $0.windowDurationMinutes == nil ? $0 : nil
            }
        let weekly = windows
            .filter { ($0.windowDurationMinutes ?? 0) >= 10_080 }
            .min { ($0.windowDurationMinutes ?? .max) < ($1.windowDurationMinutes ?? .max) }
            ?? payload.rateLimits.secondary.flatMap {
                $0.windowDurationMinutes == nil ? $0 : nil
            }
        return Self(
            shortWindow: short?.window,
            weekly: weekly?.window,
            availableResetCredits: payload.resetCredits?.availableCount,
            resetCreditExpiries: payload.resetCredits?.credits.map { credits in
                credits
                    .filter { $0.status ?? "available" == "available" }
                    .compactMap(\.expiresAt)
                    .map(Self.date(fromUnix:))
                    .sorted()
            },
            fiveHour: windows.first { $0.windowDurationMinutes == 300 }?.window
        )
    }

    /// ID of the available credit that expires soonest, so a reset never burns a
    /// longer-lived credit early. Credits without an expiry rank last. `nil` when the
    /// backend omits credit details; the backend then picks.
    public static func soonestExpiringCreditID(_ data: Data) throws -> String? {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        return payload.resetCredits?.credits?
            .filter { $0.id != nil && $0.status ?? "available" == "available" }
            .min { ($0.expiresAt ?? .infinity) < ($1.expiresAt ?? .infinity) }?
            .id
    }

    /// Matches ID and expiry on the same available credit; never substitute a later credit.
    static func availableCreditID(_ data: Data, expiringAt expected: Date) throws -> String? {
        let payload = try JSONDecoder().decode(CodexUsagePayload.self, from: data)
        return payload.resetCredits?.credits?.first { credit in
            guard let id = credit.id, !id.isEmpty,
                  credit.status ?? "available" == "available",
                  let expiry = credit.expiresAt else { return false }
            return abs(date(fromUnix: expiry).timeIntervalSince(expected)) < 1
        }?.id
    }

    /// The app-server reports unix seconds; tolerate milliseconds as well.
    static func date(fromUnix value: Double) -> Date {
        Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1_000 : value)
    }
}

public struct CodexIdentity: Codable, Equatable, Sendable {
    public let accountID: String
    public let email: String
    public let plan: String

    public init(accountID: String, email: String, plan: String) {
        self.accountID = accountID
        self.email = email
        self.plan = plan
    }

    public static func accountID(fromCredential data: Data) throws -> String {
        let credential = try JSONDecoder().decode(CodexCredentialDocument.self, from: data)
        for token in [credential.tokens.idToken, credential.tokens.accessToken].compactMap({ $0 }) {
            guard let claims = CodexCredentialDocument.claims(fromJWT: token) else {
                continue
            }
            let auth = claims["https://api.openai.com/auth"] as? [String: Any]
            if let accountID = auth?["chatgpt_account_id"] as? String
                ?? claims["chatgpt_account_id"] as? String {
                return accountID
            }
        }
        throw CodexIdentityError.accountIDUnavailable
    }
}

/// Decides whether a poll should ask the app-server to rotate the refresh token.
/// Rotation voids the previous token, so it only happens when the access token is
/// close to expiry. An unreadable expiry refreshes, which is the behaviour before
/// this policy existed.
public enum CodexRefreshPolicy {
    public static let leadTime: TimeInterval = 3 * 24 * 60 * 60

    public static func shouldRefresh(credential data: Data, now: Date) -> Bool {
        guard let expiry = accessTokenExpiry(credential: data) else {
            return true
        }
        return expiry.timeIntervalSince(now) <= leadTime
    }

    /// The access token's `exp`, or nil when the login has no readable access token.
    public static func accessTokenExpiry(credential data: Data) -> Date? {
        guard
            let credential = try? JSONDecoder().decode(CodexCredentialDocument.self, from: data),
            let token = credential.tokens.accessToken,
            let claims = CodexCredentialDocument.claims(fromJWT: token),
            let expiry = claims["exp"] as? Double
        else {
            return nil
        }
        return Date(timeIntervalSince1970: expiry)
    }
}

public enum CodexIdentityError: Error, Equatable, Sendable {
    case accountIDUnavailable
}

private struct CodexCredentialDocument: Decodable {
    let tokens: Tokens

    struct Tokens: Decodable {
        let idToken: String?
        let accessToken: String?

        enum CodingKeys: String, CodingKey {
            case idToken = "id_token"
            case accessToken = "access_token"
        }
    }

    static func claims(fromJWT token: String) -> [String: Any]? {
        let components = token.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3 else {
            return nil
        }
        var encoded = String(components[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let claimsData = Data(base64Encoded: encoded) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: claimsData) as? [String: Any]
    }
}

private struct CodexUsagePayload: Decodable {
    let rateLimits: RateLimits
    let resetCredits: ResetCredits?

    enum CodingKeys: String, CodingKey {
        case rateLimits
        case resetCredits = "rateLimitResetCredits"
    }

    struct RateLimits: Decodable {
        let primary: RateWindow?
        let secondary: RateWindow?
    }

    struct ResetCredits: Decodable {
        let availableCount: Int?
        let credits: [Credit]?
    }

    struct Credit: Decodable {
        let id: String?
        let status: String?
        let expiresAt: Double?
    }
}

private struct RateWindow: Decodable {
    let usedPercent: Double
    let windowDurationMinutes: Int?
    let resetsAt: Double?

    enum CodingKeys: String, CodingKey {
        case usedPercent
        case windowDurationMinutes = "windowDurationMins"
        case resetsAt
    }

    var window: UsageWindow {
        UsageWindow(utilization: usedPercent, resetsAt: resetsAt.map(CodexUsageSnapshot.date(fromUnix:)))
    }
}
