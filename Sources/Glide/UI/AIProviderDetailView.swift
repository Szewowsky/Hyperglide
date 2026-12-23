import SwiftUI
import GlideCore

/// Shared provider configuration panel used by Settings → AI and onboarding.
/// Shows provider name, live status, separate Provider and Model labels, image support summary,
/// provider-specific controls (`UIProviderSetup` or Claude CLI), and explicit Save / Use model actions.
struct AIProviderDetailView: View {
    @ObservedObject var center: AIProviderCenterState
    @ObservedObject var providerState: UIProviderSetupState
    let entry: ProviderCatalogEntry
    var compact: Bool = false
    let onBack: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var rowStatus: AIProviderRowStatus { center.rowStatus(for: entry) }
    private var modelName: String { center.inspectedDraftModelName }
    private var imageSummary: AIImageSupportSummary {
        center.inspectedImageSupport ?? AIImageSupportSummary.evaluate(
            providerID: entry.id,
            modelName: modelName,
            imageModeRaw: "automatic"
        )
    }

    var body: some View {
        Form {
            headerSection
            overviewSection
            configurationSection
            actionsSection
        }
        .settingsForm()
    }

    private var headerSection: some View {
        Section {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    backButton
                    providerTitleCluster
                    Spacer(minLength: 8)
                    statusPill
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        backButton
                        Spacer(minLength: 8)
                        statusPill
                    }
                    providerTitleCluster
                }
            }
        }
    }

    private var detailHeaderStatus: (text: String, tone: SettingsBadgeTone, isActiveBadge: Bool) {
        if let preset = entry.preset, UIProviderSetupState.needsCurrentList(preset) {
            let availability = providerState.localModelAvailability(for: preset, settings: center.draftSettings)
            let listFailure = providerState.listFailure
            switch availability {
            case .loading:
                return (l10n.tr("provider.detail.status.checking"), .neutral, false)
            case .serverUnavailable:
                switch listFailure {
                case .accessDenied:
                    return (l10n.tr("provider.detail.status.access_denied"), .warning, false)
                case .notFound:
                    return (l10n.tr("provider.detail.status.list_unavailable"), .warning, false)
                case .other, .none:
                    return (l10n.tr("provider.detail.status.unavailable"), .warning, false)
                }
            case .emptyList:
                return (l10n.tr("provider.detail.status.empty_list"), .warning, false)
            case .noModelSelected:
                return (l10n.tr("provider.detail.status.no_model"), .warning, false)
            case .modelMissing:
                return (l10n.tr("provider.detail.status.model_missing"), .warning, false)
            case .confirmed:
                return (l10n.tr("provider.detail.status.test_passed"), .positive, false)
            case .listed:
                if center.isInspectingActiveProvider && !center.hasUnsavedChanges {
                    return (l10n.tr("provider.status.active"), .positive, true)
                }
                return (l10n.tr("provider.detail.status.listed"), .neutral, false)
            case .notChecked:
                if listFailure == .accessDenied {
                    return (l10n.tr("provider.detail.status.access_denied"), .warning, false)
                }
                return (rowStatus.badgeText, rowStatus.tone, center.isInspectingActiveProvider && rowStatus.tone != .warning)
            }
        }
        return (rowStatus.badgeText, rowStatus.tone, center.isInspectingActiveProvider && rowStatus.tone != .warning)
    }

    @ViewBuilder
    private var statusPill: some View {
        let headerStatus = detailHeaderStatus
        let pill = SettingsBadgePill(text: headerStatus.text, tone: headerStatus.tone)
        if headerStatus.tone == .warning || center.draftCommitIssue != nil {
            pill.accessibilityValue(l10n.tr("provider.a11y.needs_repair"))
        } else {
            pill
        }
    }

    private var backButton: some View {
        Button(action: onBack) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text(l10n.tr("provider.detail.back"))
                    .font(.system(size: 12, weight: .medium))
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel(l10n.tr("provider.detail.back"))
        .accessibilityHint(l10n.tr("provider.detail.back_hint"))
    }

    private var providerTitleSubtitle: String? {
        let showActiveHint = center.isInspectingActiveProvider && !detailHeaderStatus.isActiveBadge
        if entry.path == .openCode {
            return showActiveHint ? l10n.tr("provider.center.active_connection") : nil
        }
        if showActiveHint {
            return "\(entry.path.title) · \(l10n.tr("provider.center.active_connection"))"
        }
        return entry.path.title
    }

    private var providerTitleCluster: some View {
        HStack(spacing: 9) {
            Image(systemName: entry.systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.uiAccent)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.uiAccent.opacity(0.14)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.localizedTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = providerTitleSubtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var overviewSection: some View {
        if let preset = entry.preset, UIProviderSetupState.needsCurrentList(preset) {
            if providerState.localModelAvailability(for: preset, settings: center.draftSettings).message(presetID: preset.id) == nil {
                Section {
                    imageSupportRow
                }
            }
        } else {
            Section {
                LabeledContent(l10n.tr("settings.ai.provider")) {
                    Text(entry.localizedTitle)
                        .foregroundStyle(.primary)
                }
                LabeledContent(l10n.tr("settings.ai.model")) {
                    Text(modelName.isEmpty ? l10n.tr("model.none_chosen") : modelName)
                        .foregroundStyle(modelName.isEmpty ? .secondary : .primary)
                }
                imageSupportRow
            }
        }
    }

    private var imageSupportRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: imageSummary.systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(imageTone.foreground)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(l10n.tr("provider.ui.image_input"))
                        .font(.system(size: 12.5, weight: .medium))
                    SettingsBadgePill(text: imageSummary.title, tone: imageTone)
                }
                Text(imageSummary.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var imageTone: SettingsBadgeTone {
        switch imageSummary.kind {
        case .confirmed: return .positive
        case .automaticWithFallback: return .neutral
        case .textOnly: return .warning
        }
    }

    @ViewBuilder
    private var configurationSection: some View {
        if let preset = entry.preset {
            Section {
                UIProviderSetup(
                    preset: preset,
                    settings: center.draftSettings,
                    keys: center.keys,
                    state: providerState,
                    compact: compact,
                    onUseOpenAIAPI: { center.inspectProvider(ModelPreset.openai.id) }
                )
                effortPickerRow
            } header: {
                Text(l10n.tr("provider.detail.configuration"))
            } footer: {
                SettingsFooterText(center.draftSettings.privacyNote(for: preset))
            }
        } else {
            Section {
                Picker(l10n.tr("settings.ai.model"), selection: Binding(
                    get: { center.draftSettings.model },
                    set: { center.setDraftClaudeModel($0) }
                )) {
                    ForEach(claudeChoices) { Text($0.menuTitle).tag($0.id) }
                }
                effortPickerRow
            } header: {
                Text(l10n.tr("settings.ai.model"))
            } footer: {
                SettingsFooterText(l10n.tr("settings.ai.claude_footer"))
            }

            Section(l10n.tr("settings.ai.claude_cli_section")) {
                UIClaudeStatusRows(claude: center.claude)
                TextField(
                    l10n.tr("settings.ai.cli_path"),
                    text: Binding(
                        get: { center.draftSettings.claudePath },
                        set: { center.setDraftClaudePath($0) }
                    ),
                    prompt: Text(l10n.tr("settings.ai.cli_path.auto"))
                )
                .font(.system(size: 12, design: .monospaced))
                if !center.claude.isChecking,
                   let status = center.claude.currentStatus,
                   status.isInstalled,
                   !status.loggedIn {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.tr("settings.ai.cli_signin_hint"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        UICommandSnippet(command: "claude")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var effortPickerRow: some View {
        let options = center.draftSettings.effortOptions
        if !options.isEmpty {
            let picker = Picker(l10n.tr("settings.ai.effort"), selection: Binding(
                get: { center.draftSettings.selectedEffort },
                set: { center.setDraftEffort($0) }
            )) {
                ForEach(options, id: \.self) { level in
                    Text(SettingsAISectionView.effortLabel(level)).tag(level)
                }
            }
            if options.count <= 4 {
                picker.pickerStyle(.segmented)
            } else {
                picker.pickerStyle(.menu)
            }
        }
    }

    private var actionsSection: some View {
        Section {
            if let error = displayedActionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(l10n.format("provider.a11y.repair_needed", error))
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    saveStateLabel
                    Spacer(minLength: 8)
                    actionButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    saveStateLabel
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        actionButtons
                    }
                }
            }
        }
    }

    private var saveStateLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: center.hasUnsavedChanges ? "pencil.circle.fill" : "hand.raised")
                .font(.system(size: 11.5))
                .foregroundStyle(center.hasUnsavedChanges ? Color.uiNotice : SettingsTheme.inkSecondary)
                .accessibilityHidden(true)
            Text(l10n.tr(center.hasUnsavedChanges ? "provider.detail.unsaved_changes" : "provider.detail.manual_save"))
                .font(.system(size: 11.5, weight: center.hasUnsavedChanges ? .medium : .regular))
                .foregroundStyle(center.hasUnsavedChanges ? Color.uiNotice : .secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var actionButtons: some View {
        if center.isInspectingActiveProvider {
            Button(l10n.tr("provider.detail.save_and_use")) {
                runSave { center.saveAndActivate() }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.uiAccent)
            .disabled(!center.canCommitInspectedProvider || !center.hasUnsavedChanges || center.draftCommitIssue != nil)
        } else {
            Button(l10n.tr("provider.detail.save_only")) {
                runSave { center.saveConfiguration() }
            }
            .buttonStyle(.bordered)
            .disabled(!center.hasUnsavedChanges || !center.hasValidDraftBaseURL || center.draftCommitIssue != nil)

            Button(l10n.tr("onboarding.ai.use_model")) {
                runSave { center.saveAndActivate() }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.uiAccent)
            .disabled(!center.canActivateInspectedProvider || center.draftCommitIssue(activating: true) != nil)
        }
    }

    private func runSave(_ action: () -> Bool) {
        if !action(), let error = center.saveError, !error.isEmpty {
            AccessibilityNotification.Announcement(error).post()
        }
    }

    private var displayedActionError: String? {
        if let saveError = center.saveError { return saveError }
        guard let issue = center.draftCommitIssue else { return nil }
        let message = issue.message
        if let preset = entry.preset,
           UIProviderSetup.inlineLocalMessage(for: preset, settings: center.draftSettings, state: providerState) == message {
            return nil
        }
        return message
    }

    private var claudeChoices: [ModelChoice] {
        ModelChoice.claude.contains { $0.id == center.draftSettings.model }
            ? ModelChoice.claude
            : ModelChoice.claude + [ModelChoice.named(center.draftSettings.model)]
    }
}
