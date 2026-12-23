import SwiftUI
import GlideCore

/// Astra clip status with one fix, a checklist of what clips need, and how recording and privacy work.
struct SettingsAstraClipsSectionView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var shortcuts: ShortcutCenter
    @ObservedObject var aiCenter: AIProviderCenterState
    var onOpenShortcuts: () -> Void
    var onOpenCodex: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var selectionError: String?

    var body: some View {
        let summary = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: shortcuts)
        let checks = SettingsAstraClipCheck.evaluate(settings: settings, shortcuts: shortcuts)
        let key = settings.astraClipHotKey?.displayName ?? l10n.tr("settings.astra.key_fallback")
        let isCheckingSelection = settings.checkingModelID != nil
        Form {
            Section {
                SettingsStatusBanner(
                    symbol: bannerSymbol(for: summary.tone),
                    tone: bannerTone(for: summary.tone),
                    headline: summary.headline,
                    detail: summary.detail,
                    actionTitle: (isCheckingSelection && summary.quickAction == .switchToAstra)
                        ? nil
                        : actionTitle(for: summary.quickAction),
                    actionProminent: summary.quickAction == .switchToAstra,
                    onAction: (isCheckingSelection && summary.quickAction == .switchToAstra)
                        ? nil
                        : summary.quickAction.map { action in
                            { perform(action) }
                        }
                )
                SettingsModelSelectionStatusRows(
                    isChecking: isCheckingSelection,
                    error: selectionError,
                    openProviderTitle: l10n.tr("settings.astra.action.open_codex"),
                    openProviderHint: l10n.tr("settings.astra.action.open_codex.hint"),
                    onCancel: { aiCenter.cancelCurrentModelSelection() },
                    onOpenProvider: {
                        selectionError = nil
                        onOpenCodex()
                    }
                )
                Toggle(l10n.tr("settings.astra.toggle"), isOn: $settings.astraClipConsent)
            }

            Section(l10n.tr("settings.astra.needs_header")) {
                ForEach(checks.filter { $0.kind != .consent }) { check in
                    checkRow(check)
                }
            }

            Section(l10n.tr("settings.astra.how_header")) {
                SettingsInfoRow(
                    systemImage: "hand.tap",
                    title: l10n.tr("settings.astra.how.hold.title"),
                    detail: l10n.format("settings.astra.how.hold.detail", key, String(SettingsAstraClipSummary.maxClipSeconds))
                )
                SettingsInfoRow(
                    systemImage: "rectangle.dashed.and.paperclip",
                    title: l10n.tr("settings.astra.how.capture.title"),
                    detail: l10n.tr("settings.astra.how.capture.detail")
                )
                SettingsInfoRow(
                    systemImage: "lock",
                    title: l10n.tr("settings.astra.how.privacy.title"),
                    detail: l10n.tr("settings.astra.how.privacy.detail")
                )
                SettingsInfoRow(
                    systemImage: "text.bubble",
                    title: l10n.tr("settings.astra.how.answer.title"),
                    detail: l10n.tr("settings.astra.how.answer.detail")
                )
            }
        }
        .settingsForm()
        .onAppear {
            selectionError = nil
        }
        .onChange(of: settings.model) { _, _ in
            selectionError = nil
        }
        .onChange(of: settings.isAIActivated) { _, _ in
            selectionError = nil
        }
    }

    private func checkRow(_ check: SettingsAstraClipCheck) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                if check.kind == .shortcut {
                    SettingsKeycap(text: check.value)
                    Button(l10n.tr("settings.astra.change_shortcut"), action: onOpenShortcuts)
                        .controlSize(.small)
                } else {
                    Text(check.value)
                        .foregroundStyle(check.isMet ? SettingsTheme.inkSecondary : Color.orange)
                        .lineLimit(1)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: check.isMet ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(check.isMet ? Color.green.opacity(0.85) : Color.orange)
                Text(check.title)
            }
        }
        .accessibilityValue(l10n.format(check.isMet ? "settings.astra.a11y_ok" : "settings.astra.a11y_blocked", check.value))
    }

    private func bannerSymbol(for tone: SettingsAstraClipSummary.Tone) -> String {
        switch tone {
        case .ready: return "checkmark.circle.fill"
        case .needsSwitchToAstra: return "arrow.triangle.2.circlepath.circle.fill"
        case .blocked: return "exclamationmark.triangle.fill"
        case .off: return "record.circle"
        }
    }

    private func bannerTone(for tone: SettingsAstraClipSummary.Tone) -> SettingsBadgeTone {
        switch tone {
        case .ready: return .positive
        case .needsSwitchToAstra: return .accent
        case .blocked: return .warning
        case .off: return .neutral
        }
    }

    private func actionTitle(for action: SettingsAstraClipSummary.QuickAction?) -> String? {
        switch action {
        case .switchToAstra: return l10n.tr("settings.astra.action.switch")
        case .enableScreenshots: return l10n.tr("settings.astra.action.screenshots")
        case .enableCodexImages: return l10n.tr("settings.astra.action.codex_images")
        case .openShortcuts: return l10n.tr("settings.astra.action.shortcuts")
        case nil: return nil
        }
    }

    private func perform(_ action: SettingsAstraClipSummary.QuickAction) {
        switch action {
        case .switchToAstra:
            selectionError = nil
            aiCenter.requestModelSelection(AppSettings.astraClipModelID) { problem in
                selectionError = problem
                if let problem {
                    AccessibilityNotification.Announcement(problem).post()
                }
            }
        case .enableScreenshots:
            settings.screenshotPolicy = .auto
        case .enableCodexImages:
            settings.setImageMode(.automatic, for: .codex)
        case .openShortcuts:
            onOpenShortcuts()
        }
    }
}

