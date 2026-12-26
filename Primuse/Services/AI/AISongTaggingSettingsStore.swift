import Foundation
import Observation
import PrimuseKit

/// AI 歌曲自定义标签的配置存储（数量档位、写入方式、仅未打标过滤、补充规则与指定自配服务）。
@MainActor
@Observable
final class AISongTaggingSettingsStore {
    private let defaults: UserDefaults
    private let syncsThroughICloud: Bool

    private(set) var configuration: SongAITaggingConfiguration
    private(set) var preferredProviderID: UUID?
    private(set) var preferredModel: String
    private(set) var revision: UInt64 = 0

    init(
        defaults: UserDefaults = .standard,
        syncsThroughICloud: Bool? = nil
    ) {
        self.defaults = defaults
        self.syncsThroughICloud = syncsThroughICloud ?? (defaults === UserDefaults.standard)
        let loaded = Self.decode(from: defaults.data(forKey: Self.storageKey))
        configuration = loaded.configuration
        preferredProviderID = loaded.preferredProviderID
        preferredModel = loaded.preferredModel

        if self.syncsThroughICloud {
            CloudKVSSync.shared.register(key: Self.storageKey) { [weak self] in
                self?.reloadFromDefaults()
            }
        }
    }
}

extension AISongTaggingSettingsStore {
    static let shared = AISongTaggingSettingsStore()
    nonisolated static let storageKey = "ai.songTagging.settings.v1"

    private struct PersistedV1: Codable {
        var schemaVersion: Int
        var configuration: SongAITaggingConfiguration
        var preferredProviderID: UUID?
        var preferredModel: String
    }

    func setCountPreset(_ preset: SongAITagCountPreset) {
        guard configuration.countPreset != preset else { return }
        var updated = configuration
        updated.countPreset = preset
        update(configuration: updated)
    }

    func setWriteMode(_ mode: SongAITagWriteMode) {
        guard configuration.writeMode != mode else { return }
        var updated = configuration
        updated.writeMode = mode
        update(configuration: updated)
    }

    func setOnlyUntaggedSongs(_ onlyUntagged: Bool) {
        guard configuration.onlyUntaggedSongs != onlyUntagged else { return }
        var updated = configuration
        updated.onlyUntaggedSongs = onlyUntagged
        update(configuration: updated)
    }

    func setCustomInstruction(_ instruction: String) {
        let normalized = SongAITaggingConfiguration.normalizedInstruction(instruction)
        guard configuration.customInstruction != normalized else { return }
        var updated = configuration
        updated.customInstruction = normalized
        update(configuration: updated)
    }

    func setPreferredRoute(providerID: UUID?, model: String = "") {
        let trimmedModel = providerID == nil ? "" : model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferredProviderID != providerID || preferredModel != trimmedModel else { return }
        preferredProviderID = providerID
        preferredModel = trimmedModel
        persist()
    }

    func update(configuration newValue: SongAITaggingConfiguration) {
        let normalized = newValue.normalized()
        guard normalized != configuration else { return }
        configuration = normalized
        persist()
    }

    private func persist() {
        let payload = PersistedV1(
            schemaVersion: 1,
            configuration: configuration,
            preferredProviderID: preferredProviderID,
            preferredModel: preferredModel
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        defaults.set(data, forKey: Self.storageKey)
        revision &+= 1
        if syncsThroughICloud {
            CloudKVSSync.shared.markChanged(key: Self.storageKey)
        }
    }

    private func reloadFromDefaults() {
        let loaded = Self.decode(from: defaults.data(forKey: Self.storageKey))
        guard loaded.configuration != configuration
            || loaded.preferredProviderID != preferredProviderID
            || loaded.preferredModel != preferredModel else { return }
        configuration = loaded.configuration
        preferredProviderID = loaded.preferredProviderID
        preferredModel = loaded.preferredModel
        revision &+= 1
    }

    private nonisolated static func decode(
        from data: Data?
    ) -> (configuration: SongAITaggingConfiguration, preferredProviderID: UUID?, preferredModel: String) {
        guard let data,
              let decoded = try? JSONDecoder().decode(PersistedV1.self, from: data),
              decoded.schemaVersion == 1 else {
            return (SongAITaggingConfiguration(), nil, "")
        }
        return (
            decoded.configuration.normalized(),
            decoded.preferredProviderID,
            decoded.preferredModel.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}
