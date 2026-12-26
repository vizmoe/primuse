import Foundation
import Testing
@testable import PrimuseKit

private struct MoodIntentTestSong: ListeningSongTraits {
    var id: String
    var albumID: String?
    var albumTitle: String?
    var artistName: String?
    var albumArtistName: String?
    var genre: String?
    var mood: String?
    var year: Int?
    var duration: TimeInterval = 240
    var dateAdded: Date = Date(timeIntervalSince1970: 1_700_000_000)
    var trackNumber: Int?
    var discNumber: Int?
    var cueSheetPath: String?
    var coverArtFileName: String?
    var isPlayable: Bool = true
}

@Suite("Listening mood custom tag classification")
struct ListeningMoodClassifierTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test("Slow or melancholic pop ballads with custom tags are excluded from workout and matched to calm or bedtime")
    func popBalladsDoNotPolluteWorkout() {
        let history = ListeningHistoryIndex.empty(now: now)
        let sadPopBallad = MoodIntentTestSong(
            id: "ballad-1",
            genre: "流行",
            mood: "悲伤; 流行; 钢琴; 深夜",
            duration: 245
        )
        let romanticPop = MoodIntentTestSong(
            id: "ballad-2",
            genre: "Pop",
            mood: "流行; 浪漫; 思念; 90年代",
            duration: 230
        )
        let calmPop = MoodIntentTestSong(
            id: "calm-pop",
            genre: "流行",
            mood: "舒缓; 治愈; 咖啡厅",
            duration: 220
        )
        let workoutPop = MoodIntentTestSong(
            id: "workout-pop",
            genre: "流行",
            mood: "流行; 动感; 运动; 鼓点",
            duration: 210
        )

        let workoutRule = BuiltInListeningIntent.workout.rule!
        let calmRule = BuiltInListeningIntent.calm.rule!
        let focusRule = BuiltInListeningIntent.focus.rule!
        let bedtimeRule = BuiltInListeningIntent.bedtime.rule!

        #expect(!ListeningIntentEngine.matches(sadPopBallad, rule: workoutRule, families: [.pop], history: history))
        #expect(ListeningIntentEngine.matches(sadPopBallad, rule: bedtimeRule, families: [.pop], history: history))

        #expect(!ListeningIntentEngine.matches(romanticPop, rule: workoutRule, families: [.pop], history: history))

        #expect(!ListeningIntentEngine.matches(calmPop, rule: workoutRule, families: [.pop], history: history))
        #expect(ListeningIntentEngine.matches(calmPop, rule: calmRule, families: [.pop], history: history))
        #expect(ListeningIntentEngine.matches(calmPop, rule: focusRule, families: [.pop], history: history))
        #expect(ListeningIntentEngine.matches(calmPop, rule: bedtimeRule, families: [.pop], history: history))

        #expect(ListeningIntentEngine.matches(workoutPop, rule: workoutRule, families: [.pop], history: history))
        #expect(!ListeningIntentEngine.matches(workoutPop, rule: calmRule, families: [.pop], history: history))
        #expect(!ListeningIntentEngine.matches(workoutPop, rule: bedtimeRule, families: [.pop], history: history))
    }

    @Test("Custom tags enrich genre intents without letting pure language tags pollute classical or jazz")
    func customTagsEnrichGenreFamiliesSafely() throws {
        let songs: [MoodIntentTestSong] = (0..<15).map { index in
            MoodIntentTestSong(
                id: "folk-\(index)",
                genre: nil,
                mood: "民谣; 吉他; 旅行",
                duration: 220
            )
        } + (0..<15).map { index in
            MoodIntentTestSong(
                id: "cantonese-jazz-\(index)",
                genre: "Jazz",
                mood: "爵士; 粤语; 咖啡厅",
                duration: 240
            )
        }

        let availability = try #require(
            ListeningIntentEngine.availability(
                songs: songs,
                intents: ListeningIntent.builtIns,
                history: .empty(now: now),
                libraryGeneration: 1
            )
        )
        #expect(availability.songCount(for: .builtIn(.folk)) == 15)
        #expect(availability.songCount(for: .builtIn(.jazz)) == 15)
        // 「粤语」在自定义标签里不应把爵士曲目误计入「流行」。
        #expect(availability.songCount(for: .builtIn(.pop)) == 0)
        #expect(availability.songCount(for: .builtIn(.focus)) == 15)
    }

    @Test("Untagged songs retain existing genre and duration fallback rules")
    func untaggedFallbackPreserved() {
        let history = ListeningHistoryIndex.empty(now: now)
        let untaggedPop = MoodIntentTestSong(id: "u1", genre: "Pop", mood: nil, duration: 210)
        let taggedEraOnlyPop = MoodIntentTestSong(id: "u2", genre: "Pop", mood: "90年代; 粤语", duration: 210)
        let workoutRule = BuiltInListeningIntent.workout.rule!
        #expect(ListeningIntentEngine.matches(untaggedPop, rule: workoutRule, families: [.pop], history: history))
        #expect(ListeningIntentEngine.matches(taggedEraOnlyPop, rule: workoutRule, families: [.pop], history: history))
    }
}
