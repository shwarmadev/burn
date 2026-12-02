import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Process output capture")
struct ProcessOutputCaptureTests {
    @Test("drains output larger than a pipe buffer without deadlocking")
    func drainsLargeOutput() throws {
        let output = try ProcessOutputCapture.run(
            executable: URL(fileURLWithPath: "/usr/bin/jot"),
            arguments: ["-b", "x", "150000"]
        )

        #expect(output.count == 300_000)
    }

    @Test("terminates a command that exceeds its timeout")
    func timesOut() {
        #expect(throws: ProcessOutputCaptureError.timedOut) {
            _ = try ProcessOutputCapture.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.01
            )
        }
    }

    @Test("times out when a descendant inherits the output pipe")
    func timesOutInheritedWriter() {
        #expect(throws: ProcessOutputCaptureError.timedOut) {
            _ = try ProcessOutputCapture.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "(sleep 2) &"],
                timeout: 0.05
            )
        }
    }
}
