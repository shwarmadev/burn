import Foundation
import Testing

/// The public bundle's Info.plist and build profile. The owner's are checked in Private.
@Suite("macOS app bundle configuration")
struct AppBundleConfigurationTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("permits local HTTP without allowing arbitrary insecure loads")
    func localNetworkingPolicy() throws {
        let data = try Data(contentsOf: Self.root.appending(path: "App/Info.plist"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let transport = try #require(plist["NSAppTransportSecurity"] as? [String: Any])

        #expect(transport["NSAllowsLocalNetworking"] as? Bool == true)
        #expect(transport["NSAllowsArbitraryLoads"] as? Bool != true)
        #expect(transport["NSExceptionDomains"] == nil)
        #expect(!(plist["CFBundleIdentifier"] as? String ?? "").isEmpty)
        #expect(!(plist["NSLocalNetworkUsageDescription"] as? String ?? "").isEmpty)
    }

    @Test("the public profile bundles the public Info.plist")
    func publicProfile() throws {
        let url = Self.root.appending(path: "profile/public.json")
        let profile = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        #expect(Set(profile.keys) == [
            "infoPlist", "bundleIdentifier", "controlIdentifier", "loggerSubsystem", "remoteHost",
            "zone", "zoneLabel", "budgetAud",
        ])
        let plist = url.deletingLastPathComponent().appending(path: try #require(profile["infoPlist"] as? String)).standardized
        #expect(plist == Self.root.appending(path: "App/Info.plist").standardized)
        #expect(!(profile["controlIdentifier"] as? String ?? "").isEmpty)
        // A public build ships no one's zone or budget.
        #expect(profile["zone"] as? String == "UTC")
        #expect(profile["budgetAud"] as? Int == 0)
    }
}
