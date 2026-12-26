#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// 还在的源;源列表没读全(`sources.json` 坏了、等着恢复)时为 nil,不能拿来判断哪些源已经删了。
    private func liveCloudTopologySourceIDs() -> Set<String>? {
        guard sourcesStore.hasCompleteSnapshot else { return nil }
        return Set(sourcesStore.allSources.lazy.filter { !$0.isDeleted }.map(\.id))
    }

    /// 网盘每个扫描根的名字:源 ID → 扫描目录 → 名字,不知道为空串(分书用目录 ID 代替)。
    /// 扫描索引里没有扫描根这一行,用户直接勾了书的目录时,分书只能靠它认出这本书。
    /// 名字随源保存:电视选目录开始扫描时存下,或手机经 iCloud 同步来。
    func spokenWordScanRootNames() -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for source in sourcesStore.allSources where !source.isDeleted && source.type.usesOpaqueDirectoryIdentifiers {
            let roots = SpokenWordFolderTopology.scanRootNames(
                scannedDirectories: source.scannedDirectories,
                displayNames: source.scannedDirectoryDisplayNames
            )
            if !roots.isEmpty { result[source.id] = roots }
        }
        return result
    }

    /// 目录库读写不成时沿用手上的目录,不交一份空的出去。还没记过(nil)也不交。
    private func publishFolderTopologies(
        _ read: (_ rootNames: [String: [String: String]]) async throws -> TVCloudFolderTopologyStore.Snapshot?
    ) async {
        let rootNames = spokenWordScanRootNames()
        publishedScanRootNames = rootNames
        do {
            guard let snapshot = try await read(rootNames) else { return }
            library.updateAlbumArtistFolders(snapshot.albumArtistIndex)
            SpokenWordStore.shared.updateFolderTopologies(snapshot.spokenWordTopologies)
        } catch {
            plog("⚠️ TV cloud folders unavailable, keeping the ones in use: \(error.localizedDescription)")
        }
    }

    func hydrateCloudFolderTopologies() async {
        let liveIDs = liveCloudTopologySourceIDs()
        await publishFolderTopologies { [folderTopologyStore] rootNames in
            try await folderTopologyStore.hydrate(liveSourceIDs: liveIDs, rootNames: rootNames)
        }
    }

    func recordAlbumArtistFoldersOffMain(
        sourceID: String,
        index: [String: SourceSyncIndexedItem],
        isCompleteListing: Bool
    ) async {
        let liveIDs = liveCloudTopologySourceIDs()
        await publishFolderTopologies { [folderTopologyStore] rootNames in
            try await folderTopologyStore.record(
                sourceID: sourceID,
                index: index,
                isCompleteListing: isCompleteListing,
                liveSourceIDs: liveIDs,
                rootNames: rootNames
            )
        }
    }

    func removeCloudFolderTopologies(forSourceIDs sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        await publishFolderTopologies { [folderTopologyStore] rootNames in
            try await folderTopologyStore.removeSources(sourceIDs, rootNames: rootNames)
        }
    }

    /// 源变了而扫描根的名字也变了(扫描保存了新目录、同步来了名字)才在后台重新读取拓扑并下发。
    func scheduleRepublishSpokenWordScanRootsIfChanged() {
        let rootNames = spokenWordScanRootNames()
        guard rootNames != publishedScanRootNames else { return }
        publishedScanRootNames = rootNames
        Task { [weak self] in
            guard let store = self?.folderTopologyStore,
                  let topologies = try? await store.topologies(rootNames: rootNames),
                  self?.publishedScanRootNames == rootNames else { return }
            SpokenWordStore.shared.updateFolderTopologies(topologies)
        }
    }
}
#endif
