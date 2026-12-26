import Foundation
import Observation
import PrimuseKit

typealias AISongTaggingBatchStepExecutor = @MainActor (
    [SongAITaggingInputSong],
    SongAITaggingConfiguration,
    MusicIntelligenceService,
    AISongTaggingSettingsStore
) async -> AISongTaggingBatchStepOutcome

/// 全库 AI 批量自定义标签服务：通过 `LibraryCatalog.songPage` 按游标分页读取音乐曲目，
/// 不在内存中驻留整库数组或全库 ID 集合，支持暂停与跨启动断点续跑。
@MainActor
@Observable
final class AISongTaggingBatchService {
    private let ledger: UserDefaults

    private(set) var phase: Phase = .idle
    private(set) var checkpoint: Checkpoint

    @ObservationIgnored private let stepExecutor: AISongTaggingBatchStepExecutor?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private weak var activeLibrary: MusicLibrary?
    @ObservationIgnored private var runID: UInt64 = 0
    @ObservationIgnored private var wroteAnyInCurrentRun = false

    init(
        ledger: UserDefaults = LibraryMaintenanceDefaults.store,
        stepExecutor: AISongTaggingBatchStepExecutor? = nil
    ) {
        self.ledger = ledger
        self.stepExecutor = stepExecutor
        let loaded = Self.loadCheckpoint(from: ledger)
        checkpoint = loaded
        if loaded.cursorRowID > 0 {
            phase = .paused
        }
    }
}

extension AISongTaggingBatchService {
    static let shared = AISongTaggingBatchService()
    nonisolated static let checkpointStorageKey = "ai.songTagging.batchCheckpoint.v1"

    nonisolated private static let catalogPageSize = 80
    nonisolated private static let minimumBatchSpacing: TimeInterval = 0.8
    nonisolated private static let maxTransientRetries = 3
    nonisolated private static let maxConsecutiveBatchFailures = 5

