import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Single watcher ownership")
struct ApplicationLockTests {
    @Test("only one app instance can own the watcher lock")
    func preventsConcurrentOwners() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "app.lock")

        let first = try ApplicationLock.acquire(at: path)
        #expect(throws: ApplicationLockError.self) {
            _ = try ApplicationLock.acquire(at: path)
        }

        first.release()
        let replacement = try ApplicationLock.acquire(at: path)
        replacement.release()
    }
}
