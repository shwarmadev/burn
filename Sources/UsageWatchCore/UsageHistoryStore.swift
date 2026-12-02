import Foundation
import SQLite3
import UsageWatchModels

public struct SourceFileCheckpoint: Equatable, Sendable {
    public let path: String
    public let rootPath: String
    public let provider: UsageProvider
    public let device: UInt64
    public let inode: UInt64
    public let size: Int64
    public let modifiedNanoseconds: Int64
    public let offset: Int64
    public let headLength: Int
    public let headHash: String
    public let parserState: Data?

    public init(
        path: String,
        rootPath: String,
        provider: UsageProvider,
        device: UInt64,
        inode: UInt64,
        size: Int64,
        modifiedNanoseconds: Int64,
        offset: Int64,
        headLength: Int,
        headHash: String,
        parserState: Data?
    ) {
        self.path = path
        self.rootPath = rootPath
        self.provider = provider
        self.device = device
        self.inode = inode
        self.size = size
        self.modifiedNanoseconds = modifiedNanoseconds
        self.offset = offset
        self.headLength = headLength
        self.headHash = headHash
        self.parserState = parserState
    }

    /// Same file, new mount. Used to refresh a checkpoint after a reboot changed the
    /// APFS device number, so the stored value tracks reality without a re-import.
    public func rebound(to device: UInt64) -> SourceFileCheckpoint {
        SourceFileCheckpoint(
            path: path,
            rootPath: rootPath,
            provider: provider,
            device: device,
            inode: inode,
            size: size,
            modifiedNanoseconds: modifiedNanoseconds,
            offset: offset,
            headLength: headLength,
            headHash: headHash,
            parserState: parserState
        )
    }
}

