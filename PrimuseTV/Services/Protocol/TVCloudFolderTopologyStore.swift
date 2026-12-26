#if os(tvOS)
import Foundation
import PrimuseKit
import SQLite3

private let topologySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 网盘目录库打不开、读写不成。这不等于「没有记过目录」:照空的交出去,曲库会按没有目录把专辑艺人整个重分一遍,
/// 所以调用方沿用手上的那一份。
struct TVFolderTopologyUnreadable: LocalizedError {
    let reason: String
    /// 文件本身坏了,再读多少次都一样。
    let isDamaged: Bool
    var errorDescription: String? { reason }
}

/// Off-main SQLite persistence for opaque-ID cloud-drive folder topologies
/// (file parents, directory parents, and display names).
/// Eliminates synchronous `@MainActor` JSON decoding at launch and avoids keeping
/// three duplicate whole-library dictionaries resident on `TVStore`.
///
/// 三样都来自扫描时的目录索引(文件 → 所在目录、目录 → 上级目录、项目 → 名字):网盘的歌曲路径只是文件 ID,
/// 专辑艺人按文件夹归、有声书按目录分,都只能靠它们。写入都在事务里,有一步不成就整个退回,不留半份。
actor TVCloudFolderTopologyStore {
    struct Snapshot: Sendable, Equatable {
        let albumArtistIndex: AlbumArtistFolderIndex
        let spokenWordTopologies: [String: SpokenWordFolderTopology]
        let hasEntries: Bool
    }

    private enum Kind: Int32 {
        case fileParent = 0
        case directoryParent = 1
        case itemName = 2
    }

    private let directoryURL: URL
    private let databaseURL: URL
    nonisolated(unsafe) private var db: OpaquePointer?
    private var didMigrateLegacyJSON = false

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        self.databaseURL = directoryURL.appendingPathComponent("tv-folder-topology.sqlite")
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    /// 启动时读出上次记下的目录。nil:这台电视上还没有记过。
    /// `liveSourceIDs` 是还在的源,别的顺手清掉;nil 是源列表没读全,这次谁也不清。
    func hydrate(
        liveSourceIDs: Set<String>?,
        rootNames: [String: [String: String]]
    ) throws -> Snapshot? {
        try withDatabase(creating: false) { handle in
            try pruneDeadSources(keeping: liveSourceIDs, in: handle)
            return try buildSnapshot(in: handle, rootNames: rootNames)
        }
    }

    /// 走完整个源的那次扫描替换这个源的目录; 半路见到目录变动的那次只补上
    /// 它列到的文件, 没列到的沿用上一次。已删除的源顺手清掉。
    func record(
        sourceID: String,
        index: [String: SourceSyncIndexedItem],
        isCompleteListing: Bool,
        liveSourceIDs: Set<String>?,
        rootNames: [String: [String: String]]
    ) throws -> Snapshot? {
        let fileParents = AlbumArtistFolderIndex.parents(fromSyncIndex: index)
        let dirParents = SpokenWordFolderTopology.directoryParents(fromSyncIndex: index)
        let itemNames = SpokenWordFolderTopology.names(fromSyncIndex: index)

        let hasData = !fileParents.isEmpty || !dirParents.isEmpty || !itemNames.isEmpty
        let isLive = liveSourceIDs?.contains(sourceID) != false
        return try withDatabase(creating: hasData) { handle in
            try transaction(in: handle) {
                if isCompleteListing || !isLive {
                    try deleteRows(forSourceID: sourceID, in: handle)
                }
                if isLive {
                    try insert(kind: .fileParent, sourceID: sourceID, entries: fileParents, in: handle)
                    try insert(kind: .directoryParent, sourceID: sourceID, entries: dirParents, in: handle)
                    try insert(kind: .itemName, sourceID: sourceID, entries: itemNames, in: handle)
                }
            }
            try pruneDeadSources(keeping: liveSourceIDs, in: handle)
            return try buildSnapshot(in: handle, rootNames: rootNames)
        }
    }

    func removeSources(
        _ sourceIDs: Set<String>,
        rootNames: [String: [String: String]]
    ) throws -> Snapshot? {
        try withDatabase(creating: false) { handle in
            try transaction(in: handle) {
                for id in sourceIDs { try deleteRows(forSourceID: id, in: handle) }
            }
            return try buildSnapshot(in: handle, rootNames: rootNames)
        }
    }

    func topologies(rootNames: [String: [String: String]]) throws -> [String: SpokenWordFolderTopology] {
        try withDatabase(creating: false) { try buildSnapshot(in: $0, rootNames: rootNames).spokenWordTopologies } ?? [:]
    }

    func closeHandle() {
        guard let handle = db else { return }
        sqlite3_close_v2(handle)
        db = nil
    }

    // MARK: - Database

    /// nil:还没有记过目录,`creating` 为 false 时也不新建。
    private func withDatabase<Value>(creating: Bool, _ body: (OpaquePointer) throws -> Value) throws -> Value? {
        do {
            try migrateLegacyJSONIfPresent()
            guard let handle = try openIfNeeded(creating: creating) else { return nil }
            return try body(handle)
        } catch let error as TVFolderTopologyUnreadable where error.isDamaged {
            // 留着坏文件,以后每次扫描都记不下目录。删掉,下次扫完重新记。
            closeHandle()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: databaseURL.path + suffix) }
            throw error
        }
    }

    private func openIfNeeded(creating: Bool) throws -> OpaquePointer? {
        if let db { return db }
        if !creating && !FileManager.default.fileExists(atPath: databaseURL.path) { return nil }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let flags = (creating ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let error = Self.failure("open", in: handle)
            if let handle { sqlite3_close_v2(handle) }
            throw error
        }
        sqlite3_busy_timeout(handle, 3_000)
        do {
            try execute("""
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                CREATE TABLE IF NOT EXISTS tvCloudTopology (
                    sourceID TEXT NOT NULL,
                    kind INTEGER NOT NULL,
                    itemKey TEXT NOT NULL,
                    value TEXT NOT NULL,
                    PRIMARY KEY (sourceID, kind, itemKey)
                );
                CREATE INDEX IF NOT EXISTS tvCloudTopology_source_kind
                    ON tvCloudTopology(sourceID, kind);
                """, in: handle)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        db = handle
        return handle
    }

    /// 以前的版本把三样各存成一份 JSON。全部搬进数据库了才删,没搬成下次再来。
    private func migrateLegacyJSONIfPresent() throws {
        guard !didMigrateLegacyJSON else { return }
        let existing: [(kind: Kind, url: URL)] = [
            (kind: .fileParent, url: directoryURL.appendingPathComponent("album-artist-folders.json")),
            (kind: .directoryParent, url: directoryURL.appendingPathComponent("folder-directory-parents.json")),
            (kind: .itemName, url: directoryURL.appendingPathComponent("folder-item-names.json")),
        ].filter { FileManager.default.fileExists(atPath: $0.url.path) }
        if !existing.isEmpty, let handle = try openIfNeeded(creating: true) {
            try transaction(in: handle) {
                for (kind, url) in existing {
                    try autoreleasepool {
                        let data = try Data(contentsOf: url)
                        // 内容坏了的旧文件里没有能搬的,和以前一样当没有。
                        let nested = (try? JSONDecoder().decode([String: [String: String]].self, from: data)) ?? [:]
                        for (sourceID, entries) in nested {
                            try insert(kind: kind, sourceID: sourceID, entries: entries, replacing: false, in: handle)
                        }
                    }
                }
            }
            for (_, url) in existing { try? FileManager.default.removeItem(at: url) }
        }
        didMigrateLegacyJSON = true
    }

    private static func failure(_ step: String, in handle: OpaquePointer?) -> TVFolderTopologyUnreadable {
        TVFolderTopologyUnreadable(
            reason: step + ": " + (sqlite3_errmsg(handle).map { String(cString: $0) } ?? "?"),
            isDamaged: [SQLITE_CORRUPT, SQLITE_NOTADB].contains(sqlite3_errcode(handle))
        )
    }

    private func execute(_ sql: String, in handle: OpaquePointer) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Self.failure("exec", in: handle) }
    }

    private func transaction(in handle: OpaquePointer, _ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE", in: handle)
        do {
            try body()
            try execute("COMMIT", in: handle)
        } catch {
            sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func withStatement(_ sql: String, in handle: OpaquePointer, _ body: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Self.failure("prepare", in: handle)
        }
        try body(stmt)
    }

    private func forEachRow(_ stmt: OpaquePointer, in handle: OpaquePointer, _ body: () -> Void) throws {
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: body()
            case SQLITE_DONE: return
            default: throw Self.failure("step", in: handle)
            }
        }
    }

    private func deleteRows(forSourceID sourceID: String, in handle: OpaquePointer) throws {
        try withStatement("DELETE FROM tvCloudTopology WHERE sourceID = ?", in: handle) { stmt in
            sqlite3_bind_text(stmt, 1, sourceID, -1, topologySQLiteTransient)
            try forEachRow(stmt, in: handle) {}
        }
    }

    private func insert(
        kind: Kind, sourceID: String, entries: [String: String], replacing: Bool = true, in handle: OpaquePointer
    ) throws {
        guard !entries.isEmpty else { return }
        try withStatement(
            "INSERT OR \(replacing ? "REPLACE" : "IGNORE") INTO tvCloudTopology (sourceID, kind, itemKey, value) VALUES (?, ?, ?, ?)",
            in: handle
        ) { stmt in
            for (itemKey, value) in entries {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, sourceID, -1, topologySQLiteTransient)
                sqlite3_bind_int(stmt, 2, kind.rawValue)
                sqlite3_bind_text(stmt, 3, itemKey, -1, topologySQLiteTransient)
                sqlite3_bind_text(stmt, 4, value, -1, topologySQLiteTransient)
                try forEachRow(stmt, in: handle) {}
            }
        }
    }

    private func pruneDeadSources(keeping liveSourceIDs: Set<String>?, in handle: OpaquePointer) throws {
        guard let liveSourceIDs else { return }
        var dead: [String] = []
        try withStatement("SELECT DISTINCT sourceID FROM tvCloudTopology", in: handle) { stmt in
            try forEachRow(stmt, in: handle) {
                guard let text = sqlite3_column_text(stmt, 0) else { return }
                let id = String(cString: text)
                if !liveSourceIDs.contains(id) { dead.append(id) }
            }
        }
        guard !dead.isEmpty else { return }
        try transaction(in: handle) {
            for id in dead { try deleteRows(forSourceID: id, in: handle) }
        }
    }

    private func buildSnapshot(
        in handle: OpaquePointer,
        rootNames: [String: [String: String]]
    ) throws -> Snapshot {
        var fileParents: [String: [String: String]] = [:]
        var dirParents: [String: [String: String]] = [:]
        var itemNames: [String: [String: String]] = [:]
        var rowCount = 0
        try withStatement("SELECT sourceID, kind, itemKey, value FROM tvCloudTopology", in: handle) { stmt in
            try forEachRow(stmt, in: handle) {
                guard let sourcePtr = sqlite3_column_text(stmt, 0),
                      let keyPtr = sqlite3_column_text(stmt, 2),
                      let valuePtr = sqlite3_column_text(stmt, 3) else { return }
                let sourceID = String(cString: sourcePtr)
                let itemKey = String(cString: keyPtr)
                let value = String(cString: valuePtr)
                rowCount += 1
                switch Kind(rawValue: sqlite3_column_int(stmt, 1)) {
                case .fileParent: fileParents[sourceID, default: [:]][itemKey] = value
                case .directoryParent: dirParents[sourceID, default: [:]][itemKey] = value
                case .itemName: itemNames[sourceID, default: [:]][itemKey] = value
                case nil: break
                }
            }
        }
        var topologies: [String: SpokenWordFolderTopology] = [:]
        topologies.reserveCapacity(fileParents.count)
        for (sourceID, files) in fileParents {
            topologies[sourceID] = SpokenWordFolderTopology(
                fileParents: files,
                directoryParents: dirParents[sourceID] ?? [:],
                names: itemNames[sourceID] ?? [:],
                rootNames: rootNames[sourceID] ?? [:]
            )
        }
        return Snapshot(
            albumArtistIndex: AlbumArtistFolderIndex(parentsBySource: fileParents),
            spokenWordTopologies: topologies,
            hasEntries: rowCount > 0
        )
    }
}
#endif
