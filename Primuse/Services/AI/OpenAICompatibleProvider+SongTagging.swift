import Foundation
import PrimuseKit

extension OpenAICompatibleProvider {
    /// 生成一批歌曲的自定义标签建议（不直接落盘，由调用方审阅或合并后写回）。
    func proposeSongCustomTags(
        _ songs: [SongAITaggingInputSong],
        configuration taggingConfiguration: SongAITaggingConfiguration,
        languageCode: String
    ) async throws -> [SongAITaggingProposal] {
        let maxPerCall = configuration.backend == .appleOnDevice
            ? SongAITaggingAIExchange.onDeviceBatchSize
            : SongAITaggingAIExchange.batchSize
        if songs.count > maxPerCall {
            var combined: [SongAITaggingProposal] = []
            for chunk in Self.batches(songs, size: maxPerCall) {
                try Task.checkCancellation()
                combined += try await proposeSongCustomTags(
                    chunk,
                    configuration: taggingConfiguration,
                    languageCode: languageCode
                )
            }
            return combined
        }
        guard let payload = SongAITaggingAIExchange.payload(
            for: songs,
            configuration: taggingConfiguration,
            languageCode: languageCode,
            limit: maxPerCall
        ) else {
            return []
        }
        let output = try await generateText(
            instructions: SongAITaggingAIExchange.instructions(
                configuration: taggingConfiguration,
                languageCode: languageCode
            ),
            input: payload.json,
            maximumTokens: 3_000
        )
        do {
            return try SongAITaggingAIExchange.proposals(
                from: output,
                songsByToken: payload.songsByToken,
                configuration: taggingConfiguration
            )
        } catch {
            throw OpenAICompatibleProviderError.invalidResponse
        }
    }
}
