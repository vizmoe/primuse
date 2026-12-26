import Foundation
import PrimuseKit

/// AI 歌曲自定义标签就绪状态：全库批量与选区生成均只走用户自配 AI 服务或本机 Apple 智能，不占用内置 Primuse AI 中转额度。
enum AISongTaggingReadiness: Equatable, Sendable {
    case ready(providerName: String)
    case regionUnavailable
    case needsRemoteConsent(providerName: String)
    case noOwnService
}

/// 选区或单首 AI 自定义标签生成汇总。
struct AISongTaggingExecution: Equatable, Sendable {
    var proposals: [SongAITaggingProposal] = []
    var failedBatches = 0
    var providerName: String?
    var failure: AILibraryContentFailure?
}

/// 单批 AI 自定义标签生成结果（供全库断点批量任务按批重试与退避）。
enum AISongTaggingBatchStepOutcome: Sendable {
    case success(proposals: [SongAITaggingProposal], providerName: String)
    case failed(AILibraryContentFailure, retryAt: Date?)
}

extension MusicIntelligenceEngine {
    func proposeSongCustomTags(
        _ songs: [SongAITaggingInputSong],
        taggingConfiguration: SongAITaggingConfiguration,
        languageCode: String,
        configuration: AIRemoteProviderConfiguration,
        regionContext: AIRegionContext,
        hasExplicitRemoteConsent: Bool,
        requestAuthorization: @escaping @Sendable () async -> Bool
    ) async throws -> [SongAITaggingProposal] {
        let configuration = configuration.forGeneration(atLeast: 45)
        let effectiveConsent = hasExplicitRemoteConsent
            || (configuration.backend == .appleOnDevice && !configuration.allowsPrivateCloudComputeFallback)
        let routed = AIProviderRoutingPolicy.candidates(
            from: [configuration.descriptor],
            capability: .lyricsTranslation,
            regionContext: regionContext,
            hasExplicitRemoteConsent: effectiveConsent
        )
        guard routed.first?.id == configuration.id else {
            let reason: AIProviderUnavailableReason = regionContext.region == .mainlandChina
                ? .regionRestricted
                : .disabled
            throw MusicIntelligenceError.unavailable(reason)
        }
        let provider = OpenAICompatibleProvider(
            configuration: configuration,
            credentialStore: credentialStore,
            requestAuthorization: requestAuthorization,
            appleCloudAuthorization: { [appleCloudAuthorization] in await appleCloudAuthorization(configuration.id) }
        )
        switch await provider.runtimeAvailability() {
        case .available:
            break
        case .unavailable(let reason):
            throw MusicIntelligenceError.unavailable(reason)
        }
        return try await withTimeout(seconds: configuration.requestTimeout) {
            try await provider.proposeSongCustomTags(
                songs,
                configuration: taggingConfiguration,
                languageCode: languageCode
            )
        }
    }
}

