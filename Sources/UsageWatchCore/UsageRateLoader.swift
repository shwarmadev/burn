import Darwin
import Foundation

public actor UsageRateLoader {
    private static let ratesURL = URL(
        string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
    )!

    private let cachePath: URL
    private let transport: any HTTPTransport

    public init(
        cachePath: URL,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.cachePath = cachePath
        self.transport = transport
    }

    public func load(now: Date) async -> [String: ModelRate] {
        let cache = loadCache()
        if let cache, now.timeIntervalSince(cache.fetchedAt) < 86_400 {
            return cache.rates
        }
        do {
            var request = URLRequest(url: Self.ratesURL, timeoutInterval: 5)
            request.setValue("claude-plan-watch/1.0", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await transport.data(for: request)
            guard (200..<300).contains(response.statusCode) else {
                return cache?.rates ?? [:]
            }
            let rates = try UsageRateTable.parse(data)
            guard !rates.isEmpty else {
                return cache?.rates ?? [:]
            }
            try save(RateCache(fetchedAt: now, rates: rates))
            return rates
        } catch {
            return cache?.rates ?? [:]
        }
    }

    private func loadCache() -> RateCache? {
        guard
            let data = try? Data(contentsOf: cachePath),
            let stored = try? JSONDecoder().decode(StoredRateCache.self, from: data),
            stored.schemaVersion == 1,
            let fetchedAt = Self.parseDate(stored.fetchedAt)
        else {
            return nil
        }
        return RateCache(fetchedAt: fetchedAt, rates: stored.rates)
    }

    private func save(_ cache: RateCache) throws {
        let directory = cachePath.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = directory.appending(path: ".rates.\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try JSONEncoder().encode(StoredRateCache(
            schemaVersion: 1,
            fetchedAt: formatter.string(from: cache.fetchedAt),
            rates: cache.rates
        )).write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: temporary.path
        )
        if rename(temporary.path, cachePath.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

private struct RateCache {
    let fetchedAt: Date
    let rates: [String: ModelRate]
}

private struct StoredRateCache: Codable {
    let schemaVersion: Int
    let fetchedAt: String
    let rates: [String: ModelRate]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case fetchedAt = "fetched_at"
        case rates
    }
}
