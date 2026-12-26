#if os(macOS)
import PrimuseKit
import SwiftUI

/// 歌曲与待匹配条目都按当前显示顺序编号。
struct MacPlaylistTableRow: Identifiable {
    let entry: MusicLibrary.PlaylistEntry
    let songIndex: Int
    var id: String { entry.id }
}

struct MacPlaylistTableRows {
    let rows: [MacPlaylistTableRow]
    let songCount: Int
    let offsets: SongListScrollRowOffsets
}

/// 页面每滚过一段就重算一次页面;整张表的行与行高偏移只随歌单内容、排序、筛选与找歌的字变,几万首的歌单不必每次重建。
/// 离线筛选和评分的修订号也在键里:切到离线模式、改了评分马上换新的行。
final class MacPlaylistTableRowsCache {
    struct Key: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
        let order: LibrarySongSortOrder?
        let playCountsVersion: UInt64
        let findText: String
        let effectiveOfflineOnly: Bool
        let offlineFilterRevision: UInt64
        let ratingSortOrder: MacSongRatingSortOrder?
        let reviewRevision: Int
    }

    private var key: Key?
    private var rows: MacPlaylistTableRows?

    func rows(for key: Key, make: () -> MacPlaylistTableRows) -> MacPlaylistTableRows {
        if key == self.key, let rows { return rows }
        let made = make()
        self.key = key
        rows = made
        return made
    }
}
#endif
