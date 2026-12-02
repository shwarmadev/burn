import CryptoKit
import Darwin
import Foundation
import UsageWatchModels

public struct UsageIndexDiagnostics: Equatable, Sendable {
    public var scannedFiles: Int
    public var reusedFiles: Int
    public var bytesRead: Int64
    public var unavailableRoots: Int
    public var maximumReadBufferBytes: Int
    public var maximumRecordBatchCount: Int

    public init(
        scannedFiles: Int = 0,
        reusedFiles: Int = 0,
        bytesRead: Int64 = 0,
        unavailableRoots: Int = 0,
        maximumReadBufferBytes: Int = 0,
        maximumRecordBatchCount: Int = 0
    ) {
        self.scannedFiles = scannedFiles
        self.reusedFiles = reusedFiles
        self.bytesRead = bytesRead
        self.unavailableRoots = unavailableRoots
        self.maximumReadBufferBytes = maximumReadBufferBytes
        self.maximumRecordBatchCount = maximumRecordBatchCount
    }
}

public struct UsageIndexResult: Equatable, Sendable {
    public let summary: UsageHistorySummary
    public let diagnostics: UsageIndexDiagnostics
}

public actor UsageHistoryIndexer {
    private static let assistantMarker = Array("\"assistant\"".utf8)
    private static let sessionMetadataMarker = Array("\"session_meta\"".utf8)
    private static let turnContextMarker = Array("\"turn_context\"".utf8)
    private static let tokenCountMarker = Array("\"token_count\"".utf8)

    /// Default ceiling on a single buffered JSONL line. Transcripts are newline-delimited but
    /// a line is not bounded: Codex tool output reaches tens of megabytes. A line past this is
    /// consumed and skipped so one pathological line can never balloon the app's memory. The
    /// largest line observed across ~21 GB of real transcripts is 36 MB, so nothing that
    /// carries usage is dropped in practice. The read buffer peaks at roughly twice this,
    /// because the overflow is detected after the chunk that crosses the line.
    public static let defaultMaximumLineBytes = 64 * 1_024 * 1_024

    /// Read granularity. Kept small so the buffer stays close to one line's worth of bytes.
    private static let readChunkBytes = 64 * 1_024

    /// Records written to SQLite per statement batch.
    private static let recordBatchSize = 500

    private let store: UsageHistoryStore
    private let claudeRoots: [URL]
    private let codexRoots: [URL]
    private let rates: [String: ModelRate]
    private let maximumLineBytes: Int

    public init(
        store: UsageHistoryStore,
        claudeRoots: [URL],
        codexRoots: [URL],
        rates: [String: ModelRate] = [:],
        maximumLineBytes: Int = UsageHistoryIndexer.defaultMaximumLineBytes
    ) {
        self.store = store
        self.claudeRoots = claudeRoots
        self.codexRoots = codexRoots
        self.rates = rates
        self.maximumLineBytes = max(maximumLineBytes, Self.readChunkBytes)
    }

    public func refresh(now: Date, timeZone: TimeZone) async throws -> UsageIndexResult {
        var diagnostics = UsageIndexDiagnostics()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let retentionStart = calendar.date(byAdding: .day, value: -29, to: today)!
        for (provider, roots) in [
            (UsageProvider.claude, claudeRoots),
            (.codex, codexRoots),
        ] {
            for root in roots {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    diagnostics.unavailableRoots += 1
                    continue
                }
                let resolvedRoot = root.resolvingSymlinksInPath().path
                var seenPaths: Set<String> = []
                let files = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
                while let file = files?.nextObject() as? URL {
                    guard file.pathExtension == "jsonl" else {
                        continue
                    }
                    let values = try file.resourceValues(forKeys: [.contentModificationDateKey])
                    if let modified = values.contentModificationDate, modified < retentionStart {
                        continue
                    }
                    let resolvedPath = file.resolvingSymlinksInPath().path
                    seenPaths.insert(resolvedPath)
                    let identity = try fileIdentity(at: file)
                    let previous = try await store.checkpoint(for: resolvedPath)
                    let headMatches = try previous.map {
                        try headHash(of: file, length: $0.headLength) == $0.headHash
                    } ?? false
                    // Identity is inode + size + mtime + head hash. The device number is
                    // deliberately NOT compared: APFS assigns st_dev at mount time, so it
                    // changes on every reboot. Comparing it missed every checkpoint after a
                    // restart and re-imported all ~21 GB of transcripts at once. The stored
                    // device is refreshed below so the column stays truthful.
                    if let previous,
                       previous.provider == provider,
                       previous.inode == identity.inode,
                       previous.size == identity.size,
                       previous.modifiedNanoseconds == identity.modifiedNanoseconds,
                       headMatches {
                        diagnostics.reusedFiles += 1
                        if previous.device != identity.device {
                            try await store.saveCheckpoint(previous.rebound(to: identity.device))
                        }
                        continue
                    }
                    let canAppend = previous.map {
                        $0.provider == provider
                            && $0.inode == identity.inode
                            && identity.size >= $0.size
                            && $0.offset >= 0
                            && $0.offset <= $0.size
                            && headMatches
                    } ?? false
                    let startOffset = canAppend ? previous?.offset ?? 0 : 0
                    let parsed = try await importFile(
                        file: file,
                        from: startOffset,
                        provider: provider,
                        codexState: canAppend ? previous?.parserState : nil,
                        sourcePath: resolvedPath,
                        rootPath: resolvedRoot,
                        identity: identity,
                        replacingExistingRecords: !canAppend
                    )
                    diagnostics.scannedFiles += 1
                    diagnostics.bytesRead += parsed.bytesRead
                    diagnostics.maximumReadBufferBytes = max(
                        diagnostics.maximumReadBufferBytes,
                        parsed.maximumBufferBytes
                    )
                    diagnostics.maximumRecordBatchCount = max(
                        diagnostics.maximumRecordBatchCount,
                        parsed.maximumRecordBatchCount
                    )
                }
                try await store.removeSources(under: resolvedRoot, except: seenPaths)
            }
        }
        try await store.pruneRecords(before: retentionStart)
        return UsageIndexResult(
            summary: try await store.summary(now: now, timeZone: timeZone),
            diagnostics: diagnostics
        )
    }

    private func importFile(
        file: URL,
        from offset: Int64,
        provider: UsageProvider,
        codexState: Data?,
        sourcePath: String,
        rootPath: String,
        identity: FileIdentity,
        replacingExistingRecords: Bool
    ) async throws -> FileImportDiagnostics {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        var buffer: [UInt8] = []
        var batch: [UsageRecord] = []
        batch.reserveCapacity(Self.recordBatchSize)
        var consumedBytes = 0
        var bytesRead: Int64 = 0
        var maximumBufferBytes = 0
        var maximumRecordBatchCount = 0
        let state = codexState.flatMap { try? JSONDecoder().decode(CodexTranscriptParser.State.self, from: $0) }
        var parser = CodexTranscriptParser(state: state ?? .init())
        try await store.beginFileImport(
            sourcePath: sourcePath,
            replacingExistingRecords: replacingExistingRecords
        )
        do {
            let totalBytes = max(0, identity.size - offset)
            // Index in `buffer` where the line currently being assembled starts.
            var pendingLineStart = 0
            // Index in `buffer` already searched for a newline. Never search the same byte
            // twice: rescanning the whole buffer on every chunk made this quadratic in line
            // length, and Codex routinely writes lines of tens of megabytes.
            var scanned = 0
            // Bytes of an over-long line that were dropped without parsing.
            var skippedLineBytes = 0
            var skippingLine = false
            while bytesRead < totalBytes {
                let requested = min(Self.readChunkBytes, Int(totalBytes - bytesRead))
                let chunkCount = try autoreleasepool { () -> Int in
                    guard let chunk = try handle.read(upToCount: requested), !chunk.isEmpty else {
                        return 0
                    }
                    chunk.withUnsafeBytes { buffer.append(contentsOf: $0) }
                    return chunk.count
                }
                guard chunkCount > 0 else {
                    break
                }
                bytesRead += Int64(chunkCount)
                maximumBufferBytes = max(maximumBufferBytes, buffer.count)
                while let newline = Self.newlineIndex(
                    in: buffer,
                    from: max(scanned, pendingLineStart)
                ) {
                    scanned = newline + 1
                    consumedBytes += skippedLineBytes + (newline - pendingLineStart) + 1
                    if skippingLine {
                        skippingLine = false
                        skippedLineBytes = 0
                    } else {
                        let record: UsageRecord? = autoreleasepool {
                            let line = buffer[pendingLineStart..<newline]
                            guard Self.mayContainUsage(line, provider: provider) else {
                                return nil
                            }
                            let text = String(decoding: line, as: UTF8.self)
                            switch provider {
                            case .claude:
                                return TranscriptParser.parseClaudeLine(text)
                            case .codex:
                                return parser.parse(text)
                            }
                        }
                        if let record {
                            batch.append(record)
                            maximumRecordBatchCount = max(maximumRecordBatchCount, batch.count)
                        }
                        if batch.count == Self.recordBatchSize {
                            try await store.appendFileImport(
                                sourcePath: sourcePath,
                                records: batch,
                                rates: rates
                            )
                            batch.removeAll(keepingCapacity: true)
                        }
                    }
                    pendingLineStart = newline + 1
                }
                scanned = buffer.count
                if skippingLine {
                    // Still inside an over-long line: keep consuming, keep nothing.
                    skippedLineBytes += buffer.count
                    buffer.removeAll(keepingCapacity: false)
                    pendingLineStart = 0
                    scanned = 0
                } else if buffer.count - pendingLineStart > maximumLineBytes {
                    skippingLine = true
                    skippedLineBytes = buffer.count - pendingLineStart
                    buffer.removeAll(keepingCapacity: false)
                    pendingLineStart = 0
                    scanned = 0
                } else if pendingLineStart > 0 {
                    buffer.removeFirst(pendingLineStart)
                    scanned -= pendingLineStart
                    pendingLineStart = 0
                }
                // Let the rest of the app run. A full re-index walks tens of gigabytes and
                // must never hold a core long enough to stall the UI.
                await Task.yield()
            }
            if !batch.isEmpty {
                try await store.appendFileImport(
                    sourcePath: sourcePath,
                    records: batch,
                    rates: rates
                )
            }
            let headLength = min(Int(identity.size), 4_096)
            let checkpoint = SourceFileCheckpoint(
                path: sourcePath,
                rootPath: rootPath,
                provider: provider,
                device: identity.device,
                inode: identity.inode,
                size: identity.size,
                modifiedNanoseconds: identity.modifiedNanoseconds,
                offset: offset + Int64(consumedBytes),
                headLength: headLength,
                headHash: try headHash(of: file, length: headLength),
                parserState: provider == .codex ? try? JSONEncoder().encode(parser.state) : nil
            )
            try await store.finishFileImport(checkpoint)
        } catch {
            await store.cancelFileImport()
            throw error
        }
        return FileImportDiagnostics(
            bytesRead: bytesRead,
            maximumBufferBytes: maximumBufferBytes,
            maximumRecordBatchCount: maximumRecordBatchCount
        )
    }

    private static func mayContainUsage(_ line: ArraySlice<UInt8>, provider: UsageProvider) -> Bool {
        switch provider {
        case .claude:
            contains(line, assistantMarker)
        case .codex:
            contains(line, sessionMetadataMarker)
                || contains(line, turnContextMarker)
                || contains(line, tokenCountMarker)
        }
    }

    /// `memmem` over the raw bytes. `Data.range(of:)` walks the line through Data's generic
    /// Collection conformance one byte at a time, which dominated CPU on large transcripts.
    private static func contains(_ line: ArraySlice<UInt8>, _ marker: [UInt8]) -> Bool {
        guard !marker.isEmpty, line.count >= marker.count else {
            return false
        }
        return line.withUnsafeBytes { haystack in
            marker.withUnsafeBytes { needle in
                guard let base = haystack.baseAddress, let target = needle.baseAddress else {
                    return false
                }
                return memmem(base, haystack.count, target, needle.count) != nil
            }
        }
    }

    /// Index of the next newline at or after `start`, via `memchr`.
    private static func newlineIndex(in bytes: [UInt8], from start: Int) -> Int? {
        guard start < bytes.count else {
            return nil
        }
        return bytes.withUnsafeBytes { raw -> Int? in
            guard let base = raw.baseAddress else {
                return nil
            }
            guard let hit = memchr(base + start, 0x0A, bytes.count - start) else {
                return nil
            }
            return UnsafeRawPointer(hit) - base
        }
    }

    private func headHash(of file: URL, length: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: length) ?? Data()
        guard data.count == length else {
            return ""
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func fileIdentity(at file: URL) throws -> FileIdentity {
        var value = stat()
        guard lstat(file.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return FileIdentity(
            device: UInt64(value.st_dev),
            inode: UInt64(value.st_ino),
            size: Int64(value.st_size),
            modifiedNanoseconds: Int64(value.st_mtimespec.tv_sec) * 1_000_000_000
                + Int64(value.st_mtimespec.tv_nsec)
        )
    }
}

private struct FileImportDiagnostics {
    let bytesRead: Int64
    let maximumBufferBytes: Int
    let maximumRecordBatchCount: Int
}

private struct FileIdentity {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modifiedNanoseconds: Int64
}
