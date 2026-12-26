import Foundation
import Observation
import PrimuseKit

/// 歌单页(iPhone 资料库的「歌单」分区、Mac 的歌单总览)在歌曲模型不在内存里时要的那几样(6c 单元 4 U9b)。
/// 行上的曲数与第一首走资料库的按 id 读(`songSummary(forPlaylist:)`,目录上数,数过的记下),封面走
/// `PlaylistArtworkView`,这里只管还读整库数组、或在每次求值时逐首读目录的那几处。
@MainActor
enum PlaylistListCatalog {
    /// nil = 这张智能歌单此刻算不出来(曲库读不了),不是「没有匹配的歌」。
    static func matchedSongIDs(_ smart: SmartPlaylist, library: MusicLibrary) async -> [String]? {
        await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: PlayHistoryStore.shared)
    }

    /// 「只看有离线可用曲目的歌单」一批看几首。看到一首能离线放的就停,不把整张歌单的歌都读进内存。
    static let offlineProbeBatchSize = 256

    /// 普通歌单里有没有能离线放的歌。
    static func hasOfflinePlayableSong(
        playlist: Playlist,
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>
    ) async -> Bool {
        await hasOfflinePlayableSong(
            songIDs: library.songIDs(forPlaylist: playlist.id),
            library: library,
            sourceManager: sourceManager,
            localSourceIDs: localSourceIDs
        )
    }

    /// 智能歌单此刻命中的歌里有没有能离线放的。
    static func hasOfflinePlayableSong(
        smart: SmartPlaylist,
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>
    ) async -> Bool {
        guard let ids = await matchedSongIDs(smart, library: library) else { return true }
        return await hasOfflinePlayableSong(
            songIDs: ids,
            library: library,
            sourceManager: sourceManager,
            localSourceIDs: localSourceIDs
        )
    }

    /// 这些 id 里可见的歌有没有能离线放的:多少首都一批批看到底,看到一首就停。
    /// 目录答不了时给 `true` —— 照样列出来,筛选不把「答不了」当成「没有」。任务取消时给 `false`,这一轮的结果由调用方丢掉。
    static func hasOfflinePlayableSong(
        songIDs ids: [String],
        library: MusicLibrary,
        sourceManager: SourceManager,
        localSourceIDs: Set<String>,
        batchSize: Int = offlineProbeBatchSize
    ) async -> Bool {
        guard !ids.isEmpty else { return false }
        let strideSize = max(1, min(batchSize, LibraryScale.maxMaterializedRows))
        if library.catalogHost == nil, library.isReady {
            var start = 0
            while start < ids.count {
                guard !Task.isCancelled else { return false }
                let end = min(ids.count, start + strideSize)
                let batch = ids[start..<end].compactMap { library.visibleSong(id: $0) }
                if !batch.isEmpty,
                   await sourceManager.containsOfflinePlayableSong(in: batch, localSourceIDs: localSourceIDs) {
                    return true
                }
                start = end
            }
            return false
        }
        guard let reader = library.readableCatalogReader else { return true }
        var start = 0
        while start < ids.count {
            guard !Task.isCancelled else { return false }
            let end = min(ids.count, start + strideSize)
            let chunk = Array(ids[start..<end])
            let batch: [Song]
            do {
                batch = try await reader.read { catalog in
                    try catalog.songs(ids: chunk, scope: .visible)
                }
            } catch {
                plog("⚠️ Playlist offline filter batch from the catalog failed: \(error)")
                return true
            }
            if !batch.isEmpty,
               await sourceManager.containsOfflinePlayableSong(in: batch, localSourceIDs: localSourceIDs) {
                return true
            }
            start = end
        }
        return false
    }
}

/// 长按菜单里「分享到服务器」那一项的目标:要把整张歌单逐首核对(`ServerMediaShareTargetPolicy.makeTarget`)。
/// 菜单跟着每一行一起求值。模型在内存里时照原来当场建(歌单的歌有缓存);放掉了时整张歌单要从曲库目录读,
/// 不在每次求值时读:按歌单内容的版本(`playlistContentVersion`,同内存里那份缓存的键)在主线程外建一次,
/// 建好之前这一项先不出现;内容变了先留着上一份,建好再换。没读出来的不记,下次求值再建。
@MainActor
@Observable
final class PlaylistShareTargets {
    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var building: [String: MusicLibrary.PlaylistContentVersion] = [:]

