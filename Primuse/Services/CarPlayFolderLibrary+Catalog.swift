#if os(iOS)
import Foundation
import PrimuseKit

/// Tracks and cancels in-flight async CarPlay folder playback requests so a slower
/// folder read can never hijack playback after the user picks another track, navigates
/// away from the folder, or disconnects CarPlay.
@MainActor
final class CarPlayFolderPlaybackCoordinator {
    static let shared = CarPlayFolderPlaybackCoordinator()

    private(set) var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private nonisolated(unsafe) var disconnectObserver: NSObjectProtocol?

    init() {
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: .primuseCarPlaySceneDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    deinit {
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
    }

    @discardableResult
    func beginRequest() -> UInt64 {
        cancel()
        generation &+= 1
        return generation
    }

    func attach(_ task: Task<Void, Never>, generation expected: UInt64) {
        guard generation == expected else {
            task.cancel()
            return
        }
        activeTask = task
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        generation == expected
    }

    func finishIfCurrent(_ expected: UInt64) {
        guard generation == expected else { return }
        activeTask = nil
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
    }
}

/// 车机文件夹里的歌在歌曲模型不在内存里时从曲库目录取(C2)。
///
/// 排序只在主线程外按目录里的紧凑列(碟号、曲号、标题)完成,绝不把整库 `[Song]` 物化进内存;
/// 浏览列表按 `limit` 有界物化,整夹播放只传 id 列表交给队列窗口按页加载,并带代际令牌防旧请求劫持播放。
extension CarPlayFolderLibrary {
    /// 车机文件夹里歌的先后:碟号、曲号,再按标题(`localizedStandardCompare`)。
    nonisolated static func playOrder(_ lhs: Song, _ rhs: Song) -> Bool {
        if lhs.discNumber != rhs.discNumber { return (lhs.discNumber ?? 0) < (rhs.discNumber ?? 0) }
        if lhs.trackNumber != rhs.trackNumber { return (lhs.trackNumber ?? 0) < (rhs.trackNumber ?? 0) }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    /// 主线程外:节点(或连同子树)的可见歌 id,按 `playOrder` 排好,不物化整首歌。
    nonisolated static func catalogSongIDs(
        in nodeID: LibraryFolderNodeID, scope: LibraryFolderSongScope, index: LibraryFolderIndex,
        reader: LibraryCatalogReader
    ) async throws -> [String] {
        try await reader.readCancellable { catalog, cancellation in
            try catalog.visibleCarPlayFolderPlayOrder(
                in: nodeID, scope: scope, index: index, isCancelled: { cancellation.isCancelled }
            ).map(\.id)
        }
    }

    /// 主线程外:节点(或连同子树)的可见歌,先后同 `songs(in:scope:)`,物化上限受 `limit` 与 `LibraryScale.maxMaterializedRows` 约束。
    nonisolated static func catalogSongs(
        in nodeID: LibraryFolderNodeID, scope: LibraryFolderSongScope, index: LibraryFolderIndex,
        reader: LibraryCatalogReader, limit: Int = LibraryScale.maxMaterializedRows
    ) async throws -> [Song] {
        let cap = max(0, min(limit, LibraryScale.maxMaterializedRows))
        guard cap > 0 else { return [] }
        return try await reader.readCancellable { catalog, cancellation in
            let ordered = try catalog.visibleCarPlayFolderPlayOrder(
                in: nodeID, scope: scope, index: index, isCancelled: { cancellation.isCancelled }
            )
            let boundedIDs = Array(ordered.prefix(cap).map(\.id))
            guard !boundedIDs.isEmpty else { return [] }
            try cancellation.check()
            let fetched = try catalog.songs(ids: boundedIDs, scope: .visible)
            let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return boundedIDs.compactMap { byID[$0] }
        }
    }

    /// 点列表里一首歌时排的队:这一层的歌全排上,从点的那首放起(车机上只列得下几百首,队列不能跟着只剩这些)。
    /// 列表打开以后这首被挪走了:只放它一首。
    nonisolated static func levelQueue(_ ids: [String], startingAt songID: String) -> (ids: [String], index: Int) {
        ids.firstIndex(of: songID).map { (ids, $0) } ?? ([songID], 0)
    }

    /// 取消在途的车机文件夹异步起播请求。
    func cancelPendingFolderPlayback() {
        CarPlayFolderPlaybackCoordinator.shared.cancel()
    }

    /// 播放整个文件夹(默认连同子树)用的歌 id:在主线程外从曲库目录按紧凑列排序,不物化 `[Song]`。nil 是此刻答不出或已取消。
    func catalogSongIDs(
        in id: LibraryFolderNodeID, scope: LibraryFolderSongScope = .descendants, library: MusicLibrary
    ) async -> [String]? {
        guard let index, let reader = library.readableCatalogReader else { return nil }
        do {
            return try await Self.catalogSongIDs(in: id, scope: scope, index: index, reader: reader)
        } catch is CancellationError {
            return nil
        } catch {
            plog("🚗 CarPlay folder song IDs from the catalog failed: \(error)")
            return nil
        }
    }
}
#endif
