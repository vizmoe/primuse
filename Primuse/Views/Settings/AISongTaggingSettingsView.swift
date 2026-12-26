#if !os(tvOS) && !os(watchOS)
import PrimuseKit
import SwiftUI

extension AISettingsView {
    var onDemandFeatureSection: some View {
        Section {
            routeRow(.tagCleanup, title: AIFeature.tagCleanup.localizedTitle)
                .settingsAnchor("intelligence.routes")
            AISongTaggingSettingsNavigationRow()
            routeRow(.songDiscovery, title: AIFeature.songDiscovery.localizedTitle)
            routeRow(.libraryInsight, title: AIFeature.libraryInsight.localizedTitle)
            routeRow(.spokenChapters, title: AIFeature.spokenChapters.localizedTitle)
            routeRow(.listeningMood, title: AIFeature.listeningMood.localizedTitle)
        } header: {
            SettingsInfoHeader("ai_features_on_demand_section") {
                Text("ai_features_on_demand_footer")
            }
        }
    }
}

/// iOS / iPadOS 智能功能页里的「AI 自定义标签」入口行。
struct AISongTaggingSettingsNavigationRow: View {
    @Environment(MusicIntelligenceService.self) private var envIntelligence: MusicIntelligenceService?
    @State private var settings = AISongTaggingSettingsStore.shared
    @State private var batch = AISongTaggingBatchService.shared

    private var intelligence: MusicIntelligenceService {
        envIntelligence ?? AppServices.shared.musicIntelligence
    }

    var body: some View {
        NavigationLink {
            AISongTaggingSettingsView()
        } label: {
            LabeledContent {
                Text(verbatim: trailingSummary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } label: {
                Text("ai_song_tagging_title")
            }
        }
        .accessibilityIdentifier("ai.settings.songTagging")
    }

    private var trailingSummary: String {
        if batch.isRunning {
            let total = max(batch.checkpoint.scannedCount, batch.checkpoint.totalSongsEstimate)
            return total > 0 ? "\(batch.checkpoint.scannedCount)/\(total)" : String(localized: "ai_song_tagging_generating")
        }
        return AISongTaggingRouteMenuHelper.selectedTitle(
            settings: settings,
            intelligence: intelligence
        )
    }
}

/// iOS / iPadOS「AI 自定义标签」规则配置与全库断点批量生成页面。
struct AISongTaggingSettingsView: View {
    @Environment(MusicIntelligenceService.self) private var envIntelligence: MusicIntelligenceService?
    @Environment(MusicLibrary.self) private var envLibrary: MusicLibrary?
    @State private var settings = AISongTaggingSettingsStore.shared
    @State private var batch = AISongTaggingBatchService.shared
    @State private var customRulesDraft: String = AISongTaggingSettingsStore.shared.configuration.customInstruction
    @State private var consentError: String?

    private var intelligence: MusicIntelligenceService {
        envIntelligence ?? AppServices.shared.musicIntelligence
    }

    private var library: MusicLibrary {
        envLibrary ?? AppServices.shared.musicLibrary
    }

