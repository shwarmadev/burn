import Darwin
import Foundation

public protocol ClaudeCredentialVault: Sendable {
    func load(accountUUID: String) async throws -> Data?
    func save(_ credential: Data, accountUUID: String) async throws
}

public actor FileClaudeCredentialVault: ClaudeCredentialVault {
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory.standardizedFileURL
    }

    public func load(accountUUID: String) throws -> Data? {
        let path = try credentialPath(accountUUID: accountUUID)
        guard FileManager.default.fileExists(atPath: path.path) else {
            return nil
        }
        guard !Self.isSymbolicLink(path) else {
            throw ClaudeCredentialVaultError.unsafePath
        }
        let data = try Data(contentsOf: path, options: [.mappedIfSafe])
        try Self.validate(data, expectedAccountUUID: accountUUID)
        return data
    }

    public func save(_ credential: Data, accountUUID: String) throws {
        let path = try credentialPath(accountUUID: accountUUID)
        try Self.validate(credential, expectedAccountUUID: accountUUID)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        if FileManager.default.fileExists(atPath: path.path), Self.isSymbolicLink(path) {
            throw ClaudeCredentialVaultError.unsafePath
        }

        let temporary = directory.appending(path: ".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try credential.write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )
        guard rename(temporary.path, path.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func credentialPath(accountUUID: String) throws -> URL {
        guard UUID(uuidString: accountUUID) != nil else {
            throw ClaudeCredentialVaultError.invalidAccountUUID
        }
        return directory.appending(path: "\(accountUUID.lowercased()).json")
    }

    private static func validate(_ data: Data, expectedAccountUUID: String) throws {
        guard
            let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            (document["schema_version"] as? NSNumber)?.intValue == 1,
            let accountUUID = document["account_uuid"] as? String,
            accountUUID.caseInsensitiveCompare(expectedAccountUUID) == .orderedSame,
            let oauth = document["claude_ai_oauth"] as? [String: Any],
            let accessToken = oauth["accessToken"] as? String,
            !accessToken.isEmpty,
            let refreshToken = oauth["refreshToken"] as? String,
            !refreshToken.isEmpty,
            let account = document["oauth_account"] as? [String: Any],
            let identityUUID = account["accountUuid"] as? String,
            identityUUID.caseInsensitiveCompare(expectedAccountUUID) == .orderedSame
        else {
            throw ClaudeCredentialVaultError.invalidCredential
        }
    }

    private static func isSymbolicLink(_ path: URL) -> Bool {
        var information = stat()
        guard lstat(path.path, &information) == 0 else {
            return false
        }
        return information.st_mode & S_IFMT == S_IFLNK
    }
}

public enum ClaudeCredentialVaultError: Error, Equatable, Sendable {
    case invalidAccountUUID
    case invalidCredential
    case unsafePath
}
