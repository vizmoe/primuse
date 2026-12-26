#if os(macOS)
import PrimuseKit
import SwiftUI

extension MacSTIntelligenceView {
    var onDemandFeatureSection: some View {
        MacSTSection(
            String(localized: "ai_features_on_demand_section"),
            help: String(localized: "ai_features_on_demand_footer")
        ) {
            MacSTGroup {
                routeRow(.tagCleanup, title: AIFeature.tagCleanup.localizedTitle, divider: false)
                    .settingsAnchor("intelligence.routes")
                routeRow(.songDiscovery, title: AIFeature.songDiscovery.localizedTitle)
                routeRow(.libraryInsight, title: AIFeature.libraryInsight.localizedTitle)
                routeRow(.listeningMood, title: AIFeature.listeningMood.localizedTitle)
            }
        }
    }
}

/// macOS 智能功能设置页中的「AI 自定义标签」规则与全库断点批量生成区块。
struct MacAISongTaggingSettingsSection: View {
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
        MacSTSection(String(localized: "ai_song_tagging_title")) {
            MacSTGroup {
                MacSTRow(String(localized: "ai_song_tagging_provider_label"), divider: false) {
                    MacAIChoiceMenu(
                        title: AISongTaggingRouteMenuHelper.selectedTitle(
                            settings: settings,
                            intelligence: intelligence
                        )
                    ) {
                        AISongTaggingRouteMenuItems(settings: settings, intelligence: intelligence)
                    }
                }
                MacSTRow(String(localized: "ai_song_tagging_count_label")) {
                    MacSTPicker(
                        selection: countPresetBinding,
                        options: SongAITagCountPreset.allCases.map { ($0, $0.localizedTitle) },
                        width: 150
                    )
                }
                MacSTRow(String(localized: "ai_song_tagging_write_mode")) {
                    MacSTPicker(
                        selection: writeModeBinding,
                        options: SongAITagWriteMode.allCases.map { ($0, $0.localizedTitle) },
                        width: 150
                    )
                }
                MacSTRow(String(localized: "ai_song_tagging_only_untagged")) {
                    MacSTToggle(isOn: onlyUntaggedBinding)
                }
                MacSTRow(String(localized: "ai_song_tagging_custom_rules")) {
                    MacSTTextField(
                        text: $customRulesDraft,
                        prompt: String(localized: "ai_song_tagging_custom_rules_prompt"),
                        width: 280
                    )
                    .onChange(of: customRulesDraft) { _, updated in
                        settings.setCustomInstruction(updated)
                    }
                }
                batchRow
            }
        }
        .onChange(of: settings.configuration.customInstruction) { _, stored in
            if stored != SongAITaggingConfiguration.normalizedInstruction(customRulesDraft) {
                customRulesDraft = stored
            }
        }
    }

    @ViewBuilder
    private var batchRow: some View {
        switch intelligence.songTaggingReadiness(settings: settings) {
        case .noOwnService:
            MacSTRow(
                String(localized: "ai_song_tagging_batch_section"),
                hint: String(localized: "ai_song_tagging_status_no_service")
            ) {
                EmptyView()
            }
        case .regionUnavailable:
            MacSTRow(
                String(localized: "ai_song_tagging_batch_section"),
                hint: String(localized: "ai_region_unavailable_title")
            ) {
                EmptyView()
            }
        case .needsRemoteConsent:
            MacSTRow(
                String(localized: "ai_song_tagging_batch_section"),
                hint: consentError ?? String(localized: "tag_tidy_ai_consent_needed")
            ) {
                MacSTButton(
                    title: String(localized: "tag_tidy_ai_allow_consent"),
                    systemImage: "checkmark.shield",
                    prominent: true
                ) {
                    do {
                        try intelligence.grantRemoteConsent()
                        consentError = nil
                    } catch {
                        consentError = String(localized: "tag_tidy_ai_consent_failed")
                    }
                }
            }
        case .ready:
            MacSTRow(
                String(localized: "ai_song_tagging_batch_section"),
                hint: batchHintText
            ) {
                HStack(spacing: 8) {
                    if batch.isRunning {
                        ProgressView().controlSize(.small)
                        MacSTButton(title: String(localized: "ai_song_tagging_batch_pause")) {
                            batch.pause()
                        }
                    } else if batch.checkpoint.hasResumeCursor {
                        MacSTButton(
                            title: String(localized: "ai_song_tagging_batch_resume"),
                            systemImage: "play.fill",
                            prominent: true
                        ) {
                            batch.startOrResume(library: library, intelligence: intelligence, settings: settings)
                        }
                        MacSTButton(title: String(localized: "ai_song_tagging_batch_restart")) {
                            batch.restartFromBeginning(library: library, intelligence: intelligence, settings: settings)
                        }
                        MacSTButton(
                            title: String(localized: "ai_song_tagging_batch_reset"),
                            destructive: true
                        ) {
                            batch.resetCheckpoint()
                        }
                    } else {
                        MacSTButton(
                            title: String(localized: "ai_song_tagging_batch_start"),
                            systemImage: "sparkles",
                            prominent: true
                        ) {
                            batch.startOrResume(library: library, intelligence: intelligence, settings: settings)
                        }
                    }
                }
            }
        }
    }

    private var batchHintText: String? {
        if case .failed(let message) = batch.phase {
            return message
        }
        let cp = batch.checkpoint
        guard batch.isRunning || cp.hasResumeCursor || batch.phase == .completed || cp.scannedCount > 0 else {
            return nil
        }
        return AISongTaggingBatchFormatter.statusText(phase: batch.phase, checkpoint: cp)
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
#endif