public actor UsageHistoryStore {
    nonisolated(unsafe) private let database: OpaquePointer
    private var activeImportPath: String?

    public init(path: URL) throws {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: path.deletingLastPathComponent().path
        )
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(
            path.path,
            &connection,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard status == SQLITE_OK, let connection else {
            if let connection {
                sqlite3_close(connection)
            }
            throw SQLiteStoreError.openFailed
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: path.path
        )
        database = connection
        do {
            try Self.execute(
                connection,
                sql: """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                CREATE TABLE IF NOT EXISTS usage_records (
                    id INTEGER PRIMARY KEY,
                    source_path TEXT NOT NULL,
                    provider TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    model TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    uncached_input INTEGER NOT NULL,
                    cached_input INTEGER NOT NULL,
                    cache_creation INTEGER NOT NULL,
                    output INTEGER NOT NULL,
                    reasoning INTEGER NOT NULL,
                    reported_cost REAL,
                    priced_cost REAL NOT NULL,
                    cache_savings REAL NOT NULL,
                    unpriced INTEGER NOT NULL,
                    dedupe_key TEXT
                );
                CREATE INDEX IF NOT EXISTS usage_records_timestamp
                    ON usage_records(timestamp);
                CREATE INDEX IF NOT EXISTS usage_records_source
                    ON usage_records(source_path);
                CREATE TABLE IF NOT EXISTS source_files (
                    path TEXT PRIMARY KEY,
                    root_path TEXT NOT NULL,
                    provider TEXT NOT NULL,
                    device INTEGER NOT NULL,
                    inode INTEGER NOT NULL,
                    size INTEGER NOT NULL,
                    modified_nanoseconds INTEGER NOT NULL,
                    offset INTEGER NOT NULL,
                    head_length INTEGER NOT NULL,
                    head_hash TEXT NOT NULL,
                    parser_state BLOB
                );
                """
            )
        } catch {
            sqlite3_close(connection)
            throw error
        }
    }

    deinit {
        sqlite3_close(database)
    }

    public func replaceRecords(
        from sourcePath: String,
        with records: [UsageRecord],
        rates: [String: ModelRate] = [:]
    ) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try withStatement("DELETE FROM usage_records WHERE source_path = ?") { statement in
                try bind(sourcePath, to: 1, in: statement)
                try step(statement)
            }
            try insertRecords(records, sourcePath: sourcePath, rates: rates)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func appendRecords(
        from sourcePath: String,
        with records: [UsageRecord],
        rates: [String: ModelRate] = [:]
    ) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try insertRecords(records, sourcePath: sourcePath, rates: rates)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func checkpoint(for path: String) throws -> SourceFileCheckpoint? {
        try withStatement(
            """
            SELECT root_path, provider, device, inode, size, modified_nanoseconds,
                   offset, head_length, head_hash, parser_state
            FROM source_files WHERE path = ?
            """
        ) { statement in
            try bind(path, to: 1, in: statement)
            guard sqlite3_step(statement) == SQLITE_ROW else {
                return nil
            }
            guard let provider = UsageProvider(rawValue: text(statement, column: 1)) else {
                return nil
            }
            let state: Data?
            if let bytes = sqlite3_column_blob(statement, 9) {
                state = Data(
                    bytes: bytes,
                    count: Int(sqlite3_column_bytes(statement, 9))
                )
            } else {
                state = nil
            }
            return SourceFileCheckpoint(
                path: path,
                rootPath: text(statement, column: 0),
                provider: provider,
                device: UInt64(bitPattern: sqlite3_column_int64(statement, 2)),
                inode: UInt64(bitPattern: sqlite3_column_int64(statement, 3)),
                size: sqlite3_column_int64(statement, 4),
                modifiedNanoseconds: sqlite3_column_int64(statement, 5),
                offset: sqlite3_column_int64(statement, 6),
                headLength: Int(sqlite3_column_int64(statement, 7)),
                headHash: text(statement, column: 8),
                parserState: state
            )
        }
    }

    public func saveCheckpoint(_ checkpoint: SourceFileCheckpoint) throws {
        try upsertCheckpoint(checkpoint)
    }

    public func commitFile(
        _ checkpoint: SourceFileCheckpoint,
        records: [UsageRecord],
        replacingExistingRecords: Bool,
        rates: [String: ModelRate] = [:]
    ) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            if replacingExistingRecords {
                try withStatement("DELETE FROM usage_records WHERE source_path = ?") { statement in
                    try bind(checkpoint.path, to: 1, in: statement)
                    try step(statement)
                }
            }
            try insertRecords(records, sourcePath: checkpoint.path, rates: rates)
            try upsertCheckpoint(checkpoint)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func beginFileImport(sourcePath: String, replacingExistingRecords: Bool) throws {
        guard activeImportPath == nil else {
            throw SQLiteStoreError.operationFailed("A file import is already active")
        }
        try execute("BEGIN IMMEDIATE")
        do {
            if replacingExistingRecords {
                try withStatement("DELETE FROM usage_records WHERE source_path = ?") { statement in
                    try bind(sourcePath, to: 1, in: statement)
                    try step(statement)
                }
            }
            activeImportPath = sourcePath
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func appendFileImport(
        sourcePath: String,
        records: [UsageRecord],
        rates: [String: ModelRate]
    ) throws {
        guard activeImportPath == sourcePath else {
            throw SQLiteStoreError.operationFailed("No matching file import is active")
        }
        try insertRecords(records, sourcePath: sourcePath, rates: rates)
    }

    func finishFileImport(_ checkpoint: SourceFileCheckpoint) throws {
        guard activeImportPath == checkpoint.path else {
            throw SQLiteStoreError.operationFailed("No matching file import is active")
        }
        do {
            try upsertCheckpoint(checkpoint)
            try execute("COMMIT")
            activeImportPath = nil
        } catch {
            try? execute("ROLLBACK")
            activeImportPath = nil
            throw error
        }
    }

    func cancelFileImport() {
        guard activeImportPath != nil else { return }
        try? execute("ROLLBACK")
        activeImportPath = nil
    }

    private func upsertCheckpoint(_ checkpoint: SourceFileCheckpoint) throws {
        let sql = """
            INSERT INTO source_files (
                path, root_path, provider, device, inode, size,
                modified_nanoseconds, offset, head_length, head_hash, parser_state
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                root_path=excluded.root_path,
                provider=excluded.provider,
                device=excluded.device,
                inode=excluded.inode,
                size=excluded.size,
                modified_nanoseconds=excluded.modified_nanoseconds,
                offset=excluded.offset,
                head_length=excluded.head_length,
                head_hash=excluded.head_hash,
                parser_state=excluded.parser_state
            """
        try withStatement(sql) { statement in
            try bind(checkpoint.path, to: 1, in: statement)
            try bind(checkpoint.rootPath, to: 2, in: statement)
            try bind(checkpoint.provider.rawValue, to: 3, in: statement)
            sqlite3_bind_int64(statement, 4, Int64(bitPattern: checkpoint.device))
            sqlite3_bind_int64(statement, 5, Int64(bitPattern: checkpoint.inode))
            sqlite3_bind_int64(statement, 6, checkpoint.size)
            sqlite3_bind_int64(statement, 7, checkpoint.modifiedNanoseconds)
            sqlite3_bind_int64(statement, 8, checkpoint.offset)
            sqlite3_bind_int64(statement, 9, Int64(checkpoint.headLength))
            try bind(checkpoint.headHash, to: 10, in: statement)
            if let state = checkpoint.parserState {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                _ = state.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, 11, bytes.baseAddress, Int32(bytes.count), transient)
                }
            } else {
                sqlite3_bind_null(statement, 11)
            }
            try step(statement)
        }
    }

    public func removeSources(under rootPath: String, except retainedPaths: Set<String>) throws {
        var storedPaths: [String] = []
        try withStatement("SELECT path FROM source_files WHERE root_path = ?") { statement in
            try bind(rootPath, to: 1, in: statement)
            while sqlite3_step(statement) == SQLITE_ROW {
                storedPaths.append(text(statement, column: 0))
            }
        }
        let removedPaths = storedPaths.filter { !retainedPaths.contains($0) }
        guard !removedPaths.isEmpty else {
            return
        }
        try execute("BEGIN IMMEDIATE")
        do {
            for path in removedPaths {
                try withStatement("DELETE FROM usage_records WHERE source_path = ?") { statement in
                    try bind(path, to: 1, in: statement)
                    try step(statement)
                }
                try withStatement("DELETE FROM source_files WHERE path = ?") { statement in
                    try bind(path, to: 1, in: statement)
                    try step(statement)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func pruneRecords(before cutoff: Date) throws {
        try withStatement("DELETE FROM usage_records WHERE timestamp < ?") { statement in
            sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
            try step(statement)
        }
    }

    public func recordCount() throws -> Int {
        try withStatement("SELECT COUNT(*) FROM usage_records") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else {
                return 0
            }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    public func reprice(using rates: [String: ModelRate]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try withStatement(
                """
                SELECT id, model, uncached_input, cached_input,
                       cache_creation, output, reasoning, reported_cost
                FROM usage_records
                """
            ) { select in
                try withStatement(
                    """
                    UPDATE usage_records
                    SET priced_cost = ?, cache_savings = ?, unpriced = ?
                    WHERE id = ?
                    """
                ) { update in
                    while sqlite3_step(select) == SQLITE_ROW {
                        let id = sqlite3_column_int64(select, 0)
                        let model = text(select, column: 1)
                        let tokens = TokenTotals(
                            uncachedInput: sqlite3_column_int64(select, 2),
                            cachedInput: sqlite3_column_int64(select, 3),
                            cacheCreation: sqlite3_column_int64(select, 4),
                            output: sqlite3_column_int64(select, 5),
                            reasoning: sqlite3_column_int64(select, 6)
                        )
                        let reported = sqlite3_column_type(select, 7) == SQLITE_NULL
                            ? nil
                            : sqlite3_column_double(select, 7)
                        let rate = UsageRateTable.rate(in: rates, model: model)
                        let priced = UsagePricer.price(
                            tokens: tokens,
                            rate: rate,
                            providerReportedCost: reported
                        )
                        sqlite3_reset(update)
                        sqlite3_clear_bindings(update)
                        sqlite3_bind_double(update, 1, priced.costUSD)
                        sqlite3_bind_double(
                            update,
                            2,
                            UsagePricer.cacheSavings(tokens: tokens, rate: rate)
                        )
                        sqlite3_bind_int(update, 3, priced.source == .unpriced ? 1 : 0)
                        sqlite3_bind_int64(update, 4, id)
                        try step(update)
                    }
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func insertRecords(
        _ records: [UsageRecord],
        sourcePath: String,
        rates: [String: ModelRate]
    ) throws {
        let insert = """
            INSERT INTO usage_records (
                source_path, provider, timestamp, model, session_id,
                uncached_input, cached_input, cache_creation, output, reasoning,
                reported_cost, priced_cost, cache_savings, unpriced, dedupe_key
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        try withStatement(insert) { statement in
            for record in records {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let rate = UsageRateTable.rate(in: rates, model: record.model)
                let priced = UsagePricer.price(
                    tokens: record.tokens,
                    rate: rate,
                    providerReportedCost: record.reportedCostUSD
                )
                try bind(sourcePath, to: 1, in: statement)
                try bind(record.provider.rawValue, to: 2, in: statement)
                sqlite3_bind_double(statement, 3, record.timestamp.timeIntervalSince1970)
                try bind(record.model, to: 4, in: statement)
                try bind(record.sessionID, to: 5, in: statement)
                sqlite3_bind_int64(statement, 6, record.tokens.uncachedInput)
                sqlite3_bind_int64(statement, 7, record.tokens.cachedInput)
                sqlite3_bind_int64(statement, 8, record.tokens.cacheCreation)
                sqlite3_bind_int64(statement, 9, record.tokens.output)
                sqlite3_bind_int64(statement, 10, record.tokens.reasoning)
                if let cost = record.reportedCostUSD {
                    sqlite3_bind_double(statement, 11, cost)
                } else {
                    sqlite3_bind_null(statement, 11)
                }
                sqlite3_bind_double(statement, 12, priced.costUSD)
                sqlite3_bind_double(
                    statement,
                    13,
                    UsagePricer.cacheSavings(tokens: record.tokens, rate: rate)
                )
                sqlite3_bind_int(statement, 14, priced.source == .unpriced ? 1 : 0)
                if let key = record.dedupeKey {
                    try bind(key, to: 15, in: statement)
                } else {
                    sqlite3_bind_null(statement, 15)
                }
                try step(statement)
            }
        }
    }

    public func summary(now: Date, timeZone: TimeZone) throws -> UsageHistorySummary {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -29, to: today)!
        let end = calendar.date(byAdding: .day, value: 1, to: today)!
        let recordsSQL = """
            WITH ranked_duplicates AS (
                SELECT provider, timestamp, model, session_id,
                       uncached_input, cached_input, cache_creation, output, reasoning,
                       priced_cost, cache_savings, unpriced,
                       ROW_NUMBER() OVER (
                           PARTITION BY provider, dedupe_key ORDER BY id
                       ) AS duplicate_rank
                FROM usage_records
                WHERE timestamp >= :start AND timestamp < :end
                  AND dedupe_key IS NOT NULL
            ), accepted AS (
                SELECT provider, timestamp, model, session_id,
                       uncached_input, cached_input, cache_creation, output, reasoning,
                       priced_cost, cache_savings, unpriced
                FROM usage_records
                WHERE timestamp >= :start AND timestamp < :end
                  AND dedupe_key IS NULL
                UNION ALL
                SELECT provider, timestamp, model, session_id,
                       uncached_input, cached_input, cache_creation, output, reasoning,
                       priced_cost, cache_savings, unpriced
                FROM ranked_duplicates
                WHERE duplicate_rank = 1
            )
            SELECT provider, timestamp, model, session_id,
                   uncached_input, cached_input, cache_creation, output, reasoning,
                   priced_cost, cache_savings, unpriced
            FROM accepted
            """
        var totalCost = 0.0
        var unpriced = 0
        var totals = TokenTotals()
        var cacheSavings = 0.0
        var sessions: Set<String> = []
        var providerValues: [UsageProvider: ProviderAccumulator] = [:]
        var modelValues: [ModelKey: ModelAccumulator] = [:]
        var dailyValues: [DailyKey: DailyAccumulator] = [:]
        try withRangeStatement(recordsSQL, start: start, end: end) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                guard
                    let provider = UsageProvider(rawValue: text(statement, column: 0))
                else {
                    continue
                }
                let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                let model = text(statement, column: 2)
                let sessionID = text(statement, column: 3)
                let recordTokens = TokenTotals(
                    uncachedInput: sqlite3_column_int64(statement, 4),
                    cachedInput: sqlite3_column_int64(statement, 5),
                    cacheCreation: sqlite3_column_int64(statement, 6),
                    output: sqlite3_column_int64(statement, 7),
                    reasoning: sqlite3_column_int64(statement, 8)
                )
                let cost = sqlite3_column_double(statement, 9)
                let savings = sqlite3_column_double(statement, 10)
                totalCost += cost
                unpriced += Int(sqlite3_column_int(statement, 11))
                totals = totals + recordTokens
                cacheSavings += savings
                if !sessionID.isEmpty {
                    sessions.insert("\(provider.rawValue)\u{0}\(sessionID)")
                }
                var providerValue = providerValues[provider] ?? ProviderAccumulator()
                providerValue.costUSD += cost
                providerValue.tokens += recordTokens.processed
                if !sessionID.isEmpty {
                    providerValue.sessions.insert(sessionID)
                }
                providerValues[provider] = providerValue
                let modelKey = ModelKey(provider: provider, model: model)
                var modelValue = modelValues[modelKey] ?? ModelAccumulator()
                modelValue.costUSD += cost
                modelValue.tokens += recordTokens.processed
                modelValues[modelKey] = modelValue
                let day = Self.dayString(for: timestamp, calendar: calendar)
                let dailyKey = DailyKey(day: day, provider: provider)
                var dailyValue = dailyValues[dailyKey] ?? DailyAccumulator()
                dailyValue.costUSD += cost
                dailyValue.tokens += recordTokens.processed
                dailyValues[dailyKey] = dailyValue
            }
        }
        let providers = providerValues.map { provider, value in
            ProviderUsageSummary(
                provider: provider,
                costUSD: value.costUSD,
                sessions: value.sessions.count,
                tokens: value.tokens
            )
        }.sorted { $0.provider.rawValue < $1.provider.rawValue }
        var models: [ModelUsageSummary] = []
        for (key, value) in modelValues {
            models.append(ModelUsageSummary(
                provider: key.provider,
                model: key.model,
                costUSD: value.costUSD,
                tokens: value.tokens
            ))
        }
        models.sort {
            $0.costUSD == $1.costUSD ? $0.model < $1.model : $0.costUSD > $1.costUSD
        }
        let dailyCosts = (0..<30).flatMap { offset in
            let day = calendar.date(byAdding: .day, value: offset, to: start)!
            let key = Self.dayString(for: day, calendar: calendar)
            return [UsageProvider.claude, .codex].map { provider in
                let value = dailyValues[DailyKey(day: key, provider: provider)]
                return DailyUsageCost(
                    day: key,
                    provider: provider,
                    costUSD: value?.costUSD ?? 0,
                    tokens: value?.tokens ?? 0
                )
            }
        }
        return UsageHistorySummary(
            totalCostUSD: totalCost,
            sessions: sessions.count,
            unpricedRecords: unpriced,
            totals: totals,
            cacheSavingsUSD: cacheSavings,
            providers: providers,
            dailyCosts: dailyCosts,
            models: Array(models.prefix(5))
        )
    }

    private static func dayString(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    private func withRangeStatement<Result>(
        _ sql: String,
        start: Date,
        end: Date,
        operation: (OpaquePointer) throws -> Result
    ) throws -> Result {
        try withStatement(sql) { statement in
            sqlite3_bind_double(
                statement,
                sqlite3_bind_parameter_index(statement, ":start"),
                start.timeIntervalSince1970
            )
            sqlite3_bind_double(
                statement,
                sqlite3_bind_parameter_index(statement, ":end"),
                end.timeIntervalSince1970
            )
            return try operation(statement)
        }
    }

    private func execute(_ sql: String) throws {
        try Self.execute(database, sql: sql)
    }

    private static func execute(_ database: OpaquePointer, sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(database, sql, nil, nil, &message)
        guard status == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "SQLite operation failed"
            sqlite3_free(message)
            throw SQLiteStoreError.operationFailed(detail)
        }
    }

    private func withStatement<Result>(
        _ sql: String,
        operation: (OpaquePointer) throws -> Result
    ) throws -> Result {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw databaseError()
        }
        defer { sqlite3_finalize(statement) }
        return try operation(statement)
    }

    private func bind(_ value: String, to index: Int32, in statement: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, index, value, -1, transient) == SQLITE_OK else {
            throw databaseError()
        }
    }

    private func step(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw databaseError()
        }
    }

    private func databaseError() -> SQLiteStoreError {
        SQLiteStoreError.operationFailed(String(cString: sqlite3_errmsg(database)))
    }
}

private struct ProviderAccumulator {
    var costUSD = 0.0
    var sessions: Set<String> = []
    var tokens: Int64 = 0
}

private struct ModelKey: Hashable {
    let provider: UsageProvider
    let model: String
}

private struct DailyKey: Hashable {
    let day: String
    let provider: UsageProvider
}

private struct DailyAccumulator {
    var costUSD = 0.0
    var tokens: Int64 = 0
}

private struct ModelAccumulator {
    var costUSD = 0.0
    var tokens: Int64 = 0
}

private func text(_ statement: OpaquePointer, column: Int32) -> String {
    guard let value = sqlite3_column_text(statement, column) else {
        return ""
    }
    return String(cString: value)
}

public enum SQLiteStoreError: Error, Equatable, Sendable {
    case openFailed
    case operationFailed(String)
}
