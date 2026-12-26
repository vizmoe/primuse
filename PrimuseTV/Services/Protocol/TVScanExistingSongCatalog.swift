#if os(tvOS)
import Foundation
import PrimuseKit

/// 扫描要对照的歌从曲库里读不出来。这不等于「库里没有这些歌」:当成没有,手动改过的资料、旧的 id、读不出的 CUE 留着的分轨
/// 都会被新扫的一行冲掉,所以扫描在这里停下,下次接着扫。文案同扫描开始时读不了曲库的那一句。
struct TVScanStoredSongsUnreadable: LocalizedError {
    var errorDescription: String? { PMString("ext.tv.persistence.failed") }
}

/// On-demand lookup facade for `TVSourceScanner` backed by SQLite `LibraryCatalog`
/// plus an optional small inline array (locally removed file segments or test fixtures).
/// Eliminates materializing whole-source `[Song]` arrays during tvOS scans.
///
/// Every lookup throws when the catalog cannot be read; none of them answers "no such song" instead.
struct TVScanExistingSongCatalog: Sendable {
    let sourceID: String
    let catalog: LibraryCatalog?
    // crash-pattern: allow library-array-property 生产路径仅含本机移除的极少分段条目，或单测小样本
    let inlineSongs: [Song]
    private let inlineByID: [String: Int]
    private let inlineByLocation: [String: Int]

    init(sourceID: String, catalog: LibraryCatalog?, inlineSongs: [Song]) {
        self.sourceID = sourceID
        self.catalog = catalog
        self.inlineSongs = inlineSongs
        var byID: [String: Int] = [:]
        var byLocation: [String: Int] = [:]
        byID.reserveCapacity(inlineSongs.count)
        byLocation.reserveCapacity(inlineSongs.count)
        for (index, song) in inlineSongs.enumerated() {
            let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
            if byID[canonical] == nil { byID[canonical] = index }
            if byID[song.id] == nil { byID[song.id] = index }
            let loc = Self.locationKey(song)
            if byLocation[loc] == nil { byLocation[loc] = index }
        }
        self.inlineByID = byID
        self.inlineByLocation = byLocation
    }

    nonisolated static func locationKey(_ song: Song) -> String {
        [
            song.sourceID,
            song.filePath,
            song.cueSheetPath ?? "",
            song.isCueTrack ? song.trackNumber.map(String.init) ?? "" : "",
        ].joined(separator: "\u{1F}")
    }

    /// nil: there is no catalog behind this scan (fixtures); the inline songs are all there is.
    private nonisolated func stored<Value>(_ read: (LibraryCatalog) throws -> Value) throws -> Value? {
        guard let catalog else { return nil }
        do {
            return try read(catalog)
        } catch let error as CancellationError {
            throw error
        } catch {
            plog("⚠️ TV scan could not read stored songs: \(error)")
            throw TVScanStoredSongsUnreadable()
        }
    }

    nonisolated func songCount() throws -> Int {
        try stored { try $0.songCount(.source(sourceID)) } ?? inlineSongs.count
    }

    /// 这些路径上的文件在库里此刻记着的 id(哪个文件看 `TVSnapshotSongIDMatcher.fileIdentity`)。
    /// 开头有没有斜杠算同一个文件(S3 在手机上存对象键,在电视上存浏览路径),目录却是照原样查的,所以两种写法都问。
    nonisolated func storedIDsByFile(filePaths: [String]) throws -> [String: String] {
        let bare = filePaths.map { String($0.drop { $0 == "/" }) }
        let paths = Set(filePaths).union(bare).union(bare.map { "/" + $0 })
        let rows = try stored { try $0.existingScanSongs(sourceID: sourceID, ids: [], filePaths: paths) } ?? []
        return Dictionary(rows.map { (TVSnapshotSongIDMatcher.fileIdentity(of: $0), $0.id) },
                          uniquingKeysWith: { first, _ in first })
    }

