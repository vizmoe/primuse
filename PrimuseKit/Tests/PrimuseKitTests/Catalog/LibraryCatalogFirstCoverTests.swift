import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library catalog first cover probe")
struct LibraryCatalogFirstCoverTests {
    @Test("firstSongWithCover returns nil when no song has a cover and returns the first covered song in rowid order")
    func firstSongWithCoverRespectsOrderAndScope() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-cover-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("c.sqlite").path)

        #expect(try catalog.firstSongWithCover(in: .visibleMusic) == nil)

        var noCover1 = Song(
            id: "s-1", title: "No Cover 1", albumTitle: "A", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/a/1.flac", sourceID: "src-a"
        )
        noCover1.coverArtFileName = nil
        var emptyCover = Song(
            id: "s-2", title: "Empty Cover", albumTitle: "A", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/a/2.flac", sourceID: "src-a"
        )
        emptyCover.coverArtFileName = ""
        try catalog.apply(upserts: [noCover1, emptyCover])
        #expect(try catalog.firstSongWithCover(in: .visibleMusic) == nil)

        var disabledCover = Song(
            id: "s-3", title: "Disabled Cover", albumTitle: "B", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/b/3.flac", sourceID: "src-disabled"
        )
        disabledCover.coverArtFileName = "disabled.jpg"
        var coverFirst = Song(
            id: "s-4", title: "First Cover", albumTitle: "C", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/c/4.flac", sourceID: "src-a"
        )
        coverFirst.coverArtFileName = "cover-4.jpg"
        var coverSecond = Song(
            id: "s-5", title: "Second Cover", albumTitle: "D", artistName: "Art",
            duration: 120, fileFormat: .flac, filePath: "/d/5.flac", sourceID: "src-b"
        )
        coverSecond.coverArtFileName = "cover-5.jpg"
        try catalog.apply(upserts: [disabledCover, coverFirst, coverSecond])
        try catalog.setSourceEnabled(false, sourceID: "src-disabled")

        #expect(try catalog.firstSongWithCover(in: .visibleMusic)?.id == "s-4")
        #expect(try catalog.firstSongWithCover(in: LibrarySongScope(kinds: [.music], sourceID: "src-b"))?.id == "s-5")
        #expect(try catalog.firstSongWithCover(in: .everything)?.id == "s-3")
    }
}
