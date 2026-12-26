import Foundation
import Testing
@testable import PrimuseKit

@Suite("AI song custom tagging policy")
struct SongAITaggingPolicyTests {
    @Test("Sanitizer strips song title, artist, album, popularity, ratings and vague praise")
    func sanitizesForbiddenAndDuplicateTags() {
        let song = SongAITaggingInputSong(
            id: "song-1",
            title: "海岸线夜车",
            artist: "陈试声 / 林小舟",
            album: "北方站台",
            genre: "Pop",
            year: 2018,
            existingMood: nil,
            fileName: "01 - 海岸线夜车.flac"
        )
        let config = SongAITaggingConfiguration(countPreset: .threeToFive, writeMode: .append)
        let raw = [
            "#海岸线夜车",
            "陈试声",
            "林小舟",
            "北方站台",
            "高热度",
            "热门单曲",
            "冷门佳作",
            "高人气",
            "推荐指数9.2",
            "AI评分9.2",
            "8.8分",
            "好听",
            "制作精良",
            "氛围感",
            "普通话",
            "悲伤；钢琴",
            "流行",
            "深夜",
            "悲伤",
            "快乐", // 与已保留的「悲伤」互斥，应丢弃
            "10年代",
            "独处",
        ]
        let tags = SongAITaggingPolicy.sanitizedTags(raw, for: song, configuration: config)
        #expect(tags == ["悲伤", "钢琴", "流行", "深夜", "10年代"])
    }

    @Test("Count presets enforce upper bounds and custom instruction can opt into Mandarin")
    func countPresetAndMandarinOverride() {
        let song = SongAITaggingInputSong(id: "song-2", title: "山谷回声", artist: "Nora Sample")
        let customConfig = SongAITaggingConfiguration(
            countPreset: .fiveToEight,
            writeMode: .replace,
            onlyUntaggedSongs: false,
            customInstruction: "保留普通话语言标签"
        )
        let tags = SongAITaggingPolicy.sanitizedTags(
            ["平静", "民谣", "吉他", "普通话", "旅行", "治愈", "清澈", "00年代", "咖啡厅", "品质"],
            for: song,
            configuration: customConfig
        )
        #expect(tags.count == 8)
        #expect(tags.contains("普通话"))
    }

    @Test("Append and replace modes merge cleanly with existing custom tags")
    func writeModesAndUntaggedCheck() {
        #expect(SongAITaggingPolicy.needsTagging(mood: nil, onlyUntaggedSongs: true))
        #expect(SongAITaggingPolicy.needsTagging(mood: " ; ", onlyUntaggedSongs: true))
        #expect(!SongAITaggingPolicy.needsTagging(mood: "平静; 民谣", onlyUntaggedSongs: true))
        #expect(SongAITaggingPolicy.needsTagging(mood: "平静; 民谣", onlyUntaggedSongs: false))

        let appended = SongAITaggingPolicy.mergedMood(
            tags: ["民谣", "吉他", "旅行"],
            existingMood: "平静; 民谣",
            writeMode: .append
        )
        #expect(appended == "平静; 民谣; 吉他; 旅行")

        let replaced = SongAITaggingPolicy.mergedMood(
            tags: ["摇滚", "激昂", "现场版"],
            existingMood: "平静; 民谣",
            writeMode: .replace
        )
        #expect(replaced == "摇滚; 激昂; 现场版")
    }

    @Test("JSON exchange encodes short tokens and decodes fenced model output")
    func exchangeRoundTrip() throws {
        let songs = [
            SongAITaggingInputSong(
                id: "internal-uuid-a",
                title: "雨夜书店",
                artist: "林小舟",
                album: "街角灯光",
                genre: "Pop",
                year: 2021,
                existingMood: "收藏"
            ),
            SongAITaggingInputSong(
                id: "internal-uuid-b",
                title: "晨跑公路",
                artist: "陈试声",
                genre: "Electronic",
                year: 2023
            ),
        ]
        let config = SongAITaggingConfiguration(countPreset: .threeToFive, writeMode: .append)
        let encoded = try #require(
            SongAITaggingAIExchange.payload(for: songs, configuration: config, languageCode: "zh-Hans")
        )
        #expect(!encoded.json.contains("internal-uuid-a"))
        #expect(encoded.songsByToken["s0"]?.id == "internal-uuid-a")

        let llmOutput = """
        ```json
        {
          "songs": [
            {"id": "s0", "tags": ["舒缓", "钢琴", "学习", "热度高", "雨夜书店"]},
            {"id": "s1", "tags": "电子; 动感; 运动; 8.9分"}
          ]
        }
        ```
        """
        let proposals = try SongAITaggingAIExchange.proposals(
            from: llmOutput,
            songsByToken: encoded.songsByToken,
            configuration: config
        )
        #expect(proposals.count == 2)
        #expect(proposals[0].songID == "internal-uuid-a")
        #expect(proposals[0].tags == ["舒缓", "钢琴", "学习"])
        #expect(proposals[0].mergedMood == "收藏; 舒缓; 钢琴; 学习")
        #expect(proposals[1].songID == "internal-uuid-b")
        #expect(proposals[1].tags == ["电子", "动感", "运动"])
        #expect(proposals[1].mergedMood == "电子; 动感; 运动")
    }
}
