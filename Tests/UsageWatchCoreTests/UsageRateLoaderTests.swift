import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Usage rate cache")
struct UsageRateLoaderTests {
    @Test("uses a fresh on-disk rate cache without making a network request")
    func usesFreshCache() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "rates.json")
        try Data(
            #"{"schema_version":1,"fetched_at":"2027-01-15T07:00:00Z","rates":{"gpt-test":{"input_cost":0.1,"output_cost":0.2,"cache_read_cost":0.01,"cache_creation_cost":0.15}}}"#.utf8
        ).write(to: path)
        let transport = FailingRateTransport()
        let loader = UsageRateLoader(cachePath: path, transport: transport)

        let rates = await loader.load(now: Date(timeIntervalSince1970: 1_800_000_000))

        #expect(rates["gpt-test"] == .init(input: 0.1, output: 0.2, cacheRead: 0.01, cacheCreation: 0.15))
        #expect(await transport.requestCount == 0)
    }
}

private actor FailingRateTransport: HTTPTransport {
    private(set) var requestCount = 0

    func data(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        throw ProviderAPIError.invalidResponse
    }
}