    enum Phase: Equatable, Sendable {
        case idle
        case running
        case paused
        case waitingRateLimit(until: Date)
        case completed
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .running, .waitingRateLimit: true
            case .idle, .paused, .completed, .failed: false
            }
        }
    }

    struct Checkpoint: Codable, Equatable, Sendable {
        var cursorRowID: Int32 = 0
        var totalSongsEstimate: Int = 0
        var scannedCount: Int = 0
        var taggedCount: Int = 0
        var skippedCount: Int = 0
        var failedCount: Int = 0
        var lastProviderName: String?
        var updatedAt: Date = Date()

        var hasResumeCursor: Bool { cursorRowID > 0 }
    }

    var isRunning: Bool { phase.isRunning }

    func startOrResume(
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        settings: AISongTaggingSettingsStore? = nil
    ) {
        let resolvedSettings = settings ?? .shared
        guard !isRunning else { return }
        if !checkpoint.hasResumeCursor {
            checkpoint = Checkpoint(updatedAt: Date())
        }
        activeLibrary = library
        wroteAnyInCurrentRun = false
        phase = .running
        runID &+= 1
        let currentRun = runID
        task = Task { [weak self] in
            await self?.runLoop(
                run: currentRun,
                library: library,
                intelligence: intelligence,
                settings: resolvedSettings
            )
        }
    }

    func restartFromBeginning(
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        settings: AISongTaggingSettingsStore? = nil
    ) {
        stopTask(nextPhase: .idle, clearCheckpoint: true)
        startOrResume(library: library, intelligence: intelligence, settings: settings)
    }

    func pause() {
        guard isRunning else { return }
        stopTask(nextPhase: checkpoint.hasResumeCursor ? .paused : .idle, clearCheckpoint: false)
    }

    func resetCheckpoint() {
        guard !isRunning else { return }
        checkpoint = Checkpoint(updatedAt: Date())
        ledger.removeObject(forKey: Self.checkpointStorageKey)
        phase = .idle
    }

    private func stopTask(nextPhase: Phase, clearCheckpoint: Bool) {
        runID &+= 1
        task?.cancel()
        task = nil
        if clearCheckpoint {
            checkpoint = Checkpoint(updatedAt: Date())
            ledger.removeObject(forKey: Self.checkpointStorageKey)
        } else {
            persistCheckpoint()
        }
        flushLibraryAndIntentsIfNeeded()
        phase = nextPhase
    }

    private func flushLibraryAndIntentsIfNeeded() {
        guard wroteAnyInCurrentRun, let library = activeLibrary else { return }
        wroteAnyInCurrentRun = false
        library.flushDeferredLibraryMaintenance(force: true)
        ListeningIntentService.shared.refreshNow(library: library)
    }

    private func runLoop(
        run: UInt64,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        settings: AISongTaggingSettingsStore
    ) async {
        guard let reader = await library.catalogReaderCaughtUp() else {
            guard runID == run else { return }
            phase = .failed(String(localized: "ai_song_tagging_error_catalog_unavailable"))
            task = nil
            return
        }

        if checkpoint.totalSongsEstimate == 0 || checkpoint.cursorRowID == 0 {
            if let total = try? await reader.read(qos: .utility, { try $0.songCount(.visibleMusic) }) {
                checkpoint.totalSongsEstimate = total
                persistCheckpoint()
            }
        }

        var consecutiveFailures = 0
        var nextAllowedAt = Date.distantPast

        while !Task.isCancelled, runID == run {
            #if os(iOS) || os(macOS)
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 2)
            #endif
            guard !Task.isCancelled, runID == run else { return }

            let afterRowID = checkpoint.cursorRowID
            let page: [(rowid: Int32, song: Song)]
            do {
                page = try await reader.songPage(.visibleMusic, after: afterRowID, limit: Self.catalogPageSize)
            } catch {
                guard runID == run else { return }
                flushLibraryAndIntentsIfNeeded()
                phase = .failed(error.localizedDescription)
                task = nil
                return
            }

            if page.isEmpty {
                guard runID == run else { return }
                checkpoint.cursorRowID = 0
                checkpoint.updatedAt = Date()
                persistCheckpoint()
                flushLibraryAndIntentsIfNeeded()
                phase = .completed
                task = nil
                plog("🏷️ AI song tagging batch completed tagged=\(checkpoint.taggedCount) skipped=\(checkpoint.skippedCount) failed=\(checkpoint.failedCount)")
                return
            }

            let config = settings.configuration.normalized()
            let providerIsOnDevice = intelligence.songTaggingCandidateProviders(
                preferredProviderID: settings.preferredProviderID,
                preferredModel: settings.preferredModel
            ).first?.backend == .appleOnDevice
            let chunkSize = providerIsOnDevice
                ? SongAITaggingAIExchange.onDeviceBatchSize
                : SongAITaggingAIExchange.batchSize

            var pendingChunk: [(rowid: Int32, song: Song)] = []
            var pageSkipped = 0
            var skippedCursor: Int32?

            for entry in page {
                guard !Task.isCancelled, runID == run else { return }
                if !SongAITaggingPolicy.needsTagging(mood: entry.song.mood, onlyUntaggedSongs: config.onlyUntaggedSongs) {
                    if pendingChunk.isEmpty {
                        skippedCursor = entry.rowid
                    }
                    pageSkipped += 1
                    continue
                }
                if pageSkipped > 0 {
                    var draft = checkpoint
                    if let skippedCursor { draft.cursorRowID = skippedCursor }
                    draft.scannedCount += pageSkipped
                    draft.skippedCount += pageSkipped
                    checkpoint = draft
                    pageSkipped = 0
                    skippedCursor = nil
                }
                pendingChunk.append(entry)
                if pendingChunk.count >= chunkSize {
                    let stepResult = await processChunk(
                        pendingChunk,
                        configuration: config,
                        reader: reader,
                        library: library,
                        intelligence: intelligence,
                        settings: settings,
                        run: run,
                        nextAllowedAt: &nextAllowedAt,
                        consecutiveFailures: &consecutiveFailures
                    )
                    pendingChunk.removeAll(keepingCapacity: true)
                    if !stepResult { return }
                }
            }

            if pageSkipped > 0 {
                var draft = checkpoint
                if pendingChunk.isEmpty, let skippedCursor { draft.cursorRowID = skippedCursor }
                draft.scannedCount += pageSkipped
                draft.skippedCount += pageSkipped
                checkpoint = draft
            }

            if !pendingChunk.isEmpty {
                let stepResult = await processChunk(
                    pendingChunk,
                    configuration: config,
                    reader: reader,
                    library: library,
                    intelligence: intelligence,
                    settings: settings,
                    run: run,
                    nextAllowedAt: &nextAllowedAt,
                    consecutiveFailures: &consecutiveFailures
                )
                pendingChunk.removeAll(keepingCapacity: true)
                if !stepResult { return }
            }

            if let lastRowID = page.last?.rowid, checkpoint.cursorRowID < lastRowID {
                checkpoint.cursorRowID = lastRowID
            }
            checkpoint.updatedAt = Date()
            persistCheckpoint()
        }
    }

    /// 处理一批需要打标的歌曲。返回 `true` 继续扫描后续批次，`false` 表示已暂停或因致命错误停止（保留断点游标）。
    private func processChunk(
        _ chunk: [(rowid: Int32, song: Song)],
        configuration: SongAITaggingConfiguration,
        reader: LibraryCatalogReader,
        library: MusicLibrary,
        intelligence: MusicIntelligenceService,
        settings: AISongTaggingSettingsStore,
        run: UInt64,
        nextAllowedAt: inout Date,
        consecutiveFailures: inout Int
    ) async -> Bool {
        let inputs = await Task.detached(priority: .utility) {
            chunk.map { MusicIntelligenceService.songTaggingInput(from: $0.song) }
        }.value
        var attempt = 1

        while !Task.isCancelled, runID == run {
            let now = Date()
            if nextAllowedAt.timeIntervalSinceReferenceDate > now.timeIntervalSinceReferenceDate {
                let waitSeconds = nextAllowedAt.timeIntervalSince(now)
                if waitSeconds > 1.2 {
                    phase = .waitingRateLimit(until: nextAllowedAt)
                }
                try? await Task.sleep(for: .seconds(waitSeconds))
                guard !Task.isCancelled, runID == run else { return false }
                phase = .running
            }
            nextAllowedAt = Date().addingTimeInterval(Self.minimumBatchSpacing)

            let batchStarted = ContinuousClock.now
            let outcome: AISongTaggingBatchStepOutcome
            if let stepExecutor {
                outcome = await stepExecutor(inputs, configuration, intelligence, settings)
            } else {
                outcome = await intelligence.generateSongCustomTagsBatch(
                    inputs,
                    configuration: configuration,
                    settings: settings
                )
            }
            guard !Task.isCancelled, runID == run else { return false }

            switch outcome {
            case .success(let proposals, let providerName):
                consecutiveFailures = 0
                let applied = await applyProposals(
                    proposals,
                    chunk: chunk,
                    configuration: configuration,
                    reader: reader,
                    library: library
                )
                guard !Task.isCancelled, runID == run else { return false }
                var draft = checkpoint
                if !providerName.isEmpty {
                    draft.lastProviderName = providerName
                }
                draft.scannedCount += chunk.count
                draft.taggedCount += applied
                draft.failedCount += max(0, chunk.count - proposals.count)
                if let lastRowID = chunk.last?.rowid {
                    draft.cursorRowID = lastRowID
                }
                draft.updatedAt = Date()
                checkpoint = draft
                persistCheckpoint()
                let elapsedMS = Int(batchStarted.duration(to: .now).components.seconds * 1_000)
                plog("🏷️ AI song tagging chunk done size=\(chunk.count) proposals=\(proposals.count) applied=\(applied) provider=\(providerName) elapsed_ms=\(elapsedMS)")
                return true

            case .failed(let failure, let retryAt):
                switch classifyFailure(failure, attempt: attempt, retryAt: retryAt) {
                case .retry(let wait):
                    attempt += 1
                    nextAllowedAt = Date().addingTimeInterval(wait)
                case .skipChunk:
                    consecutiveFailures += 1
                    checkpoint.scannedCount += chunk.count
                    checkpoint.failedCount += chunk.count
                    if let lastRowID = chunk.last?.rowid {
                        checkpoint.cursorRowID = lastRowID
                    }
                    checkpoint.updatedAt = Date()
                    persistCheckpoint()
                    if consecutiveFailures >= Self.maxConsecutiveBatchFailures {
                        flushLibraryAndIntentsIfNeeded()
                        phase = .failed(failureMessage(for: failure))
                        task = nil
                        return false
                    }
                    return true
                case .haltPreservingCursor:
                    persistCheckpoint()
                    flushLibraryAndIntentsIfNeeded()
                    phase = .failed(failureMessage(for: failure))
                    task = nil
                    return false
                }
            }
        }
        return false
    }

    private func applyProposals(
        _ proposals: [SongAITaggingProposal],
        chunk: [(rowid: Int32, song: Song)],
        configuration: SongAITaggingConfiguration,
        reader: LibraryCatalogReader,
        library: MusicLibrary
    ) async -> Int {
        guard !proposals.isEmpty else { return 0 }
        let snapshotSongs = chunk.map(\.song)
        let targetIDs = proposals.map(\.songID)
        let liveByID = (try? await reader.songsByID(targetIDs)) ?? [:]
        let updatedRows = await Task.detached(priority: .utility) { () -> [Song] in
            let proposalsByID = Dictionary(proposals.map { ($0.songID, $0) }, uniquingKeysWith: { first, _ in first })
            let stampDate = Date()
            var rows: [Song] = []
            rows.reserveCapacity(proposals.count)
            for snapshotSong in snapshotSongs {
                guard let proposal = proposalsByID[snapshotSong.id] else { continue }
                let liveSong = liveByID[snapshotSong.id] ?? snapshotSong
                if configuration.onlyUntaggedSongs,
                   !SongAITaggingPolicy.needsTagging(mood: liveSong.mood, onlyUntaggedSongs: true) {
                    continue
                }
                let merged = SongAITaggingPolicy.mergedMood(
                    tags: proposal.tags,
                    existingMood: liveSong.mood,
                    writeMode: configuration.writeMode
                )
                guard merged != liveSong.mood else { continue }
                var nextSong = liveSong
                nextSong.mood = merged
                nextSong = SongUserMetadataPolicy.stampingUserEdit(
                    original: liveSong,
                    updated: nextSong,
                    at: stampDate
                )
                rows.append(nextSong)
            }
            return rows
        }.value

        guard !updatedRows.isEmpty, !Task.isCancelled else { return 0 }
        #if os(iOS) || os(macOS)
        await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 2)
        #endif
        guard !Task.isCancelled else { return 0 }
        library.replaceSongs(updatedRows, maintenance: .deferredIncremental)
        wroteAnyInCurrentRun = true
        return updatedRows.count
    }

    private enum FailureDecision {
        case retry(TimeInterval)
        case skipChunk
        case haltPreservingCursor
    }

    private func classifyFailure(
        _ failure: AILibraryContentFailure,
        attempt: Int,
        retryAt: Date?
    ) -> FailureDecision {
        switch failure {
        case .notConfigured, .needsConsent, .builtInNotOffered:
            return .haltPreservingCursor
        case .noTasteProfile:
            return .skipChunk
        case .failed(let reason):
            switch reason {
            case .dailyLimit, .monthlyLimit, .regionRestricted, .deviceRegistration, .authentication:
                return .haltPreservingCursor
            case .minuteLimit, .busy:
                guard attempt <= Self.maxTransientRetries else { return .haltPreservingCursor }
                let now = Date()
                if let retryAt, retryAt.timeIntervalSinceReferenceDate > now.timeIntervalSinceReferenceDate {
                    let wait = min(retryAt.timeIntervalSince(now), 90)
                    return .retry(max(2, wait))
                }
                return .retry(TimeInterval(attempt * 5))
            case .network:
                guard attempt <= Self.maxTransientRetries else { return .haltPreservingCursor }
                return .retry(TimeInterval(attempt * 3))
            case .empty, .unavailable, .upstream:
                if attempt < 2 {
                    return .retry(2)
                }
                return .skipChunk
            }
        }
    }

    private func failureMessage(for failure: AILibraryContentFailure) -> String {
        switch failure {
        case .notConfigured, .builtInNotOffered:
            return String(localized: "ai_song_tagging_status_no_service")
        case .needsConsent:
            return String(localized: "tag_tidy_ai_consent_needed")
        case .noTasteProfile:
            return String(localized: "ai_song_tagging_error_batch_failed")
        case .failed(let reason):
            switch reason {
            case .dailyLimit, .monthlyLimit:
                return String(localized: "ai_song_tagging_error_quota")
            case .minuteLimit, .busy:
                return String(localized: "ai_song_tagging_error_rate_limited")
            case .authentication:
                return String(localized: "ai_song_tagging_error_auth")
            case .network:
                return String(localized: "ai_error_connection")
            case .regionRestricted:
                return String(localized: "ai_region_unavailable_title")
            default:
                return String(localized: "ai_song_tagging_error_batch_failed")
            }
        }
    }

    private func persistCheckpoint() {
        guard let data = try? JSONEncoder().encode(checkpoint) else { return }
        ledger.set(data, forKey: Self.checkpointStorageKey)
    }

    private nonisolated static func loadCheckpoint(from ledger: UserDefaults) -> Checkpoint {
        guard let data = ledger.data(forKey: checkpointStorageKey),
              let decoded = try? JSONDecoder().decode(Checkpoint.self, from: data) else {
            return Checkpoint()
        }
        return decoded
    }
}
