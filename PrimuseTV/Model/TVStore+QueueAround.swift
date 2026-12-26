#if os(tvOS)
import Foundation
import PrimuseKit

/// 点了一首歌、「整个曲库接着放」的先后还在主线程外列的时候,记着是第几次、哪个任务在列。
@MainActor
private enum TVQueueAroundCoordinator {
    private struct Slot {
        var generation: UInt64 = 0
        var task: Task<Void, Never>?
    }

    private static var slots: [ObjectIdentifier: Slot] = [:]

    static func begin(for store: TVStore) -> UInt64 {
        let key = ObjectIdentifier(store)
        var slot = slots[key] ?? Slot()
        slot.task?.cancel()
        slot.task = nil
        slot.generation &+= 1
        slots[key] = slot
        return slot.generation
    }

    static func attach(_ task: Task<Void, Never>, generation: UInt64, for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key], slot.generation == generation else {
            task.cancel()
            return
        }
        slot.task = task
        slots[key] = slot
    }

    static func isCurrent(_ generation: UInt64, for store: TVStore) -> Bool {
        slots[ObjectIdentifier(store)]?.generation == generation
    }

    static func pending(for store: TVStore) -> (task: Task<Void, Never>, generation: UInt64)? {
        guard let slot = slots[ObjectIdentifier(store)], let task = slot.task else { return nil }
        return (task, slot.generation)
    }

    static func cancel(for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key] else { return }
        slot.task?.cancel()
        slot.task = nil
        slot.generation &+= 1
        slots[key] = slot
    }

    static func finish(generation: UInt64, for store: TVStore) {
        let key = ObjectIdentifier(store)
        guard var slot = slots[key], slot.generation == generation else { return }
        slot.task = nil
        slots[key] = slot
    }
}

extension TVQueueInstallation {
    /// 队列里只有这一首。
    static func single(_ songID: String) -> TVQueueInstallation {
        TVQueueInstallation(queue: [songID], canonicalQueue: [songID], queueCanonicalIndices: [0], queueIndex: 0)
    }
}

extension TVStore {
    func cancelQueueAround() {
        TVQueueAroundCoordinator.cancel(for: self)
    }

    /// 整个曲库的先后还没列好:这时队列里只有正在放的这一首,不能当成已经放到头了。
    var isQueueAroundPending: Bool { TVQueueAroundCoordinator.pending(for: self) != nil }

    /// 列好之前要切到下一首(歌放不了、点了「不喜欢」):等列好再切。没有在列时返回 false,照常往下走。
    func waitsForQueueAround(then action: @escaping @MainActor (TVStore) -> Void) -> Bool {
        guard let pending = TVQueueAroundCoordinator.pending(for: self) else { return false }
        Task { [weak self] in
            await pending.task.value
            guard let self, TVQueueAroundCoordinator.isCurrent(pending.generation, for: self) else { return }
            action(self)
        }
        return true
    }

    /// 点一首歌先只装这一首、马上开播;整个可见曲库的先后(开着随机时是打乱后的)在主线程外列好,队列没被动过才换上。
    /// 队列里只装一千首上下的窗口,其余的由 `QueueContinuation` 接着放:整库的 id 存在映射文件里,不常驻内存,
    /// 也不会放完一个窗口就停下。
    func scheduleQueueAround(_ songID: String) {
        let generation = TVQueueAroundCoordinator.begin(for: self)
        let task = Task { [weak self] in
            // 开播那一步会把环境音借走的随机还回来,所以到这里才看随机开着没有。
            guard let library = self?.library, let shuffled = self?.shuffleEnabled else { return }
            let installation = await Self.wholeLibraryQueue(
                around: songID, library: library, shuffled: shuffled,
                links: shuffled ? library.shuffleLinkGraph : .empty
            )
            self?.finishQueueAround(installation, songID: songID, shuffled: shuffled, generation: generation)
        }
        TVQueueAroundCoordinator.attach(task, generation: generation, for: self)
    }

    /// 可见曲库里没有这一首(刚接收、只在目录里显示)时给 nil。目录一时答不了就隔一会儿再问,次数和间隔同 `TVTapRead`。
    private static func wholeLibraryQueue(
        around songID: String, library: MusicLibrary, shuffled: Bool, links: ShuffleLinkGraph
    ) async -> TVQueueInstallation? {
        for attempt in 1...8 {
            if let ids = await library.visibleMusicIDsOffTheMain() {
                return await Task.detached(priority: .userInitiated) { () -> TVQueueInstallation? in
                    guard let selected = ids.firstIndex(of: songID) else { return nil }
                    let plan = TVPlaybackQueuePolicy.plan(
                        count: ids.count, selectedIndex: selected, shuffled: shuffled, links: links, songIDs: ids
                    )
                    return TVQueueInstallation.make(songIDs: ids, plan: plan)
                }.value
            }
            guard attempt < 8, (try? await Task.sleep(for: TVTapRead.pace(attempt))) != nil else { break }
        }
        return nil
    }

    private func finishQueueAround(
        _ installation: TVQueueInstallation?, songID: String, shuffled: Bool, generation: UInt64
    ) {
        guard !Task.isCancelled, TVQueueAroundCoordinator.isCurrent(generation, for: self) else { return }
        TVQueueAroundCoordinator.finish(generation: generation, for: self)
        guard !isLiveRadio, !isMedleyActive, currentPodcastEpisodeID == nil,
              queue == [songID], queueIndex == 0 else { return }
        // 列的这一会儿开关过随机:照现在的重新列。
        guard shuffled == shuffleEnabled else { return scheduleQueueAround(songID) }
        guard let installation, installation.queue.count > 1 else { return scheduleAutoContinuationIfNeeded() }
        canonicalQueue = installation.canonicalQueue
        queueCanonicalIndices = installation.queueCanonicalIndices
        queue = installation.queue
        queueIndex = installation.queueIndex
        setQueueContinuation(installation.continuation)
        if shuffled { scheduleTVSmartShuffleArrangement(preservingLeadingCount: 1) }
        // 「接下来」要跟着换,已经在放的话后面几首的预取也重新排。
        refreshUpNext()
        persistPlaybackSession()
    }
}
#endif