    var body: some View {
        Form {
            Section {
                providerPickerRow
                Picker("ai_song_tagging_count_label", selection: countPresetBinding) {
                    ForEach(SongAITagCountPreset.allCases) { preset in
                        Text(preset.localizedTitle).tag(preset)
                    }
                }
                Picker("ai_song_tagging_write_mode", selection: writeModeBinding) {
                    ForEach(SongAITagWriteMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                Toggle("ai_song_tagging_only_untagged", isOn: onlyUntaggedBinding)
            }

            Section("ai_song_tagging_custom_rules") {
                TextField(
                    "ai_song_tagging_custom_rules_prompt",
                    text: $customRulesDraft,
                    axis: .vertical
                )
                .lineLimit(2...5)
                .onChange(of: customRulesDraft) { _, updated in
                    settings.setCustomInstruction(updated)
                }
            }

            Section("ai_song_tagging_batch_section") {
                batchSectionContent
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .navigationTitle("ai_song_tagging_title")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: settings.configuration.customInstruction) { _, stored in
            if stored != SongAITaggingConfiguration.normalizedInstruction(customRulesDraft) {
                customRulesDraft = stored
            }
        }
    }

    private var providerPickerRow: some View {
        LabeledContent("ai_song_tagging_provider_label") {
            Menu {
                AISongTaggingRouteMenuItems(settings: settings, intelligence: intelligence)
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: AISongTaggingRouteMenuHelper.selectedTitle(
                        settings: settings,
                        intelligence: intelligence
                    ))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var batchSectionContent: some View {
        switch intelligence.songTaggingReadiness(settings: settings) {
        case .noOwnService:
            Text("ai_song_tagging_status_no_service")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .regionUnavailable:
            Text("ai_region_unavailable_title")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .needsRemoteConsent:
            Text("tag_tidy_ai_consent_needed")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                do {
                    try intelligence.grantRemoteConsent()
                    consentError = nil
                } catch {
                    consentError = String(localized: "tag_tidy_ai_consent_failed")
                }
            } label: {
                Label(String(localized: "tag_tidy_ai_allow_consent"), systemImage: "checkmark.shield")
            }
            if let consentError {
                Text(consentError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        case .ready:
            batchProgressRows
            batchActionButtons
        }
    }

    @ViewBuilder
    private var batchProgressRows: some View {
        let cp = batch.checkpoint
        let total = max(cp.scannedCount, cp.totalSongsEstimate)
        if batch.isRunning || cp.hasResumeCursor || batch.phase == .completed || cp.scannedCount > 0 {
            VStack(alignment: .leading, spacing: 6) {
                if total > 0, batch.isRunning || cp.hasResumeCursor {
                    ProgressView(value: Double(cp.scannedCount), total: Double(total))
                }
                Text(AISongTaggingBatchFormatter.statusText(phase: batch.phase, checkpoint: cp))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let provider = cp.lastProviderName, !provider.isEmpty {
                    Text(verbatim: provider)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        if case .failed(let message) = batch.phase {
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var batchActionButtons: some View {
        if batch.isRunning {
            Button("ai_song_tagging_batch_pause") {
                batch.pause()
            }
        } else if batch.checkpoint.hasResumeCursor {
            Button {
                batch.startOrResume(library: library, intelligence: intelligence, settings: settings)
            } label: {
                Label(String(localized: "ai_song_tagging_batch_resume"), systemImage: "play.fill")
            }
            Button("ai_song_tagging_batch_restart") {
                batch.restartFromBeginning(library: library, intelligence: intelligence, settings: settings)
            }
            Button("ai_song_tagging_batch_reset", role: .destructive) {
                batch.resetCheckpoint()
            }
        } else {
            Button {
                batch.startOrResume(library: library, intelligence: intelligence, settings: settings)
            } label: {
                Label(String(localized: "ai_song_tagging_batch_start"), systemImage: "sparkles")
            }
        }
    }

    private var countPresetBinding: Binding<SongAITagCountPreset> {
        Binding(
            snapshot: settings.configuration.countPreset,
            set: { settings.setCountPreset($0) }
        )
    }

    private var writeModeBinding: Binding<SongAITagWriteMode> {
        Binding(
            snapshot: settings.configuration.writeMode,
            set: { settings.setWriteMode($0) }
        )
    }

    private var onlyUntaggedBinding: Binding<Bool> {
        Binding(
            snapshot: settings.configuration.onlyUntaggedSongs,
            set: { settings.setOnlyUntaggedSongs($0) }
        )
    }
}

/// iOS 与 macOS 共用的自配服务 / Apple 智能选择菜单（不含内置 Primuse AI 中转）。
struct AISongTaggingRouteMenuItems: View {
    let settings: AISongTaggingSettingsStore
    let intelligence: MusicIntelligenceService

    var body: some View {
        Button {
            settings.setPreferredRoute(providerID: nil)
        } label: {
            AIMenuChoiceLabel(
                title: String(localized: "ai_song_tagging_provider_auto"),
                isSelected: settings.preferredProviderID == nil
            )
        }
        ForEach(routableProviders) { provider in
            if provider.backend == .appleOnDevice {
                Button {
                    settings.setPreferredRoute(providerID: provider.id, model: "")
                } label: {
                    AIMenuChoiceLabel(
                        title: MusicIntelligenceService.songTaggingDisplayName(for: provider),
                        isSelected: settings.preferredProviderID == provider.id
                    )
                }
            } else {
                Section(MusicIntelligenceService.songTaggingDisplayName(for: provider)) {
                    let models = provider.selectableGenerationModels
                    if models.isEmpty {
                        Button("ai_route_no_model") {}.disabled(true)
                    } else {
                        ForEach(models, id: \.self) { model in
                            Button {
                                settings.setPreferredRoute(providerID: provider.id, model: model)
                            } label: {
                                AIMenuChoiceLabel(
                                    title: model,
                                    isSelected: isSelected(provider: provider, model: model)
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private var routableProviders: [AIRemoteProviderConfiguration] {
        intelligence.settingsStore.providerSet.providers.filter { provider in
            guard provider.isEnabled,
                  AppleIntelligenceRuntime.supportsOnCurrentPlatform(provider.backend) else { return false }
            if provider.backend == .appleOnDevice {
                return intelligence.settingsStore.appleAvailability != .unavailable(.unsupportedDevice)
            }
            return true
        }
    }

    private func isSelected(provider: AIRemoteProviderConfiguration, model: String) -> Bool {
        guard settings.preferredProviderID == provider.id else { return false }
        let chosen = settings.preferredModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = chosen.isEmpty
            ? provider.generationModel.trimmingCharacters(in: .whitespacesAndNewlines)
            : chosen
        return effective == model
    }
}

enum AISongTaggingRouteMenuHelper {
    @MainActor
    static func selectedTitle(
        settings: AISongTaggingSettingsStore,
        intelligence: MusicIntelligenceService
    ) -> String {
        if let id = settings.preferredProviderID,
           let provider = intelligence.settingsStore.providerSet.providers.first(where: { $0.id == id && $0.isEnabled }) {
            let name = MusicIntelligenceService.songTaggingDisplayName(for: provider)
            if provider.backend == .appleOnDevice {
                return name
            }
            let model = settings.preferredModel.isEmpty ? provider.generationModel : settings.preferredModel
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? name : "\(name) · \(trimmed)"
        }
        switch intelligence.songTaggingReadiness(settings: settings) {
        case .ready(let providerName), .needsRemoteConsent(let providerName):
            return providerName
        case .noOwnService, .regionUnavailable:
            return String(localized: "ai_song_tagging_provider_auto")
        }
    }
}

enum AISongTaggingBatchFormatter {
    static func statusText(
        phase: AISongTaggingBatchService.Phase,
        checkpoint: AISongTaggingBatchService.Checkpoint
    ) -> String {
        let scanned = Int64(checkpoint.scannedCount)
        let total = Int64(max(checkpoint.scannedCount, checkpoint.totalSongsEstimate))
        let tagged = Int64(checkpoint.taggedCount)
        switch phase {
        case .waitingRateLimit:
            return String(localized: "ai_song_tagging_batch_waiting")
        case .completed:
            return String(format: String(localized: "ai_song_tagging_batch_completed_format"), tagged)
        case .paused:
            return String(format: String(localized: "ai_song_tagging_batch_paused_format"), scanned, total, tagged)
        case .running, .idle, .failed:
            return String(format: String(localized: "ai_song_tagging_batch_progress_format"), scanned, total, tagged)
        }
    }
}
#endif