/// Pointer speed, screenshot cadence and resolution, task step limit, and on-screen drawings.
struct SettingsBehaviorSectionView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var loginItem: LoginItemController
    @ObservedObject var studio: GlideStudioMode
    let updates: UpdateModel?
    var onOpenAppearance: (() -> Void)?
    @ObservedObject private var l10n = AppLocalization.shared

    private static let defaultScreenshotWidths = [1024, 1280, 1568]

    init(settings: AppSettings, loginItem: LoginItemController, studio: GlideStudioMode? = nil,
         updates: UpdateModel? = nil, onOpenAppearance: (() -> Void)? = nil) {
        self.settings = settings
        self.loginItem = loginItem
        self.studio = studio ?? .shared
        self.updates = updates
        self.onOpenAppearance = onOpenAppearance
    }

    static func recordingFooterKey(allowCapture: Bool) -> String {
        allowCapture
            ? "settings.behavior.recording_show_bar_footer_on"
            : "settings.behavior.recording_show_bar_footer_off"
    }

    static func recordingNotesFooterKey(allowCapture: Bool) -> String {
        allowCapture
            ? "settings.behavior.recording_notes_footer_on"
            : "settings.behavior.recording_notes_footer_off"
    }

    static func confirmEveryChangeFooterKey(enabled: Bool) -> String {
        enabled
            ? "settings.behavior.confirm_every_change.footer_on"
            : "settings.behavior.confirm_every_change.footer_off"
    }

    var body: some View {
        Form {
            Section {
                Picker(l10n.tr("settings.language.picker"), selection: $settings.interfaceLanguage) {
                    Text(InterfaceLanguage.system.displayName).tag(InterfaceLanguage.system)
                    Text(InterfaceLanguage.polish.displayName).tag(InterfaceLanguage.polish)
                    Text(InterfaceLanguage.english.displayName).tag(InterfaceLanguage.english)
                }
            } header: {
                Text(l10n.tr("settings.language.section_title"))
            } footer: {
                SettingsFooterText(l10n.format("settings.language.footer", settings.resolvedInterfaceLanguage.nativeDisplayName))
            }
            if let updates { SettingsUpdatesSection(settings: settings, updates: updates) }
            Section {
                Toggle(l10n.tr("settings.behavior.confirm_every_change.toggle"), isOn: $settings.confirmEveryChange)
                    .accessibilityLabel(l10n.tr("settings.behavior.confirm_every_change.toggle"))
                    .accessibilityHint(l10n.tr(Self.confirmEveryChangeFooterKey(enabled: settings.confirmEveryChange)))
            } header: {
                Text(l10n.tr("settings.behavior.confirm_every_change.header"))
            } footer: {
                SettingsFooterText(l10n.tr(Self.confirmEveryChangeFooterKey(enabled: settings.confirmEveryChange)))
            }
            Section {
                ScreenPresencePicker(settings: settings, compact: true, onOpenAppearance: onOpenAppearance)
                    .padding(.vertical, 4)
            } header: {
                Text(l10n.tr("presence.title"))
            } footer: {
                SettingsFooterText(l10n.tr("settings.behavior.bar_footer"))
            }
            Section {
                Toggle(l10n.tr("settings.behavior.recording_show_bar_toggle"), isOn: $studio.showCommandBarInCapture)
                    .accessibilityLabel(l10n.tr("settings.behavior.recording_show_bar_toggle"))
                    .accessibilityHint(l10n.tr(Self.recordingFooterKey(allowCapture: studio.showCommandBarInCapture)))
                SettingsFooterText(l10n.tr(Self.recordingFooterKey(allowCapture: studio.showCommandBarInCapture)))
                Toggle(l10n.tr("settings.behavior.recording_notes_toggle"), isOn: $studio.showNoteShelfInCapture)
                    .accessibilityLabel(l10n.tr("settings.behavior.recording_notes_toggle"))
                    .accessibilityHint(l10n.tr(Self.recordingNotesFooterKey(allowCapture: studio.showNoteShelfInCapture)))
            } header: {
                Text(l10n.tr("settings.behavior.recording_header"))
            } footer: {
                SettingsFooterText(l10n.tr(Self.recordingNotesFooterKey(allowCapture: studio.showNoteShelfInCapture)))
            }
            Section {
                Toggle(l10n.tr("settings.behavior.launch_at_login"), isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { loginItem.setEnabled($0) }
                ))
                if loginItem.needsApproval {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n.tr("settings.behavior.login_approval"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(l10n.tr("settings.behavior.open_system_settings")) {
                            loginItem.openSystemSettings()
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                } else if let error = loginItem.errorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                SettingsFooterText(l10n.tr("settings.behavior.login_footer"))
            }
            Section {
                if studio.isRecording {
                    LabeledContent(l10n.tr("settings.behavior.presentation_recording_label"), value: l10n.tr("settings.behavior.presentation_recording_value"))
                } else {
                    Toggle(l10n.tr("settings.behavior.presentation_toggle"), isOn: $studio.isManual)
                }
                Toggle(l10n.tr("settings.behavior.dismiss_on_mouse_move"), isOn: $settings.dismissOnMouseMove)
                Toggle(l10n.tr("settings.behavior.fade_drawings"), isOn: Binding(
                    get: { !settings.keepAnnotations }, set: { settings.keepAnnotations = !$0 }))
            } header: {
                Text(l10n.tr("settings.behavior.drawings_header"))
            } footer: {
                SettingsFooterText(l10n.tr("settings.behavior.drawings_footer"))
            }
            Section(l10n.tr("settings.behavior.pointer_header")) {
                Picker(l10n.tr("settings.behavior.mouse_speed"), selection: $settings.mouseSpeed) {
                    ForEach(MouseSpeed.allCases) { Text($0.displayName).tag($0) }
                }
                Picker(l10n.tr("settings.behavior.screenshots"), selection: $settings.screenshotPolicy) {
                    Text(l10n.tr("settings.astra.value.auto")).tag(ScreenshotPolicy.auto)
                    Text(l10n.tr("settings.astra.value.always")).tag(ScreenshotPolicy.always)
                    Text(l10n.tr("settings.astra.value.never")).tag(ScreenshotPolicy.never)
                }
                .pickerStyle(.segmented)
                Picker(l10n.tr("settings.behavior.screenshot_width"), selection: $settings.screenshotWidth) {
                    ForEach(screenshotWidths, id: \.self) { Text(l10n.format("settings.behavior.px_format", String($0))).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            Section(l10n.tr("settings.behavior.task_header")) {
                Stepper(value: $settings.maxStepsPerTask, in: 5...200, step: 5) {
                    LabeledContent(l10n.tr("settings.behavior.max_steps"), value: "\(settings.maxStepsPerTask)")
                }
                Toggle(l10n.tr("settings.behavior.pause_on_input"), isOn: $settings.pauseOnUserInput)
                Toggle(l10n.tr("settings.behavior.instant_commands"), isOn: $settings.instantCommands)
            }

        }
        .settingsForm()
        .onAppear {
            loginItem.refresh()
        }
    }

    private var screenshotWidths: [Int] {
        Self.defaultScreenshotWidths.contains(settings.screenshotWidth)
            ? Self.defaultScreenshotWidths
            : Self.defaultScreenshotWidths + [settings.screenshotWidth]
    }
}

/// System privacy permissions split into required automation permissions and optional voice permissions.
struct SettingsPermissionsSectionView: View {
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Form {
            Section {
                ForEach(PermissionKind.allCases.filter(\.isRequired)) { kind in
                    permissionRow(for: kind)
                }
            } header: {
                Text(l10n.tr("permissions.section.required"))
            } footer: {
                SettingsFooterText(l10n.tr("permissions.section.required.footer"))
            }

            Section {
                ForEach(PermissionKind.allCases.filter { !$0.isRequired }) { kind in
                    permissionRow(for: kind)
                }
            } header: {
                Text(l10n.tr("permissions.section.optional"))
            } footer: {
                SettingsFooterText(l10n.tr("permissions.section.optional.footer"))
            }
        }
        .settingsForm()
    }

    private func permissionRow(for kind: PermissionKind) -> some View {
        UIPermissionRow(
            title: kind.displayName,
            detail: kind.purpose,
            state: permissions.state(kind),
            isRequesting: permissions.requesting.contains(kind),
            onGrant: { permissions.request(kind) },
            onOpenSettings: { permissions.openSystemSettings(kind) }
        )
    }
}