    /// Resolves existing songs matching a small batch of candidate IDs and file paths.
    nonisolated func lookupBatch(
        ids: [String],
        filePaths: [String]
    ) throws -> (byID: [String: Song], byLocation: [String: Song]) {
        var byID: [String: Song] = [:]
        var byLocation: [String: Song] = [:]
        if !ids.isEmpty || !filePaths.isEmpty,
           let rows = try stored({ try $0.existingScanSongs(sourceID: sourceID, ids: ids, filePaths: filePaths) }) {
            byID.reserveCapacity(rows.count)
            byLocation.reserveCapacity(rows.count)
            for song in rows {
                let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
                if byID[canonical] == nil { byID[canonical] = song }
                if byID[song.id] == nil { byID[song.id] = song }
                let loc = Self.locationKey(song)
                if byLocation[loc] == nil { byLocation[loc] = song }
            }
        }
        if !inlineSongs.isEmpty {
            for id in ids {
                if byID[id] == nil, let idx = inlineByID[id] {
                    byID[id] = inlineSongs[idx]
                }
            }
            if !filePaths.isEmpty {
                let wantedPaths = Set(filePaths)
                for song in inlineSongs where wantedPaths.contains(song.filePath) {
                    let canonical = TVScanPipelinePolicy.canonicalSongID(song.id)
                    if byID[canonical] == nil { byID[canonical] = song }
                    if byID[song.id] == nil { byID[song.id] = song }
                    let loc = Self.locationKey(song)
                    if byLocation[loc] == nil { byLocation[loc] = song }
                }
            }
        }
        return (byID, byLocation)
    }

    /// Resolves a single candidate when already backed by an in-memory map or inline fallback.
    nonisolated func existingMatch(
        for candidate: Song,
        batchByID: [String: Song],
        batchByLocation: [String: Song]
    ) -> Song? {
        if let hit = batchByID[candidate.id] { return hit }
        let loc = Self.locationKey(candidate)
        if let hit = batchByLocation[loc] { return hit }
        if let idx = inlineByID[candidate.id] ?? inlineByLocation[loc] {
            return inlineSongs[idx]
        }
        return nil
    }

    nonisolated func cueSongs(forFilePaths filePaths: [String]) throws -> [String: [Song]] {
        guard !filePaths.isEmpty else { return [:] }
        var result = try stored { try $0.scanCueSongs(sourceID: sourceID, filePaths: filePaths) } ?? [:]
        if !inlineSongs.isEmpty {
            let wanted = Set(filePaths)
            for song in inlineSongs where song.sourceID == sourceID && song.isCueTrack && wanted.contains(song.filePath) {
                var list = result[song.filePath] ?? []
                if !list.contains(where: { $0.id == song.id }) {
                    list.append(song)
                    result[song.filePath] = list
                }
            }
        }
        return result
    }

    /// 以前扫进来、落在系统文件夹(`@eaDir`、回收站)里的歌,按那一层文件夹的路径分好,多半一首也没有。
    /// 每次扫描只走这一遍:群晖的每个文件夹里都有 `@eaDir`,逐个去问等于把整个源走上几千遍。
    /// 路径的写法同列目录时的那个文件夹(NFS 的浏览路径是编过码的,不能拿前缀去比)。
    nonisolated func songIDsBySystemFolder() throws -> [String: [String]] {
        var grouped: [String: [String]] = [:]
        func group(_ id: String, _ path: String) {
            for folder in TVNFSPathPolicy.systemFolders(enclosing: path) {
                grouped[folder, default: []].append(TVScanPipelinePolicy.canonicalSongID(id))
            }
        }
        _ = try stored {
            try $0.forEachSongIdentity(.source(sourceID)) { _, id, path in
                try Task.checkCancellation()
                group(id, path)
                return true
            }
        }
        for song in inlineSongs { group(song.id, song.filePath) }
        return grouped
    }

    nonisolated func songs(ids: [String]) throws -> [Song] {
        guard !ids.isEmpty else { return [] }
        var byID: [String: Song] = [:]
        for start in stride(from: 0, to: ids.count, by: LibraryScale.importBatchSize) {
            let slice = Array(ids[start..<min(ids.count, start + LibraryScale.importBatchSize)])
            for song in try stored({ try $0.existingScanSongs(sourceID: sourceID, ids: slice, filePaths: []) }) ?? [] {
                byID[TVScanPipelinePolicy.canonicalSongID(song.id)] = song
                byID[song.id] = song
            }
        }
        for id in ids where byID[id] == nil {
            if let idx = inlineByID[id] { byID[id] = inlineSongs[idx] }
        }
        return ids.compactMap { byID[$0] }
    }

