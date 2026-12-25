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
        ScrollViewReader { proxy in
            Form {
                if settings.isAIActivated {
                    activeConnectionSection
                } else {
                    activationBannerSection
                }

                otherConnectionsSection
                addProviderSection
                handoverLimitSection
                customInstructionsSection
            }
            .settingsForm()
            .onAppear {
                if center.scrollToLimitCounter > 0 {
                    center.scrollToLimitCounter = 0
                    DispatchQueue.main.async {
                        proxy.scrollTo(Self.limitSectionID, anchor: .center)
                    }
                }
            }
            .onChange(of: center.scrollToLimitCounter) { _, newValue in
                guard newValue > 0 else { return }
                center.scrollToLimitCounter = 0
                withAnimation(SettingsTheme.selectionSpring) {
                    proxy.scrollTo(Self.limitSectionID, anchor: .center)
                }
            }
        }
    }

    static let limitSectionID = "settings-limit-section"

    private var handoverLimitSection: some View {
        let footerKey: String = {
            switch settings.handoverMode {
            case .ask: return "settings.limit.footer.ask"
            case .auto: return "settings.limit.footer.auto"
            case .stop: return "settings.limit.footer.stop"
            }
        }()
        return Section {
            Picker(l10n.tr("settings.limit.mode"), selection: $settings.handoverMode) {
                Text(l10n.tr("settings.limit.mode.ask")).tag(HandoverMode.ask)
                Text(l10n.tr("settings.limit.mode.auto")).tag(HandoverMode.auto)
                Text(l10n.tr("settings.limit.mode.stop")).tag(HandoverMode.stop)
            }
            .pickerStyle(.segmented)
            .id(Self.limitSectionID)

            HandoverLimitSuccessorRow(
                settings: settings,
                limited: .claude,
                onAddProvider: { center.isCatalogExpanded = true }
            )
            HandoverLimitSuccessorRow(
                settings: settings,
                limited: .codex,
                onAddProvider: { center.isCatalogExpanded = true }
            )
        } header: {
            sectionHeader("settings.limit.title")
        } footer: {
            SettingsFooterText("\(l10n.tr(footerKey)) \(l10n.tr("settings.limit.footer.scope"))")
                .padding(.top, 2)
        }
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

/// Pure formatting helpers for Settings → AI → "When a limit runs out" successor menus.
enum HandoverSuccessorPickerCopy {
    /// Model title shown inside a provider's section of the successor menu: matches the command bar's model menu.
    static func menuItemTitle(for successor: HandoverSuccessor) -> String {
        let choice = ModelChoice.named(successor.modelID)
        let title = CommandBarComposer.menuTitle(for: choice).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? L10n.tr("model.none_chosen") : title
    }

    /// Short model title shown inside parentheses when the menu is closed ("GPT-6.3 Astra", "Sonnet 5.6").
    static func closedModelTitle(for successor: HandoverSuccessor) -> String {
        let choice = ModelChoice.named(successor.modelID)
        return (choice.tier == nil ? CommandBarComposer.menuTitle(for: choice) : choice.displayName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Closed menu title and VoiceOver value: "Codex (GPT-6.3 Astra)", "Claude (Sonnet 5.6)", or "No one chosen".
    static func closedValueTitle(for selected: HandoverSuccessor?) -> String {
        guard let selected else { return L10n.tr("settings.limit.none") }
        let modelTitle = closedModelTitle(for: selected)
        guard !modelTitle.isEmpty else { return selected.providerName }
        return L10n.format("settings.limit.choice", selected.providerName, modelTitle)
    }
}

/// One successor row ("Zamiast Claude" / "Zamiast Codex") inside Settings → AI → "Gdy skończy się limit".
private struct HandoverLimitSuccessorRow: View {
    @ObservedObject var settings: AppSettings
    let limited: LimitedProvider
    let onAddProvider: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var primaryName: String { limited == .claude ? "Claude" : "Codex" }
    private var rowTitle: String {
        l10n.tr(limited == .claude ? "settings.limit.claude" : "settings.limit.codex")
    }

    var body: some View {
        let sections = settings.handoverSuccessorSections(for: limited)
        let selected = settings.handoverSuccessor(for: settings.handoverSuccessorID(for: limited), excluding: limited)
        let removedName = settings.handoverRemovedSuccessorName(for: limited)
        let addressChanged = settings.handoverAutoAddressChanged(for: limited)
        let disabled = settings.handoverMode == .stop
        let showsAddButton = sections.isEmpty && removedName == nil

        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                labelBlock(selected: selected, removedName: removedName, addressChanged: addressChanged, choicesEmpty: sections.isEmpty)
                    .frame(maxWidth: .infinity, alignment: .leading)
                control(sections: sections, selected: selected, showsAddButton: showsAddButton, disabled: disabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 6) {
                labelBlock(selected: selected, removedName: removedName, addressChanged: addressChanged, choicesEmpty: sections.isEmpty)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    control(sections: sections, selected: selected, showsAddButton: showsAddButton, disabled: disabled)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func labelBlock(selected: HandoverSuccessor?, removedName: String?,
                            addressChanged: Bool, choicesEmpty: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(rowTitle)
                .font(.system(size: 13))
                .foregroundStyle(SettingsTheme.ink)
            if let removedName {
                warningLine(l10n.format("settings.limit.removed", removedName))
            } else if addressChanged, let selected {
                warningLine(l10n.format("settings.limit.address_changed", selected.providerName))
            } else if settings.handoverMode == .stop, selected != nil {
                descriptionText(l10n.tr("settings.limit.unused"))
            } else if choicesEmpty {
                descriptionText(l10n.tr("settings.limit.no_others"))
            } else if let selected {
                let key = settings.handoverMode == .auto ? "settings.limit.auto_detail" : "settings.limit.destination"
                descriptionText(l10n.format(key, selected.providerName))
                if selected.isLoopback {
                    descriptionText(l10n.tr("limit.this_mac"))
                } else if let address = selected.destinationAddress {
                    Text(verbatim: address)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                descriptionText(l10n.format("settings.limit.none_detail", primaryName))
            }
        }
    }

    private func warningLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.uiNotice)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func descriptionText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func options(_ sections: [AppSettings.HandoverSuccessorSection]) -> some View {
        Text(l10n.tr("settings.limit.none")).tag("")
        ForEach(sections) { section in
            Section(section.title) {
                ForEach(section.choices, id: \.modelID) { choice in
                    Text(HandoverSuccessorPickerCopy.menuItemTitle(for: choice)).tag(choice.modelID)
                }
            }
        }
    }

    @ViewBuilder
    private func control(sections: [AppSettings.HandoverSuccessorSection], selected: HandoverSuccessor?,
                         showsAddButton: Bool, disabled: Bool) -> some View {
        if showsAddButton {
            Button(l10n.tr("provider.center.add_provider"), action: onAddProvider)
                .controlSize(.small)
                .disabled(disabled)
        } else {
            let selection = Binding<String>(
                get: { selected?.modelID ?? "" },
                set: { settings.setHandoverSuccessorModelSelection($0, for: limited) }
            )
            let valueLabel = HandoverSuccessorPickerCopy.closedValueTitle(for: selected)
            Group {
                if #available(macOS 15, *) {
                    Picker(selection: selection) {
                        options(sections)
                    } label: {
                        Text(rowTitle)
                    } currentValueLabel: {
                        Text(valueLabel)
                    }
                } else {
                    // Closed, it shows only the model. The line next to it names the AI.
                    Picker(rowTitle, selection: selection) { options(sections) }
                }
            }
            .pickerStyle(.menu)
            .labelsHidden() // VoiceOver still reads the label
            .disabled(disabled)
            .accessibilityValue(valueLabel)
            .accessibilityHint(l10n.format("settings.limit.successor_hint", primaryName))
        }
    }
}