extension MusicIntelligenceService {
    /// 可用于歌曲自定义标签生成的自配服务与本机 Apple 智能列表（始终不走内置 Primuse AI 中转）。
    func songTaggingCandidateProviders(
        preferredProviderID: UUID? = nil,
        preferredModel: String = ""
    ) -> [AIRemoteProviderConfiguration] {
        let set = settingsStore.providerSet
        let baseOrdered: [AIRemoteProviderConfiguration]
        if let preferredProviderID,
           var chosen = set.providers.first(where: { $0.id == preferredProviderID && $0.isEnabled }) {
            let trimmedModel = preferredModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedModel.isEmpty {
                chosen.generationModel = trimmedModel
            }
            if set.fallbackEnabled {
                baseOrdered = [chosen] + set.providers.filter { $0.id != preferredProviderID && $0.isEnabled }
            } else {
                baseOrdered = [chosen]
            }
        } else {
            var ordered: [AIRemoteProviderConfiguration] = []
            if set.primaryProvider.isEnabled {
                ordered.append(set.primaryProvider)
            }
            ordered.append(contentsOf: set.providers.filter {
                $0.id != set.primaryProviderID && $0.isEnabled
            })
            baseOrdered = ordered
        }

        let resolvedAppleAvailability = settingsStore.appleAvailability
            ?? AppleIntelligenceRuntime.availability(for: .appleOnDevice)
        return baseOrdered.filter { provider in
            guard provider.isEnabled,
                  AppleIntelligenceRuntime.supportsOnCurrentPlatform(provider.backend) else { return false }
            if provider.backend == .appleOnDevice {
                return resolvedAppleAvailability == .available
            }
            return !provider.generationModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 当前设备与地区下自定义标签生成的就绪情况。
    @MainActor
    func songTaggingReadiness(
        settings: AISongTaggingSettingsStore? = nil
    ) -> AISongTaggingReadiness {
        let resolvedSettings = settings ?? .shared
        let candidates = songTaggingCandidateProviders(
            preferredProviderID: resolvedSettings.preferredProviderID,
            preferredModel: resolvedSettings.preferredModel
        )
        let regionContext = regionAvailability.snapshot.context

        if let localProvider = candidates.first(where: {
            $0.backend == .appleOnDevice && !$0.allowsPrivateCloudComputeFallback
                && settingsStore.appleAvailability == .available
        }) {
            return .ready(providerName: Self.songTaggingDisplayName(for: localProvider))
        }

        guard AIAvailabilityPolicy.decision(
            for: .userConfiguredRemote,
            regionContext: regionContext
        ).isAllowed else {
            return candidates.isEmpty ? .noOwnService : .regionUnavailable
        }

        let allowedRemote = candidates.filter { provider in
            if provider.backend == .appleOnDevice {
                return settingsStore.appleAvailability == .available
            }
            return AIProviderRegionPolicy.allows(
                configuration: provider,
                region: regionContext.region,
                purpose: .generation
            )
        }
        guard let first = allowedRemote.first else {
            return .noOwnService
        }
        if !settingsStore.hasExplicitRemoteConsent,
           first.backend != .appleOnDevice || first.allowsPrivateCloudComputeFallback {
            return .needsRemoteConsent(providerName: Self.songTaggingDisplayName(for: first))
        }
        return .ready(providerName: Self.songTaggingDisplayName(for: first))
    }

    nonisolated static func songTaggingDisplayName(for provider: AIRemoteProviderConfiguration) -> String {
        if provider.backend == .appleOnDevice {
            return String(localized: "ai_apple_service_name")
        }
        let trimmed = provider.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "ai_provider_default_name") : trimmed
    }

    nonisolated static func songTaggingInput(from song: Song) -> SongAITaggingInputSong {
        let validDuration: Int?
        if song.duration.isFinite, song.duration >= 1, song.duration <= 86_400 {
            validDuration = song.duration.rounded().finiteInt()
        } else {
            validDuration = nil
        }
        return SongAITaggingInputSong(
            id: song.id,
            title: song.title,
            artist: song.artistName,
            album: song.albumTitle,
            genre: song.genre,
            year: song.year,
            language: song.language,
            durationSeconds: validDuration,
            existingMood: song.mood,
            fileName: song.filePath
        )
    }

    /// 供单曲标签编辑器与多选批量编辑器（至多 200 首）按批生成自定义标签建议。
    @MainActor
    func generateSongCustomTags(
        for songs: [SongAITaggingInputSong],
        configuration: SongAITaggingConfiguration? = nil,
        settings: AISongTaggingSettingsStore? = nil,
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async -> AISongTaggingExecution {
        let resolvedSettings = settings ?? .shared
        let resolvedConfig = (configuration ?? resolvedSettings.configuration).normalized()
        var execution = AISongTaggingExecution()
        guard !songs.isEmpty else { return execution }

        switch songTaggingReadiness(settings: resolvedSettings) {
        case .ready:
            break
        case .needsRemoteConsent:
            execution.failure = .needsConsent
            return execution
        case .noOwnService:
            execution.failure = .notConfigured
            return execution
        case .regionUnavailable:
            execution.failure = .failed(.regionRestricted)
            return execution
        }

        let limited = Array(songs.prefix(SongAITaggingAIExchange.maximumSelectionSongs))
        let candidates = songTaggingCandidateProviders(
            preferredProviderID: resolvedSettings.preferredProviderID,
            preferredModel: resolvedSettings.preferredModel
        )
        let batchSize = candidates.first?.backend == .appleOnDevice
            ? SongAITaggingAIExchange.onDeviceBatchSize
            : SongAITaggingAIExchange.batchSize
        let batches = stride(from: 0, to: limited.count, by: batchSize).map {
            Array(limited[$0..<min($0 + batchSize, limited.count)])
        }
        onProgress?(0, batches.count)

        for (index, batch) in batches.enumerated() {
            if Task.isCancelled { break }
            let step = await generateSongCustomTagsBatch(
                batch,
                configuration: resolvedConfig,
                settings: resolvedSettings
            )
            switch step {
            case .success(let proposals, let providerName):
                execution.proposals.append(contentsOf: proposals)
                if execution.providerName == nil {
                    execution.providerName = providerName
                }
            case .failed(let failure, _):
                execution.failedBatches += 1
                if execution.failure == nil {
                    execution.failure = failure
                }
            }
            onProgress?(index + 1, batches.count)
        }
        return execution
    }

    /// 执行单批歌曲的自定义标签生成，返回详细错误类型与重试等待时间供全库断点队列调度。
    @MainActor
    func generateSongCustomTagsBatch(
        _ batch: [SongAITaggingInputSong],
        configuration: SongAITaggingConfiguration,
        settings: AISongTaggingSettingsStore? = nil
    ) async -> AISongTaggingBatchStepOutcome {
        guard !batch.isEmpty else {
            return .success(proposals: [], providerName: "")
        }
        let resolvedSettings = settings ?? .shared
        switch songTaggingReadiness(settings: resolvedSettings) {
        case .ready:
            break
        case .needsRemoteConsent:
            return .failed(.needsConsent, retryAt: nil)
        case .noOwnService:
            return .failed(.notConfigured, retryAt: nil)
        case .regionUnavailable:
            return .failed(.failed(.regionRestricted), retryAt: nil)
        }

        let candidates = songTaggingCandidateProviders(
            preferredProviderID: resolvedSettings.preferredProviderID,
            preferredModel: resolvedSettings.preferredModel
        )
        let consent = settingsStore.hasExplicitRemoteConsent
        let languageCode = Bundle.main.preferredLocalizations.first ?? "zh-Hans"
        var lastError: Error?

        for provider in candidates {
            if Task.isCancelled {
                return .failed(.failed(.upstream), retryAt: nil)
            }
            let regionSnapshot = regionAvailability.snapshot
            if provider.backend != .appleOnDevice || provider.allowsPrivateCloudComputeFallback {
                guard AIRegionRequestPolicy.canSendRemoteRequest(
                    captured: regionSnapshot,
                    latest: regionAvailability.snapshot,
                    configuration: provider
                ) else { continue }
            }
            do {
                let proposals = try await engine.proposeSongCustomTags(
                    batch,
                    taggingConfiguration: configuration,
                    languageCode: languageCode,
                    configuration: provider,
                    regionContext: regionSnapshot.context,
                    hasExplicitRemoteConsent: consent,
                    requestAuthorization: regionAuthorization(
                        for: regionSnapshot,
                        configuration: provider
                    )
                )
                if provider.backend != .appleOnDevice || provider.allowsPrivateCloudComputeFallback {
                    guard AIRegionRequestPolicy.canCommitRemoteResponse(
                        captured: regionSnapshot,
                        latest: regionAvailability.snapshot,
                        configuration: provider
                    ) else { continue }
                }
                return .success(
                    proposals: proposals,
                    providerName: Self.songTaggingDisplayName(for: provider)
                )
            } catch is CancellationError {
                return .failed(.failed(.upstream), retryAt: nil)
            } catch {
                lastError = error
                continue
            }
        }

        if let lastError {
            let retryAt = Self.retryDate(for: lastError)
            return .failed(.failed(AIRecommendationFallbackReason.classify(lastError)), retryAt: retryAt)
        }
        return .failed(.notConfigured, retryAt: nil)
    }

    private nonisolated static func retryDate(for error: Error) -> Date? {
        if let quota = error as? AppleIntelligenceQuotaFailure {
            return quota.resetDate
        }
        if case .requestFailed(_, let retryAfter?) = error as? OpenAICompatibleProviderError,
           retryAfter > 0 {
            return Date().addingTimeInterval(min(retryAfter, 300))
        }
        return nil
    }
}
