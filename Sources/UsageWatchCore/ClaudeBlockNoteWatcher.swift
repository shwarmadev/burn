import Darwin
import Foundation

/// Reacts to new block notes within one tick.
///
/// Deliberately `stat`-polled rather than kqueue-backed: a kqueue on the file dies silently
/// when it is compacted and needs a second watcher on the directory plus re-arm logic, which
/// is more failure modes than a cheap `stat` every few seconds is worth.
public actor ClaudeBlockNoteWatcher {
    private struct Signature: Equatable {
        let size: Int64
        let modified: timespec
        let inode: UInt64

        static func == (lhs: Signature, rhs: Signature) -> Bool {
            lhs.size == rhs.size && lhs.inode == rhs.inode
                && lhs.modified.tv_sec == rhs.modified.tv_sec
                && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        }
    }

    private let path: URL
    private let interval: Duration
    private let react: @Sendable () async -> Bool
    private var task: Task<Void, Never>?
    private var signature: Signature??
    /// Set when the app was too busy to handle a change; the next tick tries again.
    private var pendingReaction = false

    public init(path: URL, interval: Duration = .seconds(5), react: @escaping @Sendable () async -> Bool) {
        self.path = path
        self.interval = interval
        self.react = react
    }

    public func start() {
        guard task == nil else { return }
        let interval = interval
        task = Task { [weak self] in
            while !Task.isCancelled {
                // The owner is gone; nothing left to poll for.
                guard let self else { return }
                await self.tick()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    /// The first tick fires when the file already exists: a block written while the app was
    /// down must still be honoured, which is exactly the restart case this feature exists
    /// for. With no file there is nothing to honour, so launch costs no extra refresh.
    private func tick() async {
        let current = read()
        let changed = signature.map { $0 != current } ?? (current != nil)
        signature = .some(current)
        guard changed || pendingReaction else { return }
        pendingReaction = !(await react())
    }

    private func read() -> Signature? {
        var info = stat()
        guard stat(path.path, &info) == 0 else { return nil }
        return Signature(size: info.st_size, modified: info.st_mtimespec, inode: info.st_ino)
    }
}
