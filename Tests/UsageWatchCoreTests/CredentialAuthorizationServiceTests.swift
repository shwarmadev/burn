import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Credential authorization")
struct CredentialAuthorizationServiceTests {
    @Test("blocks every access to Claude's shared credential before Keychain access")
    func blocksSharedClaudeCredentialAccess() async {
        let store = MacKeychainSecretStore()
        let key = SecretKey(
            service: MacKeychainSecretStore.protectedClaudeCredentialService,
            account: "burn-control-test-never-accesses-keychain"
        )
        let operations: [@Sendable () async throws -> Void] = [
            { _ = try await store.read(key) },
            { _ = try await store.readWithoutInteraction(key) },
            { try await store.write(Data("never-written".utf8), for: key) },
            { try await store.writeWithoutInteraction(Data("never-written".utf8), for: key) },
            { try await store.delete(key) },
            { try await store.deleteWithoutInteraction(key) },
        ]

        for operation in operations {
            do {
                try await operation()
                Issue.record("Expected shared Claude credential access to be blocked")
            } catch {
                #expect(error as? ProtectedSecretAccessError == .sharedClaudeCredential)
            }
        }
    }

    @Test("checks every unique credential without allowing Keychain prompts")
    func checksWithoutInteraction() async {
        let available = SecretKey(service: "available", account: "tester")
        let blocked = SecretKey(service: "blocked", account: "tester")
        let secrets = AuthorizationSecretStore(
            values: [available: Data("credential".utf8)],
            blocked: [blocked]
        )
        let service = CredentialAuthorizationService(secrets: secrets)

        let required = await service.authorizationRequired(for: [available, blocked, blocked])

        #expect(required == [blocked])
        #expect(await secrets.nonInteractiveReads == [available, blocked])
        #expect(await secrets.interactiveReads.isEmpty)
    }

    @Test("explicitly authorizes one credential with an interactive read")
    func authorizesInteractively() async throws {
        let key = SecretKey(service: "protected", account: "tester")
        let secrets = AuthorizationSecretStore(values: [key: Data("credential".utf8)])
        let service = CredentialAuthorizationService(secrets: secrets)

        try await service.authorize(key)

        #expect(await secrets.interactiveReads == [key])
        #expect(await secrets.nonInteractiveReads.isEmpty)
    }

    @Test("Claude profiles never participate in interactive Keychain authorization")
    func buildsCredentialKeys() throws {
        let configuration = try UsageWatchConfiguration.decode(Data(
            #"{"claude_profiles":[{"account_uuid":"one","email":"one@example.com","keychain_service":"claude-one"},{"account_uuid":"two","email":"two@example.com","keychain_service":"claude-two"}],"codex":{"profiles":[{"account_id":"codex-one","email":"one@example.com","plan":"pro"},{"account_id":"codex-two","email":"two@example.com","plan":"pro"}]}}"#.utf8
        ))

        let keys = CredentialAuthorizationService.credentialKeys(
            configuration: configuration,
            keychainAccount: "tester"
        )

        #expect(keys == [
            .init(service: "usage-watch:codex:codex-one", account: "tester"),
            .init(service: "usage-watch:codex:codex-two", account: "tester"),
        ])
    }
}

private actor AuthorizationSecretStore: SecretStore {
    private let values: [SecretKey: Data]
    private let blocked: Set<SecretKey>
    private(set) var interactiveReads: [SecretKey] = []
    private(set) var nonInteractiveReads: [SecretKey] = []

    init(values: [SecretKey: Data], blocked: Set<SecretKey> = []) {
        self.values = values
        self.blocked = blocked
    }

    func read(_ key: SecretKey) throws -> Data? {
        interactiveReads.append(key)
        return values[key]
    }

    func readWithoutInteraction(_ key: SecretKey) throws -> Data? {
        nonInteractiveReads.append(key)
        if blocked.contains(key) {
            throw AuthorizationTestError.blocked
        }
        return values[key]
    }

    func write(_ value: Data, for key: SecretKey) {}
    func delete(_ key: SecretKey) {}
}

private enum AuthorizationTestError: Error {
    case blocked
}
