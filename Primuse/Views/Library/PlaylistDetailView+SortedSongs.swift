import Foundation
import PrimuseKit

/// 选了排序维度时, 歌单页一次重绘要读好几遍排好序的歌; 每读一遍都整份重排。
/// 按歌单内容、排序方式和播放次数(或评分)的版本记住。
final class PlaylistSortedSongsCache {
    struct Key: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
        var order: LibrarySongSortOrder? = nil
        var playCountsVersion: UInt64 = 0
        #if os(macOS)
        /// Mac 点「评分」列排的:评分变了也要重排。
        var ratingOrder: MacSongRatingSortOrder? = nil
        var reviewRevision = 0
        #endif
    }

    struct ContentKey: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
    }

    struct AvailabilityKey: Equatable {
        let content: ContentKey
        let sources: [MusicSource]
    }

    struct Availability {
        let hasPlayable: Bool
        let hasDownloadable: Bool
        let supportsAlwaysDownload: Bool
        /// 歌单里的歌来自哪几个源。
        let sourceIDs: Set<String>
        /// 头图能不能用封面墙(只有 iOS 用)。
        let coverWallAvailable: Bool
    }

    private var key: Key?
    private var cached: [Song] = [] // crash-pattern: allow library-array-property bounded cached songs of the single displayed playlist
    private var durationKey: ContentKey?
    private var cachedDuration: TimeInterval = 0
    private var availabilityKey: AvailabilityKey?
    private var cachedAvailability: Availability?

    func songs(for key: Key, make: () -> [Song]) -> [Song] {
        if key == self.key { return cached }
        cached = make()
        self.key = key
        return cached
    }

    func availability(for key: AvailabilityKey, make: () -> Availability) -> Availability {
        if key == availabilityKey, let cachedAvailability { return cachedAvailability }
        let made = make()
        availabilityKey = key
        cachedAvailability = made
        return made
    }

    func totalDuration(for key: ContentKey, make: () -> TimeInterval) -> TimeInterval {
        if key == durationKey { return cachedDuration }
        cachedDuration = make()
        durationKey = key
        return cachedDuration
    }
}