    /// Lightweight `(existingIDs, songIDsByServerSongID)` for Subsonic/Navidrome ID carry-over
    /// without materializing whole-source `[Song]`.
    /// Navidrome 升级后还要按路径里的服务端 ID 接回旧行。
    nonisolated func subsonicIdentityContext(
        isSubsonicFamily: Bool,
        isCancelled: () -> Bool = { false }
    ) throws -> (existingIDs: Set<String>, songIDsByServerSongID: [String: String]) {
        guard isSubsonicFamily else { return ([], [:]) }
        var existingIDs = Set<String>()
        var entries: [(String, String)] = []
        if let rows = try stored({ try $0.scanSourceIdentities(sourceID: sourceID, isCancelled: isCancelled) }) {
            existingIDs.reserveCapacity(rows.count + inlineSongs.count)
            entries.reserveCapacity(rows.count + inlineSongs.count)
            for row in rows {
                existingIDs.insert(TVScanPipelinePolicy.canonicalSongID(row.id))
                entries.append((row.id, row.filePath))
            }
        }
        for song in inlineSongs {
            existingIDs.insert(TVScanPipelinePolicy.canonicalSongID(song.id))
            entries.append((song.id, song.filePath))
        }
        let carried = SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(
            entries: entries,
            matching: nil,
            canonicalID: { NavidromeCanonicalIDPolicy.canonicalID($0) }
        )
        return (existingIDs, carried)
    }

    nonisolated func songloftSignature(isCancelled: () -> Bool = { false }) throws -> TVSongloftBaseline.LocalSignature {
        var result = TVSongloftBaseline.LocalSignature()
        let walked: Void? = try stored {
            try $0.forEachScanIdentityRevision(sourceID: sourceID) { row in
                if isCancelled() { return false }
                result.add(id: row.id, revision: row.revision)
                return true
            }
            if isCancelled() { throw CancellationError() }
        }
        guard walked == nil else { return result }
        for song in inlineSongs {
            if isCancelled() { throw CancellationError() }
            result.add(song)
        }
        return result
    }

    nonisolated func audiobookshelfDeltaRows(
        isCancelled: () -> Bool = { false }
    ) throws -> [LibraryCatalogAudiobookshelfScanRow] {
        try stored { try $0.scanAudiobookshelfDeltaRows(sourceID: sourceID, isCancelled: isCancelled) } ?? inlineSongs.map {
            LibraryCatalogAudiobookshelfScanRow(
                id: $0.id,
                filePath: $0.filePath,
                revision: $0.revision,
                albumTitle: $0.albumTitle
            )
        }
    }
}

/// Bounded temporary disk spool for server-catalog enrichment passes so streaming
/// scans (`Subsonic`/`Navidrome`) never hold a full-source `[Song]` array in RAM.
private final class TVEnrichmentSongSpool {
    private static let flushThresholdBytes = 256 * 1024

    let url: URL
    private var writeHandle: FileHandle?
    private var readHandle: FileHandle?
    private var buffer = Data()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var writtenCount = 0

    init(scanID: UUID) throws {
        let dir = FileManager.default.temporaryDirectory
        let fileURL = dir.appendingPathComponent("tv-enrichment-spool-\(scanID.uuidString).bin")
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        self.url = fileURL
        self.writeHandle = try FileHandle(forWritingTo: fileURL)
        self.buffer.reserveCapacity(Self.flushThresholdBytes)
    }

    func append(_ song: Song) throws {
        guard song.serverCatalogAlbum != nil else { return }
        try autoreleasepool {
            let payload = try encoder.encode(song)
            guard payload.count <= Int(UInt32.max) else { return }
            var length = UInt32(payload.count).littleEndian
            withUnsafeBytes(of: &length) { buffer.append(contentsOf: $0) }
            buffer.append(payload)
            writtenCount += 1
            if buffer.count >= Self.flushThresholdBytes {
                try flush()
            }
        }
    }

    func flush() throws {
        guard !buffer.isEmpty, let writeHandle else { return }
        try writeHandle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func finishWriting() throws {
        try flush()
        try writeHandle?.close()
        writeHandle = nil
        buffer.removeAll(keepingCapacity: false)
    }

    func openForReading() throws {
        try finishWriting()
        guard writtenCount > 0 else { return }
        readHandle = try FileHandle(forReadingFrom: url)
    }

    func nextSong() throws -> Song? {
        guard let readHandle else { return nil }
        return try autoreleasepool {
            guard let header = try readHandle.read(upToCount: 4), header.count == 4 else {
                return nil
            }
            let length = header.withUnsafeBytes { raw -> Int in
                Int(UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self)))
            }
            guard length > 0,
                  let payload = try readHandle.read(upToCount: length),
                  payload.count == length else {
                return nil
            }
            return try decoder.decode(Song.self, from: payload)
        }
    }

    func cleanup() {
        try? writeHandle?.close()
        writeHandle = nil
        try? readHandle?.close()
        readHandle = nil
        buffer.removeAll(keepingCapacity: false)
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        cleanup()
    }
}

