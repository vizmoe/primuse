import Foundation
import PrimuseKit

extension TVSourceScanner {
    func audiobookshelfStatus(for source: MusicSource, credential: SourceCredential?) async throws -> ServerCatalogScanStatus {
        try await withRoutedSource(source) { route in
            let client = AudiobookshelfServiceClient(source: route, credential: credential)
            let excluded = Set(source.excludedServerLibraryIDs)
            let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
            let snapshot = try await client.catalogChangeStatus(libraries: libraries)
            // 清单没变时,上次读不出来的书也该再试:隔一天只问那几本,有一本能读了才值得刷新一次。
            let unread = AudiobookshelfUnreadBooks(sourceID: source.id)
            let due = unread.dueForRetry().map(\.id)
            let readable = due.isEmpty ? [] : await client.readableItemIDs(among: due)
            if !due.isEmpty, readable.isEmpty { unread.noteRetry() }
            return ServerCatalogScanStatus(
                isScanning: false, itemCount: Int64(snapshot.itemCount),
                lastCompletedScanAt: nil, contentRevision: snapshot.contentRevision,
                changedItemCount: readable.isEmpty ? nil : readable.count
            )
        }
    }

    /// 服务器目录翻到一半,这一页没要到、隔一会儿多半就好的(见 `ScanTemporaryFailurePolicy`):原地再要几次,不从第一页重来。
    func askingAgain<Value>(_ operation: () async throws -> Value) async throws -> Value {
        try await ScanRequestRetryPolicy.asking(pauses: listingPauses.short, willAskAgain: { failures, wait, error in
            plog("↻ TV scan catalog page failed \(failures)x; asking again in \(wait)s: \(error.localizedDescription)")
        }, operation)
    }

