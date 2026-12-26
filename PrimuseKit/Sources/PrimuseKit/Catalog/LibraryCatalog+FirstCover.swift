import Foundation
import GRDB

extension LibraryCatalog {
    /// 范围内按库内顺序第一首带封面的歌（`LIMIT 1`），没有封面时只走 SQL 过滤而不逐行解码整表 `Song`。
    public func firstSongWithCover(in scope: LibrarySongScope = .visibleMusic) throws -> Song? {
        try reader.read { db in
            let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let sql = """
                SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE (\(whereSQL))
                  AND ((s.flags & \(LibraryCatalogSongFlags.hasCover)) != 0
                       OR (s.coverArtFileName IS NOT NULL AND s.coverArtFileName <> ''))
                ORDER BY s.rowid
                LIMIT 1
                """
            guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return nil }
            return try LibraryCatalogSongCodec.decode(row)
        }
    }
}
