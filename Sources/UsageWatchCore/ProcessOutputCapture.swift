import Darwin
import Dispatch
import Foundation

public enum ProcessOutputCapture {
    public static func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval? = nil
    ) throws -> Data {
        let process = Process()
        let output = Pipe()
        let completion = DispatchSemaphore(value: 0)
        let drainCompletion = DispatchSemaphore(value: 0)
        let captured = CapturedData()
        let deadline = timeout.map { DispatchTime.now() + $0 }
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in completion.signal() }
        try process.run()
        try? output.fileHandleForWriting.close()

        // Foundation's blocking FileHandle read can raise an Objective-C exception if
        // another thread closes it. A nonblocking POSIX reader can instead be cancelled
        // and joined before the descriptor is closed.
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let readError = errno
            terminate(process)
            throw ProcessOutputCaptureError.outputReadFailed(readError)
        }
        DispatchQueue.global(qos: .utility).async {
            drain(descriptor: descriptor, into: captured)
            drainCompletion.signal()
        }
        let processTimedOut: Bool
        if let deadline {
            processTimedOut = completion.wait(timeout: deadline) == .timedOut
        } else {
            completion.wait()
            processTimedOut = false
        }
        if processTimedOut {
            terminate(process)
        }

        let drainTimedOut: Bool
        if let deadline {
            drainTimedOut = drainCompletion.wait(timeout: deadline) == .timedOut
        } else {
            drainCompletion.wait()
            drainTimedOut = false
        }
        if drainTimedOut {
            captured.cancel()
            drainCompletion.wait()
        }
        try? output.fileHandleForReading.close()

        guard !processTimedOut, !drainTimedOut else {
            throw ProcessOutputCaptureError.timedOut
        }
        if let readError = captured.readError {
            throw ProcessOutputCaptureError.outputReadFailed(readError)
        }
        guard process.terminationStatus == 0 else {
            throw ProcessOutputCaptureError.unsuccessfulExit(process.terminationStatus)
        }
        return captured.value
    }

    private static func drain(descriptor: Int32, into captured: CapturedData) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while !captured.isCancelled {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                captured.append(buffer, count: count)
                continue
            }
            if count == 0 { return }
            if errno == EINTR { continue }
            if errno != EAGAIN, errno != EWOULDBLOCK {
                captured.fail(errno)
                return
            }
            var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            _ = Darwin.poll(&descriptorState, 1, 50)
        }
    }

    private static func terminate(_ process: Process) {
        if process.isRunning {
            process.terminate()
            let terminationDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning, Date() < terminationDeadline {
                usleep(10_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
    }
}

public enum ProcessOutputCaptureError: Error, Equatable, Sendable {
    case unsuccessfulExit(Int32)
    case timedOut
    case outputReadFailed(Int32)
}

private final class CapturedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var cancelled = false
    private var errorCode: Int32?

    var value: Data {
        lock.withLock { data }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    var readError: Int32? {
        lock.withLock { errorCode }
    }

    func append(_ bytes: [UInt8], count: Int) {
        lock.withLock { data.append(bytes, count: count) }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    func fail(_ errorCode: Int32) {
        lock.withLock { self.errorCode = errorCode }
    }
}
