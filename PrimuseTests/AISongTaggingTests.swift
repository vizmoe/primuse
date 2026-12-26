import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class AISongTaggingTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.welape.primuse.tests.songTagging.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    func testSettingsStorePersistsConfigurationAndPreferredProvider() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AISongTaggingSettingsStore(defaults: defaults, syncsThroughICloud: false)
        XCTAssertEqual(store.configuration.countPreset, .threeToFive)
        XCTAssertEqual(store.configuration.writeMode, .append)
        XCTAssertTrue(store.configuration.onlyUntaggedSongs)

        let providerID = UUID()
        store.setCountPreset(.fiveToEight)
        store.setWriteMode(.replace)
        store.setOnlyUntaggedSongs(false)
        store.setCustomInstruction("  保留器乐细分标签  ")
        store.setPreferredRoute(providerID: providerID, model: "deepseek-chat")

        let reloaded = AISongTaggingSettingsStore(defaults: defaults, syncsThroughICloud: false)
        XCTAssertEqual(reloaded.configuration.countPreset, .fiveToEight)
        XCTAssertEqual(reloaded.configuration.writeMode, .replace)
        XCTAssertFalse(reloaded.configuration.onlyUntaggedSongs)
        XCTAssertEqual(reloaded.configuration.customInstruction, "保留器乐细分标签")
        XCTAssertEqual(reloaded.preferredProviderID, providerID)
        XCTAssertEqual(reloaded.preferredModel, "deepseek-chat")
    }

    func testReadinessNeverUsesBuiltInRelayAndFindsConfiguredProviderEvenWhenRelayIsDefault() throws {
        let (aiDefaults, aiSuite) = makeIsolatedDefaults()
        let (tagDefaults, tagSuite) = makeIsolatedDefaults()
        defer {
            aiDefaults.removePersistentDomain(forName: aiSuite)
            tagDefaults.removePersistentDomain(forName: tagSuite)
        }

        let aiSettings = AISettingsStore(defaults: aiDefaults, syncsThroughICloud: false)
        let tagSettings = AISongTaggingSettingsStore(defaults: tagDefaults, syncsThroughICloud: false)

        // 仅开启内置 Primuse AI 且未配置自配服务（本机模型不可用）时，不消耗内置 AI 额度，报 noOwnService。
        try aiSettings.save(
            providerSet: AIRemoteProviderSet(providers: [], fallbackEnabled: false),
            primuseRelayEnabled: true,
            servicePreferences: AIServicePreferences(primuseAI: .enabled, automatic: false),
            semanticSearchEnabled: false,
            recommendationsEnabled: false,
            audioTranscriptionEnabled: false,
            hasExplicitRemoteConsent: true
        )
        aiSettings.recordBuiltInAIConsent()

        let service = MusicIntelligenceService(
            settingsStore: aiSettings,
            regionAvailability: AIRegionAvailabilityService()
        )
        XCTAssertEqual(service.songTaggingReadiness(settings: tagSettings), AISongTaggingReadiness.noOwnService)

        // 默认引擎仍为 Primuse AI 且未开 fallback 时，添加自配服务后仍可直接用于自定义标签生成。
        var ownProvider = AIProviderPreset.deepSeekOpenAI.applying(
            to: AIRemoteProviderConfiguration(id: UUID(), isEnabled: true)
        )
        ownProvider.generationModel = "deepseek-chat"
        try aiSettings.save(
            providerSet: AIRemoteProviderSet(
                providers: [ownProvider],
                primaryProviderID: ownProvider.id,
                fallbackEnabled: false
            ),
            primuseRelayEnabled: true,
            servicePreferences: AIServicePreferences(primuseAI: .enabled, automatic: false),
            semanticSearchEnabled: false,
            recommendationsEnabled: false,
            audioTranscriptionEnabled: false,
            hasExplicitRemoteConsent: false
        )

        if case .needsRemoteConsent(let name) = service.songTaggingReadiness(settings: tagSettings) {
            XCTAssertFalse(name.isEmpty)
        } else {
            XCTFail("Expected needsRemoteConsent before remote consent is granted")
        }

        try service.grantRemoteConsent()
        if case .ready(let name) = service.songTaggingReadiness(settings: tagSettings) {
            XCTAssertFalse(name.isEmpty)
        } else {
            XCTFail("Expected ready state after remote consent is granted")
        }
    }

    func testBatchServicePersistsAndResetsCheckpointInIsolatedLedger() throws {
        let (ledger, suiteName) = makeIsolatedDefaults()
        defer { ledger.removePersistentDomain(forName: suiteName) }

        let saved = AISongTaggingBatchService.Checkpoint(
            cursorRowID: 420,
            totalSongsEstimate: 5_000,
            scannedCount: 420,
            taggedCount: 310,
            skippedCount: 110,
            failedCount: 0,
            lastProviderName: "DeepSeek",
            updatedAt: Date()
        )
        ledger.set(try JSONEncoder().encode(saved), forKey: AISongTaggingBatchService.checkpointStorageKey)

        let service = AISongTaggingBatchService(ledger: ledger)
        XCTAssertEqual(service.phase, .paused)
        XCTAssertEqual(service.checkpoint.cursorRowID, 420)
        XCTAssertEqual(service.checkpoint.taggedCount, 310)

        service.resetCheckpoint()
        XCTAssertEqual(service.phase, .idle)
        XCTAssertEqual(service.checkpoint.cursorRowID, 0)
        XCTAssertNil(ledger.data(forKey: AISongTaggingBatchService.checkpointStorageKey))
    }
}
