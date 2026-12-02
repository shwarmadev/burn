import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Codex refresh policy")
struct CodexRefreshPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    @Test("leaves a token alone while it has more than three days left")
    func skipsFarExpiry() {
        let credential = credential(expiringAt: now.addingTimeInterval(9 * day))

        #expect(CodexRefreshPolicy.shouldRefresh(credential: credential, now: now) == false)
    }

    @Test("refreshes a token within three days of expiry")
    func refreshesNearExpiry() {
        let credential = credential(expiringAt: now.addingTimeInterval(2 * day))

        #expect(CodexRefreshPolicy.shouldRefresh(credential: credential, now: now))
    }

    @Test("refreshes a token exactly at the three day line")
    func refreshesAtBoundary() {
        let credential = credential(expiringAt: now.addingTimeInterval(3 * day))

        #expect(CodexRefreshPolicy.shouldRefresh(credential: credential, now: now))
    }

    @Test("refreshes an expired token")
    func refreshesExpired() {
        let credential = credential(expiringAt: now.addingTimeInterval(-day))

        #expect(CodexRefreshPolicy.shouldRefresh(credential: credential, now: now))
    }

    @Test(
        "refreshes when the expiry cannot be read",
        arguments: [
            #"{"tokens":{"id_token":"header.claims.signature"}}"#,
            #"{"tokens":{"access_token":"not-a-jwt"}}"#,
            #"{"tokens":{"access_token":"header.bm90LWpzb24.signature"}}"#,
            #"{"tokens":{"access_token":"header.e30.signature"}}"#,
            "not json",
        ]
    )
    func refreshesWhenExpiryUnknown(document: String) {
        #expect(CodexRefreshPolicy.shouldRefresh(credential: Data(document.utf8), now: now))
    }

    private func credential(expiringAt expiry: Date) -> Data {
        let claims = Data(#"{"exp":\#(Int(expiry.timeIntervalSince1970))}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Data(#"{"tokens":{"access_token":"header.\#(claims).signature"}}"#.utf8)
    }
}