    func scanAudiobookshelf(
        source: MusicSource,
        credential: SourceCredential?,
        existing: TVScanExistingSongCatalog,
        reread: Bool,
        retainsResultSongs: Bool = false,
        transport: AudiobookshelfRequestTransport? = nil,
        keepID: (String) -> Void,
        keepSong: (Song) -> Void,
        onSong: (Song) async throws -> Void
    ) async throws {
        let client = AudiobookshelfServiceClient(source: source, credential: credential, transport: transport)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
        let hints = audiobookEventHints[source.id] ?? []
        let unread = AudiobookshelfUnreadBooks(sourceID: source.id)
        let existingCount = try await Task.detached(priority: .utility) { try existing.songCount() }.value
        if !reread, existingCount > 0 {
            let deltaRows = try await Task.detached(priority: .utility) {
                try existing.audiobookshelfDeltaRows(isCancelled: { Task.isCancelled })
            }.value
            let delta: AudiobookshelfCatalogDelta?
            do {
                delta = try await client.catalogDelta(
                    libraries: libraries,
                    localCount: deltaRows.count,
                    forced: hints,
                    avoiding: unread.books,
                    legacyTitle: { deltaRows[$0].albumTitle }
                ) {
                    (deltaRows[$0].filePath, deltaRows[$0].revision)
                }
            } catch AudiobookshelfDeltaError.needsFullWalk {
                delta = nil
            }
            if let delta {
                unread.replace(with: delta.unreadBooks)
                if !delta.unreadBooks.isEmpty { plog("⚠️ TV abs refresh skipped \(delta.unreadBooks.count) unreadable item(s)") }
                for start in stride(from: 0, to: deltaRows.count, by: 500) {
                    try Task.checkCancellation()
                    let slice = Array(deltaRows[start..<min(deltaRows.count, start + 500)])
                    let (keptIDs, upgradedByID) = try await Task.detached(priority: .utility) { () -> ([String], [String: String]) in
                        let rows = slice.compactMap { row -> (LibraryCatalogAudiobookshelfScanRow, String)? in
                            guard let itemID = AudiobookshelfAPIProtocol.itemID(fromTrackPath: row.filePath),
                                  !delta.affectedItems.contains(itemID) else { return nil }
                            return (row, itemID)
                        }
                        let signatures = try delta.upgradedSignatures(for: Set(rows.map(\.1)))
                        var ids: [String] = []
                        var upgraded: [String: String] = [:]
                        ids.reserveCapacity(rows.count)
                        for (row, itemID) in rows {
                            ids.append(row.id)
                            if let signature = signatures[itemID] {
                                upgraded[row.id] = signature
                            }
                        }
                        return (ids, upgraded)
                    }.value
                    if retainsResultSongs || !upgradedByID.isEmpty {
                        let idsToFetch = retainsResultSongs ? keptIDs : Array(upgradedByID.keys)
                        let fetched = try await Task.detached(priority: .utility) {
                            try existing.songs(ids: idsToFetch)
                        }.value
                        let fetchedByID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        for id in keptIDs {
                            if var song = fetchedByID[id] {
                                if let signature = upgradedByID[id] {
                                    song.revision?.append(":" + signature)
                                    if !retainsResultSongs {
                                        try await onSong(song)
                                        continue
                                    }
                                }
                                keepSong(song)
                            } else {
                                keepID(id)
                            }
                        }
                    } else {
                        for id in keptIDs { keepID(id) }
                    }
                }
                let progress = delta.replacements.isEmpty ? [:] : await client.progressByItem()
                for change in delta.replacements {
                    try await publish(change.item, in: change.library, signature: change.signature,
                                      sourceID: source.id, progress: progress[change.item.id] ?? [], onSong: onSong)
                }
                indexed = delta.trackCount
                audiobookEventHints.removeValue(forKey: source.id)
                return
            }
        }

        // Bound expansion by the number of tracks, not the number of books.
        let progress = await client.progressByItem()
        unread.replace(with: [])
        var unreadRun = AudiobookshelfUnreadRun()
        for library in libraries {
            var walk = CatalogWalkDriftTracker()
            var received = 0, page = 0
            defer { if walk.driftObserved { catalogDriftObserved = true } }
            let size = AudiobookshelfServiceClient.pageSize
            while true {
                try Task.checkCancellation()
                let block = try await askingAgain {
                    try await client.libraryItemBlock(libraryID: library.id, blockIndex: page, blockSize: size)
                }
                walk.observeTotal(block.total)
                let previousCount = walk.admittedCount
                var start = 0
                while start < block.rows.count {
                    try Task.checkCancellation()
                    let n = AudiobookshelfCatalogPaging.expansionCount(
                        rows: block.rows[start...], isFirstPage: false,
                        songTarget: AudiobookshelfCatalogPaging.Configuration.standard.pageSongTarget,
                        maximumItems: await client.catalogExpansionPageLimit
                    )
                    let rows = Array(block.rows[start..<(start + n)])
                    let details = try await askingAgain { try await client.expandedCatalogItems(for: rows) }
                    try unreadRun.note(details)
                    if details.missingCount != 0 {
                        catalogDriftObserved = true
                        unread.add(details.unreadBooks(among: rows, in: library))
                        plog("⚠️ TV abs skipped \(details.missingCount) unreadable item(s) reason=\(details.unreadReason)")
                    }
                    for row in rows where walk.admit(row.id) {
                        guard let item = row.needsExpandedFetch ? details.items[row.id] : row else { continue }
                        if let count = row.reportedSongCount, count != item.reportedSongCount { catalogDriftObserved = true }
                        try await publish(item, in: library, signature: row.catalogSignature(in: library),
                                          sourceID: source.id, progress: progress[item.id] ?? [], onSong: onSong)
                    }
                    start += n
                }
                received += block.rows.count
                if !block.rows.isEmpty, previousCount == walk.admittedCount { walk.markStalled(); break }
                guard SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                    throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
                }
                if walk.isFinished(offset: received, rawCount: block.rows.count, pageSize: size) { break }
                page += 1
            }
        }
        if !catalogDriftObserved { audiobookEventHints.removeValue(forKey: source.id) }
    }

    private func publish(
        _ item: AudiobookshelfCatalogItem, in library: AudiobookshelfLibrary, signature: String,
        sourceID: String, progress: [AudiobookshelfMediaProgress], onSong: (Song) async throws -> Void
    ) async throws {
        let tracks = await Task.detached(priority: .utility) {
            item.catalogSongs(sourceID: sourceID, libraryID: library.id, signature: signature)
        }.value
        for track in tracks { try await onSong(track) }
        let episodeIndex = item.episodeIndex(forProgressCount: progress.count)
        for record in progress {
            try Task.checkCancellation()
            guard let stamp = record.lastUpdate else { continue }
            let entries: [SpokenWordStore.ServerProgress] = item.trackProgress(from: record, episodeIndex: episodeIndex).map { track in
                let id = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: item.id, kind: track.kind)
                return (TVScanPipelinePolicy.canonicalSongID(id), track.position, track.duration, track.isFinished, stamp)
            }
            await Self.adoptListeningProgress(entries, service: "Audiobookshelf")
        }
    }
}

private extension AudiobookshelfServiceClient {
    func progressByItem() async -> [String: [AudiobookshelfMediaProgress]] {
        Dictionary(grouping: (try? await mediaProgress()) ?? [], by: \.libraryItemID)
    }
}
