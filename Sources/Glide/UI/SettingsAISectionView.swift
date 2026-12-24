import SwiftUI
import GlideCore

/// Shared rows for an in-progress model readiness check (with Cancel) or its failure (with a link to the provider).
struct SettingsModelSelectionStatusRows: View {
    let isChecking: Bool
    let error: String?
    let openProviderTitle: String?
    var openProviderHint: String? = nil
    let onCancel: () -> Void
    var onOpenProvider: (() -> Void)? = nil
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if isChecking {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(l10n.tr("settings.claude.checking"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(l10n.tr("provider.key.cancel"), action: onCancel)
                    .controlSize(.small)
            }
        } else if let error {
            VStack(alignment: .leading, spacing: 8) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                if let openProviderTitle, let onOpenProvider {
                    Button(openProviderTitle, action: onOpenProvider)
                        .controlSize(.small)
                        .accessibilityHint(openProviderHint ?? "")
                }
            }
            .padding(.vertical, 2)
        }
    }
}

/// AI provider hub, five-path catalog, shared provider detail panel, and custom task instructions.
struct SettingsAISectionView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var providerState: UIProviderSetupState
    private let externalCenter: AIProviderCenterState?
    @StateObject private var ownedCenter: AIProviderCenterState

    @MainActor
    init(
        settings: AppSettings,
        claude: UIClaudeStatusModel,
        keys: APIKeyStore,
        providerState: UIProviderSetupState,
        aiCenter: AIProviderCenterState? = nil
    ) {
        self.settings = settings
        self.claude = claude
        self.keys = keys
        self.providerState = providerState
        self.externalCenter = aiCenter
        _ownedCenter = StateObject(
            wrappedValue: aiCenter ?? AIProviderCenterState(
                liveSettings: settings,
                keys: keys,
                claude: claude,
                providerState: providerState
            )
        )
    }

    var body: some View {
        SettingsAISectionContent(
            settings: settings,
            claude: claude,
            keys: keys,
            center: externalCenter ?? ownedCenter
        )
    }

    /// - Parameter localModelListed: whether a local server's (Ollama, LM Studio) or OpenCode's model is on its current
    ///   list (`UIProviderSetupState.localActivationIssue`). Only the provider's detail has that list: elsewhere such a
    ///   model is never activated from here.
    static func canExplicitlyActivate(settings: AppSettings, keys: APIKeyStore,
                                      claudeReady: Bool, codexStatus: CodexAccountStatus?,
                                      localModelListed: Bool = false) -> Bool {
        if let preset = settings.apiPreset {
            guard settings.setupProblem(forModel: settings.model, keys: keys) == nil else { return false }
            if preset.backend == .codex { return codexStatus == .chatGPT }
            if UIProviderSetupState.needsCurrentList(preset) { return localModelListed }
            return true
        }
        return claudeReady
    }

    @discardableResult
    static func explicitlyActivateIfAllowed(settings: AppSettings, keys: APIKeyStore,
                                            claudeReady: Bool, codexStatus: CodexAccountStatus?) -> Bool {
        guard canExplicitlyActivate(settings: settings, keys: keys, claudeReady: claudeReady, codexStatus: codexStatus) else {
            return false
        }
        return settings.activateAI(model: settings.model)
    }

    static func effortLabel(_ level: String) -> String {
        ReasoningEffortLevel.label(level)
    }
}

