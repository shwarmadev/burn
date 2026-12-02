import Foundation

/// One Codex credential write, as seen by an observer that needs to react to it (for example by
/// refreshing sessions that still hold the old login). Opaque to the services that write
/// credentials: they only pass it back. Every handle gets a fresh random generation and there is
/// no way to build one for a chosen generation, so a caller cannot commit or cancel another
/// caller's change.
public struct CodexCredentialChangeHandle: Hashable, Sendable {
    public let generation: UUID

    public init() {
        generation = UUID()
    }
}

/// Wraps every Codex credential write in prepare, then commit or cancel. CodexAccountService and
/// ProviderAuthenticator call it; nil means nothing observes credential changes.
public protocol CodexCredentialChangeRecording: Sendable {
    func prepareCredentialChange() async throws -> CodexCredentialChangeHandle
    func commitCredentialChange(_ change: CodexCredentialChangeHandle) async
    func cancelCredentialChange(_ change: CodexCredentialChangeHandle) async throws
}