    init() {}
}

extension PlaylistShareTargets {
    struct Entry {
        let version: MusicLibrary.PlaylistContentVersion
        let target: ServerMediaShareTarget?
    }

    func target(for playlist: Playlist, library: MusicLibrary, sourcesStore: SourcesStore) -> ServerMediaShareTarget? {
        if library.catalogHost == nil, library.isReady { return Self.make(for: playlist, library: library, sourcesStore: sourcesStore) }
        let version = library.playlistContentVersion
        let entry = entries[playlist.id]
        if entry?.version != version, building[playlist.id] != version {
            if entry == nil,
               let firstSong = library.songSummary(forPlaylist: playlist.id).first,
               let source = sourcesStore.source(id: firstSong.sourceID),
               !ServerMediaShareTargetPolicy.supports(source.type) {
                return nil
            }
            building[playlist.id] = version
            Task { [weak self, weak library, weak sourcesStore] in
                guard let self, let library, let sourcesStore, self.building[playlist.id] == version else { return }
                do {
                    let target = try await Self.makeOffMainActor(for: playlist, library: library, sourcesStore: sourcesStore)
                    guard self.building[playlist.id] == version else { return }
                    self.building[playlist.id] = nil
                    self.entries[playlist.id] = Entry(version: version, target: target)
                } catch {
                    plog("⚠️ Playlist share target from the catalog failed: \(error)")
                    if self.building[playlist.id] == version { self.building[playlist.id] = nil }
                }
            }
        }
        return entry?.target
    }

    /// 在读目录的队列上把整张歌单逐首核对一遍,不在主线程上读。一批至多物化上限,多长都核对到底:
    /// 只核对前一截的话,分享出去的会少歌,后面混着别的源也看不出来。读不了时抛错,不是「这张歌单分享不了」(nil)。
    static func makeOffMainActor(
        for playlist: Playlist,
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        batchSize: Int = LibraryScale.maxMaterializedRows
    ) async throws -> ServerMediaShareTarget? {
        let ids = library.songIDs(forPlaylist: playlist.id)
        guard !ids.isEmpty else { return nil }
        guard let reader = library.readableCatalogReader else { throw LibraryCatalogReaderError.unavailable }
        let sources = sourcesStore.allSources
        let title = playlist.name
        let size = max(1, min(batchSize, LibraryScale.maxMaterializedRows))
        return try await reader.read { catalog -> ServerMediaShareTarget? in
            var whole: ServerMediaShareTarget?
            var seenItemIDs = Set<String>()
            var itemIDs: [String] = []
            var start = 0
            while start < ids.count {
                let end = min(ids.count, start + size)
                let songs = try catalog.songs(ids: Array(ids[start..<end]), scope: .visible)
                start = end
                guard let first = songs.first else { continue }
                let sourceID = whole?.sourceID ?? first.sourceID
                guard let source = sources.first(where: { $0.id == sourceID }),
                      let part = try? ServerMediaShareTargetPolicy.makeTarget(
                          kind: .playlist, title: title, songs: songs, source: source
                      ) else { return nil }
                whole = part
                itemIDs.append(contentsOf: part.itemIDs.filter { seenItemIDs.insert($0).inserted })
            }
            return whole.map {
                ServerMediaShareTarget(sourceID: $0.sourceID, kind: $0.kind, title: $0.title, itemIDs: itemIDs)
            }
        }
    }

    /// 长按菜单跟着每一行一起求值: 先只看第一首歌的源能不能这样分享, 能的才取出
    /// 整张歌单逐首核对。没有 Subsonic 一类源的歌单不再每行都拷一遍整张歌单。
    static func make(for playlist: Playlist, library: MusicLibrary, sourcesStore: SourcesStore) -> ServerMediaShareTarget? {
        guard let firstSong = library.songSummary(forPlaylist: playlist.id).first,
              let source = sourcesStore.source(id: firstSong.sourceID),
              ServerMediaShareTargetPolicy.supports(source.type) else { return nil }
        let songs = library.playlistSongs(playlist.id)
        return try? ServerMediaShareTargetPolicy.makeTarget(
            kind: .playlist,
            title: playlist.name,
            songs: songs,
            source: source
        )
    }
}
