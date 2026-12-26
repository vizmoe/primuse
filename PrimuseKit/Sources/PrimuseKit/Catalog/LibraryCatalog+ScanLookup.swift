import Foundation
import GRDB

/// Compact metadata projected from `song` for Audiobookshelf incremental delta matching
/// without materializing whole-source `[Song]` arrays in memory.
public struct LibraryCatalogAudiobookshelfScanRow: Sendable, Equatable {
    public let id: String
    public let filePath: String
    public let revision: String?
    public let albumTitle: String?

    public init(id: String, filePath: String, revision: String?, albumTitle: String?) {
        self.id = id
        self.filePath = filePath
        self.revision = revision
        self.albumTitle = albumTitle
    }
}

/// Compact `(id, revision)` projection for Songloft baseline verification without materializing `[Song]`.
public struct LibraryCatalogScanIdentityRevision: Sendable, Equatable {
    public let id: String
    public let revision: String?

    public init(id: String, revision: String?) {
        self.id = id
        self.revision = revision
    }
}

extension LibraryCatalog {
    /// Looks up existing songs in `sourceID` matching a small batch of candidate IDs or file paths
    /// using indexed columns (`id` and `pathHash`) instead of loading the entire source into memory.
    public func existingScanSongs(
        sourceID: String,
        ids: some Collection<String>,
        filePaths: some Collection<String>
    ) throws -> [Song] {
        let uniqueIDs = Array(Set(ids))
        let normalizedPaths = Set(filePaths.map(LibraryCatalogDerivedFields.columnText))
        let pathHashes = Array(Set(normalizedPaths.map(LibraryCatalogDerivedFields.stableHash)))
        guard !uniqueIDs.isEmpty || !pathHashes.isEmpty else { return [] }
        let rowids: [Int32] = try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope.source(sourceID).whereClause(in: db)
            var found = Set<Int32>()
            for chunk in Self.chunks(of: uniqueIDs) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try Int64.fetchCursor(
                    db,
                    sql: "SELECT s.rowid FROM song s WHERE s.id IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)",
                    arguments: arguments
                )
                while let rowid = try rows.next() {
                    found.insert(try Self.rowid32(rowid))
                }
            }
            for chunk in Self.chunks(of: pathHashes) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT s.rowid, s.filePath FROM song s WHERE s.pathHash IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)",
                    arguments: arguments
                )
                while let row = try rows.next() {
                    guard normalizedPaths.contains(row[1] as String) else { continue }
                    found.insert(try Self.rowid32(row[0]))
                }
            }
            return found.sorted()
        }
        guard !rowids.isEmpty else { return [] }
        var result: [Song] = []
        result.reserveCapacity(rowids.count)
        for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            result.append(contentsOf: try songs(rowids: Array(rowids[start..<end])))
        }
        return result
    }

    /// Fetches only CUE/ISO virtual tracks for a small set of audio/ISO paths in `sourceID`.
    public func scanCueSongs(
        sourceID: String,
        filePaths: some Collection<String>
    ) throws -> [String: [Song]] {
        let normalized = Set(filePaths.map(LibraryCatalogDerivedFields.columnText))
        let hashes = Array(Set(normalized.map(LibraryCatalogDerivedFields.stableHash)))
        guard !hashes.isEmpty else { return [:] }
        let rowids: [Int32] = try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope.source(sourceID).whereClause(in: db)
            var found: [Int32] = []
            for chunk in Self.chunks(of: hashes) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.rowid, s.filePath FROM song s
                        WHERE s.pathHash IN (\(Self.placeholders(chunk.count)))
                          AND (s.flags & \(LibraryCatalogSongFlags.cueTrack)) != 0
                          AND \(scopeSQL)
                        """,
                    arguments: arguments
                )
                while let row = try rows.next() {
                    guard normalized.contains(row[1] as String) else { continue }
                    found.append(try Self.rowid32(row[0]))
                }
            }
            return found.sorted()
        }
        guard !rowids.isEmpty else { return [:] }
        var grouped: [String: [Song]] = [:]
        for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            for song in try songs(rowids: Array(rowids[start..<end])) {
                grouped[song.filePath, default: []].append(song)
            }
        }
        return grouped
    }

    /// 同一个源里同一个文件占了不止一行的(以前同步到一半中断留下的):后来那行的 id → 先来那行的 id。
    /// 是不是同一个文件按 `TVSnapshotSongIDMatcher.fileIdentity` 认。先只读路径、按哈希排一遍(一首 16 字节)找出可能重的,
    /// 再把这些行分批取出来逐项比;平常一行也不用取。
    public func repeatedFileRows(sourceID: String, isCancelled: () -> Bool = { false }) throws -> [String: String] {
        var rows: [(hash: Int64, rowid: Int32)] = []
        try forEachSongIdentityInPages(.source(sourceID)) { rowid, _, filePath in
            if isCancelled() { return false }
            // 开头的斜杠不算,与文件身份一致:S3 在手机上没有,在电视上有。
            rows.append((LibraryCatalogDerivedFields.stableHash(String(filePath.drop { $0 == "/" })), rowid))
            return true
        }
        if isCancelled() { throw CancellationError() }
        rows.sort { $0.hash != $1.hash ? $0.hash < $1.hash : $0.rowid < $1.rowid }
        let suspects = rows.indices.filter { index in
            (index > 0 && rows[index - 1].hash == rows[index].hash)
                || (index + 1 < rows.count && rows[index + 1].hash == rows[index].hash)
        }.map { rows[$0] }
        rows = []
        var replacements: [String: String] = [:]
        // 哈希相同的行挨在一起,认过的文件身份只留到这一组结束。
        var group: Int64?
        var firstIDByFile: [String: String] = [:]
        for start in stride(from: 0, to: suspects.count, by: LibraryScale.importBatchSize) {
            if isCancelled() { throw CancellationError() }
            let page = suspects[start..<min(suspects.count, start + LibraryScale.importBatchSize)]
            let songs = try songsByRowid(page.map(\.rowid))
            for row in page {
                if group != row.hash {
                    group = row.hash
                    firstIDByFile = [:]
                }
                guard let song = songs[row.rowid] else { continue }
                let file = TVSnapshotSongIDMatcher.fileIdentity(of: song)
                if let kept = firstIDByFile[file] { replacements[song.id] = kept } else { firstIDByFile[file] = song.id }
            }
        }
        return replacements
    }

    /// Lightweight `(id, filePath)` scan for Subsonic/Navidrome server song ID carry-over
    /// without materializing `[Song]`.
    public func scanSourceIdentities(
        sourceID: String,
        isCancelled: () -> Bool = { false }
    ) throws -> [(id: String, filePath: String)] {
        var rows: [(id: String, filePath: String)] = []
        try forEachSongIdentity(.source(sourceID)) { _, id, filePath in
            if isCancelled() { return false }
            rows.append((id, filePath))
            return true
        }
        if isCancelled() { throw CancellationError() }
        return rows
    }

    /// Lightweight `(id, revision)` stream for Songloft incremental baseline checks.
    public func forEachScanIdentityRevision(
        sourceID: String,
        _ body: (LibraryCatalogScanIdentityRevision) throws -> Bool
    ) throws {
        try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope.source(sourceID).whereClause(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT s.id, s.revision FROM song s WHERE \(scopeSQL) ORDER BY s.rowid",
                arguments: scopeArguments
            )
            try rows.forEachReleasingTemporaries { row in
                try body(LibraryCatalogScanIdentityRevision(id: row[0], revision: row[1]))
            }
        }
    }

    /// Lightweight metadata rows for Audiobookshelf incremental catalog delta checks without decoding full `[Song]`.
    public func scanAudiobookshelfDeltaRows(
        sourceID: String,
        isCancelled: () -> Bool = { false }
    ) throws -> [LibraryCatalogAudiobookshelfScanRow] {
        try reader.read { db in
            let (scopeSQL, scopeArguments) = try LibrarySongScope.source(sourceID).whereClause(in: db)
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT s.id, s.filePath, s.revision, s.albumTitle FROM song s WHERE \(scopeSQL) ORDER BY s.rowid",
                arguments: scopeArguments
            )
            var result: [LibraryCatalogAudiobookshelfScanRow] = []
            try rows.forEachReleasingTemporaries { row in
                if isCancelled() { return false }
                result.append(LibraryCatalogAudiobookshelfScanRow(
                    id: row[0], filePath: row[1], revision: row[2], albumTitle: row[3]
                ))
                return true
            }
            if isCancelled() { throw CancellationError() }
            return result
        }
    }
}