private struct SettingsAISectionContent: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var center: AIProviderCenterState
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var activationError: String?

    var body: some View {
        Group {
            if let entry = center.inspectedEntry {
                AIProviderDetailView(
                    center: center,
                    providerState: center.providerState,
                    entry: entry,
                    onBack: { center.requestBackToHub() }
                )
            } else {
                hubForm
            }
        }
        .onAppear {
            center.refreshCodexStatus()
        }
        .onChange(of: center.inspectedProviderID) { _, newID in
            if newID != nil { activationError = nil }
        }
        .onChange(of: settings.model) { _, _ in
            activationError = nil
        }
        .onChange(of: settings.isAIActivated) { _, activated in
            if activated { activationError = nil }
        }
        .confirmationDialog(
            l10n.tr("provider.discard.title"),
            isPresented: Binding(
                get: { center.pendingDiscardAction != nil },
                set: { presented in
                    if !presented && center.pendingDiscardAction != nil {
                        center.cancelDiscard()
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button(l10n.tr("provider.discard.confirm"), role: .destructive) {
                center.confirmDiscard()
            }
            Button(l10n.tr("provider.discard.keep_editing"), role: .cancel) {
                center.cancelDiscard()
            }
        } message: {
            Text(l10n.tr("provider.discard.message"))
        }
    }

    /// Native grouped-form row inset for bordered provider cards (`AIProviderConnectionRow`),
    /// keeping consistent framing across the active and other-connections sections without double-padding.
    private static let providerCardRowInsets = EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
    /// Vertical spacing between stacked provider cards in "Other connections" (matches `AIProviderCatalogView`).
    private static let providerCardSpacing: CGFloat = 6

    private var hubForm: some View {
        Form {
            if settings.isAIActivated {
                activeConnectionSection
            } else {
                activationBannerSection
            }

            otherConnectionsSection
            addProviderSection
            customInstructionsSection
        }
        .settingsForm()
    }

    private func sectionHeader(_ key: String) -> some View {
        Text(l10n.tr(key))
    }

    @ViewBuilder
    private var otherConnectionsSection: some View {
        let others = center.otherConnectionEntries
        if !others.isEmpty {
            Section {
                VStack(spacing: Self.providerCardSpacing) {
                    ForEach(others) { entry in
                        AIProviderConnectionRow(
                            entry: entry,
                            status: center.rowStatus(for: entry),
                            secondaryAction: hideAction(for: entry),
                            action: { center.inspectProvider(entry.id) }
                        )
                    }
                }
                .listRowInsets(Self.providerCardRowInsets)
            } header: {
                sectionHeader("provider.center.other_connections")
            }
        }
    }

    private func hideAction(for entry: ProviderCatalogEntry) -> AIProviderRowSecondaryAction {
        AIProviderRowSecondaryAction(
            title: l10n.tr("provider.center.action.hide"),
            accessibilityLabel: l10n.format("provider.center.action.hide.a11y", entry.localizedTitle),
            accessibilityHint: l10n.tr("provider.center.action.hide.hint"),
            action: {
                if center.hideProvider(entry.id) {
                    AccessibilityNotification.Announcement(
                        l10n.format("provider.center.a11y.hidden", entry.localizedTitle)
                    ).post()
                } else {
                    AccessibilityNotification.Announcement(
                        l10n.format("provider.center.a11y.hide_failed", entry.localizedTitle)
                    ).post()
                }
            }
        )
    }

    private var activationBannerSection: some View {
        // The banner uses the saved configuration: Claude Code counts only as checked at the saved path.
        let canActivate = SettingsAISectionView.canExplicitlyActivate(
            settings: settings,
            keys: keys,
            claudeReady: claude.isReady(for: settings.claudePath),
            codexStatus: center.codexStatus
        )
        let isCheckingSelection = settings.checkingModelID != nil
        let targetID = settings.providerID
        let providerEntry = ProviderCatalog.entry(id: targetID)
        return Section {
            SettingsStatusBanner(
                symbol: "cpu",
                tone: .accent,
                headline: l10n.tr(settings.isAISkipped ? "onboarding.step1.skipped_title" : "onboarding.step1.unselected_title"),
                detail: l10n.tr("app.hint.choose_ai"),
                actionTitle: (canActivate && !isCheckingSelection) ? l10n.tr("onboarding.ai.use_model") : nil,
                actionProminent: true,
                onAction: (canActivate && !isCheckingSelection) ? {
                    // Read again on the click: a check started or a path changed since drawing makes it not ready.
                    guard SettingsAISectionView.canExplicitlyActivate(
                        settings: settings,
                        keys: keys,
                        claudeReady: claude.isReady(for: settings.claudePath),
                        codexStatus: center.codexStatus
                    ) else { return }
                    activationError = nil
                    center.requestModelSelection(settings.model) { problem in
                        activationError = problem
                        if let problem {
                            AccessibilityNotification.Announcement(problem).post()
                        }
                    }
                } : nil
            )
            if isCheckingSelection || activationError != nil {
                SettingsModelSelectionStatusRows(
                    isChecking: isCheckingSelection,
                    error: activationError,
                    openProviderTitle: providerEntry.map { l10n.format("settings.ai.action.open_provider", $0.localizedTitle) },
                    onCancel: { center.cancelCurrentModelSelection() },
                    onOpenProvider: providerEntry == nil ? nil : {
                        activationError = nil
                        center.inspectProvider(targetID)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private var activeConnectionSection: some View {
        if let active = center.activeEntry {
            Section {
                AIProviderConnectionRow(
                    entry: active,
                    status: center.rowStatus(for: active),
                    isSelected: true,
                    action: { center.inspectProvider(active.id) }
                )
                .listRowInsets(Self.providerCardRowInsets)
                LabeledContent(l10n.tr("settings.ai.provider")) {
                    Text(active.localizedTitle)
                        .foregroundStyle(.primary)
                }
                LabeledContent(l10n.tr("settings.ai.model")) {
                    Text(ModelChoice.named(settings.model).displayName)
                        .foregroundStyle(.primary)
                }
                effortPickerRow
                if settings.checkingModelID != nil {
                    SettingsModelSelectionStatusRows(
                        isChecking: true,
                        error: nil,
                        openProviderTitle: nil,
                        onCancel: { center.cancelCurrentModelSelection() }
                    )
                }
            } header: {
                sectionHeader("provider.center.active_connection")
            } footer: {
                SettingsFooterText(
                    settings.apiPreset.map { settings.privacyNote(for: $0) }
                    ?? l10n.tr("settings.ai.claude_footer")
                )
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    private var effortPickerRow: some View {
        let options = settings.effortOptions
        if !options.isEmpty {
            let picker = Picker(l10n.tr("settings.ai.effort"), selection: $settings.selectedEffort) {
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

    private var addProviderSection: some View {
        Section {
            DisclosureGroup(
                isExpanded: $center.isCatalogExpanded,
                content: {
                    AIProviderCatalogView(
                        center: center,
                        onSelectProvider: { id in
                            center.inspectProvider(id)
                        }
                    )
                    .padding(.top, 6)
                },
                label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.uiAccent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(l10n.tr("provider.center.add_provider"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(SettingsTheme.ink)
                            Text(l10n.tr("provider.center.add_provider.subtitle"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            )
        }
    }

    private var customInstructionsSection: some View {
        Section {
            TextEditor(text: $settings.customInstructions)
                .font(.system(size: 13))
                .frame(minHeight: 88)
                .scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if settings.customInstructions.isEmpty {
                        Text(l10n.tr("settings.ai.custom_instructions.placeholder"))
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
        } header: {
            sectionHeader("settings.ai.custom_instructions")
        } footer: {
            SettingsFooterText(l10n.tr("settings.ai.custom_instructions.footer"))
                .padding(.top, 2)
        }
    }
}
