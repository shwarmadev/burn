import Foundation
import NonInteractiveKeychainBridge
import Testing

@Suite("Non-interactive Keychain reads", .serialized)
struct NonInteractiveKeychainBridgeTests {
    @Test("reads an unlocked item and fails closed when authentication is required")
    func readsWithoutAuthenticationUI() {
        let keychain = FileManager.default.temporaryDirectory
            .appending(path: "burn-control-\(UUID().uuidString).keychain-db")
        defer { try? FileManager.default.removeItem(at: keychain) }
        var valueRead = false
        var lockedReadBlocked = false

        let status = keychain.path.withCString { path in
            "isolated-test-password".withCString { password in
                FLRunIsolatedNonInteractiveReadTest(
                    path,
                    password,
                    &valueRead,
                    &lockedReadBlocked
                )
            }
        }

        #expect(status == 0)
        #expect(valueRead)
        #expect(lockedReadBlocked)
        #expect(!FileManager.default.fileExists(atPath: keychain.path))
    }
}
