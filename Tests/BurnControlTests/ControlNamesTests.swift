// ControlNames holds the labels an entry point may word its own way. The host-update verb is
// always `update-host`. A private entry's own labels are pinned in its own package.
import Foundation
import Testing
@testable import BurnControl

@Suite struct ControlNamesTests {
    /// What the queue's encoder writes for the host update.
    static let requestJSON = """
        {
          "action" : "update-host",
          "createdAt" : "2027-01-15T08:00:00Z",
          "id" : "r1"
        }
        """
    static let request = ControlRequest(id: "r1", action: .updateHost, createdAt: Date(timeIntervalSince1970: 1_800_000_000))

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "burn-names-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func publicDefaultsAreNeutral() throws {
        #expect(try ControlCommandLine.request(from: ["update-host"])?.action == .updateHost)
        #expect(ControlCommandLine.usage().hasSuffix("burn-control prepare-claude|recheck-codex-sessions|update-host|refresh"))

        let queue = ControlQueue(directory: try scratch())
        try queue.submit(Self.request)
        let written = String(decoding: try Data(contentsOf: queue.requests.appending(path: "r1.json")), as: UTF8.self)
        #expect(written == Self.requestJSON)
        #expect(queue.claim() == [Self.request])

        let status = ControlGoldenTests.status(restartStatus: "Restarting.", codexSessions: nil, busy: true)
        #expect(StatusText.render(status, now: ControlGoldenTests.now).contains("\nHost: Restarting.\n"))

        // That the public words never use the owner's is checked in the owner's package.
        let words = [ControlNames.public.restartStatusLabel,
                     ControlNames.public.codexSessions, ControlNames.public.updateHostUnavailable, ControlCommandLine.usage()]
        for word in words {
            #expect(!word.contains("the box"))
        }
    }
}
