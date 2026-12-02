import Darwin
import Foundation

public final class ApplicationLock: @unchecked Sendable {
    private let stateLock = NSLock()
    private var descriptor: Int32?

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    public static func acquire(at path: URL) throws -> ApplicationLock {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(path.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw ApplicationLockError.unavailable
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            if errno == EWOULDBLOCK {
                throw ApplicationLockError.alreadyRunning
            }
            throw ApplicationLockError.unavailable
        }
        return ApplicationLock(descriptor: descriptor)
    }

    public func release() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let descriptor else {
            return
        }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        self.descriptor = nil
    }
}

public enum ApplicationLockError: Error {
    case alreadyRunning
    case unavailable
}
