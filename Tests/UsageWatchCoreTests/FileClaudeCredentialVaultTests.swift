import Darwin
import Foundation
import Testing
@testable import UsageWatchCore

@Suite("File Claude credential vault")
struct FileClaudeCredentialVaultTests {
    @Test("round trips a validated profile with private permissions")
    func roundTripsCredential() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let credential = profileCredential(accountUUID: accountUUID)

        try await fixture.vault.save(credential, accountUUID: accountUUID)

        #expect(try await fixture.vault.load(accountUUID: accountUUID) == credential)
        #expect(permissions(at: fixture.directory) == 0o700)
        #expect(permissions(at: fixture.directory.appending(path: "\(accountUUID).json")) == 0o600)
    }

    @Test("rejects traversal and mismatched profile identities")
    func rejectsUnsafeIdentifiers() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"

        await #expect(throws: ClaudeCredentialVaultError.self) {
            try await fixture.vault.save(profileCredential(accountUUID: accountUUID), accountUUID: "../escape")
        }
        await #expect(throws: ClaudeCredentialVaultError.self) {
            try await fixture.vault.save(profileCredential(accountUUID: accountUUID), accountUUID: "bbbbbbbb-0000-4000-8000-000000000002")
        }
    }

    @Test("rejects symbolic-link credential files")
    func rejectsSymbolicLinks() async throws {
        let fixture = try VaultFixture()
        defer { fixture.remove() }
        let accountUUID = "aaaaaaaa-0000-4000-8000-000000000001"
        let outside = fixture.root.appending(path: "outside.json")
        try profileCredential(accountUUID: accountUUID).write(to: outside)
        try FileManager.default.createDirectory(
            at: fixture.directory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: fixture.directory.appending(path: "\(accountUUID).json"),
            withDestinationURL: outside
        )

        await #expect(throws: ClaudeCredentialVaultError.self) {
            _ = try await fixture.vault.load(accountUUID: accountUUID)
        }
    }
}

private final class VaultFixture {
    let root: URL
    let directory: URL
    let vault: FileClaudeCredentialVault

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        directory = root.appending(path: "credentials/claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        vault = FileClaudeCredentialVault(directory: directory)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func profileCredential(accountUUID: String) -> Data {
    Data(
        """
        {"schema_version":1,"account_uuid":"\(accountUUID)","email":"test@example.com","claude_ai_oauth":{"accessToken":"access","refreshToken":"refresh"},"oauth_account":{"accountUuid":"\(accountUUID)","emailAddress":"test@example.com"}}
        """.utf8
    )
}

private func permissions(at path: URL) -> mode_t? {
    guard
        let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
        let number = attributes[.posixPermissions] as? NSNumber
    else {
        return nil
    }
    return mode_t(number.uint16Value)
}
