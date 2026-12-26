#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import PrimuseKit

extension CarPlaySceneDelegate {
    /// Plays a folder (including descendants) by passing only catalog-ordered song IDs
    /// to `AudioPlayerService.play(queueIDs:)` instead of materializing a whole-library `[Song]`
    /// array. Uses a generation/cancellation token + `queueRequestToken` + connection guard so a
    /// slow folder load can never hijack playback after the user selects another track, leaves
    /// the folder, or disconnects CarPlay.
    ///
    /// `song`:从列表里点的这一首放起,只排它所在的这一层(列表上列的就是这一层);不给就是「播放全部」,连同子文件夹。
    func playFolder(nodeID: LibraryFolderNodeID, title: String, shuffled: Bool = false, startingAt song: Song? = nil) {
        guard song?.isPlayable != false else { return presentPlayFailureAlert(songTitle: title) }
        let library = AppServices.shared.musicLibrary
        let player = AppServices.shared.playerService
        let coordinator = CarPlayFolderPlaybackCoordinator.shared
        let requestGeneration = coordinator.beginRequest()
        let expectedConnection = connectionGeneration
        player.queueRequestToken &+= 1
        let expectedQueueToken = player.queueRequestToken

        let task = Task { @MainActor [weak self] in
            defer { coordinator.finishIfCurrent(requestGeneration) }
            let ids = await CarPlayFolderLibrary.shared.catalogSongIDs(
                in: nodeID, scope: song == nil ? .descendants : .direct, library: library
            )
            guard let self,
                  !Task.isCancelled,
                  coordinator.isCurrent(requestGeneration),
                  self.interfaceController != nil,
                  self.connectionGeneration == expectedConnection,
                  player.queueRequestToken == expectedQueueToken else {
                return
            }
            guard let ids, !ids.isEmpty else {
                self.presentPlayFailureAlert(songTitle: title)
                return
            }
            if let song {
                let queue = CarPlayFolderLibrary.levelQueue(ids, startingAt: song.id)
                self.presentPlayback(failureTitle: title) { player in
                    await player.play(queueIDs: queue.ids, startingAt: queue.index, startsAtChosenSong: true, caller: "CarPlay")
                }
                return
            }
            let spokenWordIDs = library.spokenWordSongIDs
            let spokenWordOnly = !spokenWordIDs.isEmpty && ids.allSatisfy { spokenWordIDs.contains($0) }
            let effectiveShuffled = spokenWordOnly ? false : shuffled
            if !spokenWordOnly {
                player.shuffleEnabled = effectiveShuffled
            }
            self.presentPlayback(failureTitle: title) { player in
                await player.play(
                    queueIDs: ids,
                    order: effectiveShuffled ? .shuffled : .asGiven,
                    caller: "CarPlay"
                )
            }
        }
        coordinator.attach(task, generation: requestGeneration)
    }

    /// 文件夹列表里的一首歌,点了从它放起,整层文件夹排队(`levelQueue`)。
    func folderSongItem(_ song: Song, ordinal: Int, nodeID: LibraryFolderNodeID, loadsArtwork: Bool) -> CPListItem {
        let item = songItem(song, ordinal: ordinal, queueProvider: { ([song], 0) }, loadsArtwork: loadsArtwork)
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.playFolder(nodeID: nodeID, title: song.title, startingAt: song)
                completion()
            }
        }
        return item
    }

    /// Cancels an in-flight folder playback load when the user pops out of a folder browser template.
    func handleFolderTemplateDisappeared(_ aTemplate: CPTemplate) {
        guard case .folder? = aTemplate.userInfo as? DetailContext else { return }
        let stillInStack = interfaceController?.templates.contains { $0 === aTemplate } ?? false
        if !stillInStack {
            CarPlayFolderLibrary.shared.cancelPendingFolderPlayback()
        }
    }
}
#endif
