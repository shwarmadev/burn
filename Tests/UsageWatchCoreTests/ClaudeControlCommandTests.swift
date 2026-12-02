import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude control command contract")
struct ClaudeControlCommandTests {
    @Test("decodes a versioned stable-UUID switch request")
    func decodesSwitchRequest() throws {
        let request = try JSONDecoder().decode(ClaudeControlRequest.self, from: Data(
            #"{"schema_version":1,"operation":"switch","account_uuid":"aaaaaaaa-0000-4000-8000-000000000001"}"#.utf8
        ))

        #expect(request == ClaudeControlRequest(
            operation: .switchAccount,
            accountUUID: "aaaaaaaa-0000-4000-8000-000000000001"
        ))
    }

    @Test("encodes sanitized migration results")
    func encodesMigrationResponse() throws {
        let response = ClaudeControlResponse(
            success: true,
            code: "migration_complete",
            migrations: [.init(accountUUID: "account", status: .reauthenticationRequired)]
        )
        let json = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any]
        )

        #expect(json["success"] as? Bool == true)
        #expect(json["code"] as? String == "migration_complete")
        #expect(String(describing: json).contains("token") == false)
    }

    @Test("refuses a switch while the box is in usage-only mode")
    func refusesSwitchInUsageOnlyMode() {
        #expect(
            ClaudeControlGuard.rejection(operation: .switchAccount, usageOnly: true)
                == ClaudeControlResponse(success: false, code: "switching_disabled")
        )
    }

    @Test("allows a switch when switching is enabled")
    func allowsSwitchWhenSwitchingIsEnabled() {
        #expect(ClaudeControlGuard.rejection(operation: .switchAccount, usageOnly: false) == nil)
    }

    @Test("never blocks a migration")
    func neverBlocksMigrate() {
        #expect(ClaudeControlGuard.rejection(operation: .migrate, usageOnly: true) == nil)
        #expect(ClaudeControlGuard.rejection(operation: .migrate, usageOnly: false) == nil)
    }
}