extension TVSourceScanner {
    /// 服务器曲库的一批歌对上库里此刻的行。`hasAlbumDetails`:走完以后带着专辑补充信息再交来的那一次。
    nonisolated static func reconciledServerSong(
        existing: Song?, candidate: Song, hasAlbumDetails: Bool, rereadMetadata: Bool
    ) -> Song {
        if rereadMetadata { return rereadServerSong(existing: existing, incoming: candidate) }
        return hasAlbumDetails
            ? TVScanPipelinePolicy.applyingAlbumDetails(from: candidate, to: existing)
            : TVScanPipelinePolicy.reconciledSkeleton(existing: existing, candidate: candidate)
    }

    nonisolated static func rereadServerSong(existing: Song?, incoming: Song) -> Song {
        var song = incoming
        if let existing {
            if !ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: incoming) {
                song.coverArtFileName = song.coverArtFileName ?? ServerChapterFilePolicy.coverToKeep(from: existing, listed: incoming)
                song.artistArtworkFileName = song.artistArtworkFileName ?? existing.artistArtworkFileName
                song.lyricsFileName = song.lyricsFileName ?? existing.lyricsFileName
                song.lyricsText = song.lyricsText ?? existing.lyricsText
                song.mvPath = song.referencedMusicVideoPath ?? existing.referencedMusicVideoPath
                song.bitRate = song.bitRate ?? existing.bitRate
                song.sampleRate = song.sampleRate ?? existing.sampleRate
                song.bitDepth = song.bitDepth ?? existing.bitDepth
                song.contentMetadata = SongContentMetadata.merging(previous: existing.contentMetadata, incoming: incoming.contentMetadata)
                song.audioCodec = song.audioCodec ?? existing.audioCodec
                song.replayGainTrackGain = song.replayGainTrackGain ?? existing.replayGainTrackGain
                song.replayGainTrackPeak = song.replayGainTrackPeak ?? existing.replayGainTrackPeak
                song.replayGainAlbumGain = song.replayGainAlbumGain ?? existing.replayGainAlbumGain
                song.replayGainAlbumPeak = song.replayGainAlbumPeak ?? existing.replayGainAlbumPeak
                if song.duration <= 0 { song.duration = existing.duration }
            }
            song = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: song)
            song = ServerSongCatalogMergePolicy.mergingAddedDates(
                existing: existing, incoming: incoming, into: song
            )
        }
        MusicLibrary.fillDerivedIDs(&song)
        return song
    }

    /// Streams a connector catalog directly into `onSong` without accumulating a
    /// full-source `[Song]` array in RAM. Connectors requiring post-walk
    /// `ServerCatalogEnrichingConnector` reconciliation spool only album-tagged
    /// tracks to a temporary file and stream them back one-by-one.
    ///
    /// `onAlbumDetails` 收走完以后带着专辑补充信息再交来一次的同一首歌(见 `TVScanPipelinePolicy.applyingAlbumDetails`);
    /// 不给就和其他歌一样交给 `onSong`。
    func collectCatalogStreaming(
        from connector: any SongScanningConnector,
        onAlbumDetails: ((Song) async throws -> Void)? = nil,
        onSong: (Song) async throws -> Void
    ) async throws {
        try await connector.connect()
        defer { Task { await connector.disconnect() } }
        let enrichmentProvider = connector as? any ServerCatalogEnrichingConnector
        let enrichmentScanID = UUID()
        let revision = enrichmentProvider == nil
            ? nil
            : try? await (connector as? any ResumablePagedSongCatalogConnector)?.stableSongCatalogRevision()
        try await enrichmentProvider?.beginCatalogEnrichment(scanID: enrichmentScanID, revision: revision)
        defer { Task { await enrichmentProvider?.endCatalogEnrichment(scanID: enrichmentScanID) } }
        let spool = enrichmentProvider != nil ? try TVEnrichmentSongSpool(scanID: enrichmentScanID) : nil
        defer { spool?.cleanup() }
        for try await scanned in try await connector.scanSongs(from: "/") {
            try Task.checkCancellation()
            try spool?.append(scanned.song)
            try await onSong(scanned.song)
        }
        try spool?.finishWriting()
        if let enrichment = try await enrichmentProvider?.finishCatalogEnrichment(scanID: enrichmentScanID, progress: nil),
           !enrichment.albums.isEmpty,
           let spool {
            try spool.openForReading()
            while let song = try spool.nextSong() {
                try Task.checkCancellation()
                let enriched = enrichment.applying(to: song)
                if enriched != song {
                    if let onAlbumDetails { try await onAlbumDetails(enriched) } else { try await onSong(enriched) }
                }
            }
        }
        if let driftReporter = connector as? any CatalogDriftReportingConnector,
           await driftReporter.takeCatalogDriftObservation() {
            catalogDriftObserved = true
        }
    }
}
#endif
