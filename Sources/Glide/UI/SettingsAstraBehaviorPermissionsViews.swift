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
                let highlighted = activeBlockerKind(for: summary)
                ForEach(checks.filter { $0.kind != .consent }) { check in
                    checkRow(check, highlighted: highlighted == check.kind)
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

    /// In variant B, when Astra clips are off there is no urgent fix; once turned on, only the single
    /// current blocker from `SettingsAstraClipSummary` uses `Color.uiNotice`.
    private func activeBlockerKind(for summary: SettingsAstraClipSummary) -> SettingsAstraClipCheck.Kind? {
        guard settings.astraClipConsent else { return nil }
        switch summary.tone {
        case .needsSwitchToAstra:
            return .model
        case .blocked:
            switch summary.quickAction {
            case .switchToAstra: return .model
            case .enableScreenshots: return .screenshots
            case .enableCodexImages: return .images
            case .openShortcuts: return .shortcut
            case nil: return nil
            }
        case .ready, .off:
            return nil
        }
    }

    private func checkRow(_ check: SettingsAstraClipCheck, highlighted: Bool) -> some View {
        let unmetColor: Color = highlighted ? Color.uiNotice : SettingsTheme.inkSecondary
        let shortcutConfigured = settings.astraClipHotKey != nil
        let shortcutInactive = check.kind == .shortcut && shortcutConfigured && !check.isMet
        let accessibleValue: String = {
            if check.isMet {
                return l10n.format("settings.astra.a11y_ok", check.value)
            }
            let detail = shortcutInactive ? "\(l10n.tr("settings.astra.value.inactive")), \(check.value)" : check.value
            return settings.astraClipConsent
                ? l10n.format("settings.astra.a11y_blocked", detail)
                : detail
        }()
        return LabeledContent {
            HStack(spacing: 8) {
                if check.kind == .shortcut {
                    if shortcutInactive {
                        Text(l10n.tr("settings.astra.value.inactive"))
                            .foregroundStyle(unmetColor)
                            .lineLimit(1)
                    }
                    if shortcutConfigured {
                        SettingsKeycap(text: check.value)
                    } else {
                        Text(check.value)
                            .foregroundStyle(unmetColor)
                            .lineLimit(1)
                    }
                    Button(l10n.tr("settings.astra.change_shortcut"), action: onOpenShortcuts)
                        .controlSize(.small)
                } else {
                    Text(check.value)
                        .foregroundStyle(check.isMet ? SettingsTheme.inkSecondary : unmetColor)
                        .lineLimit(1)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: check.isMet ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(check.isMet ? Color.green.opacity(0.85) : unmetColor)
                Text(check.title)
            }
        }
        .accessibilityValue(accessibleValue)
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

    static func recordingOrbFooterKey(allowCapture: Bool) -> String {
        allowCapture
            ? "settings.behavior.recording_orb_footer_on"
            : "settings.behavior.recording_orb_footer_off"
    }

    static func recordingBubbleFooterKey(allowCapture: Bool) -> String {
        allowCapture
            ? "settings.behavior.recording_bubble_footer_on"
            : "settings.behavior.recording_bubble_footer_off"
    }

    static func recordingConfirmationFooterKey(allowCapture: Bool) -> String {
        allowCapture
            ? "settings.behavior.recording_confirmation_footer_on"
            : "settings.behavior.recording_confirmation_footer_off"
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
                SettingsFooterText(l10n.tr(Self.recordingNotesFooterKey(allowCapture: studio.showNoteShelfInCapture)))
                Toggle(l10n.tr("settings.behavior.recording_orb_toggle"), isOn: $studio.showOrbInCapture)
                    .accessibilityLabel(l10n.tr("settings.behavior.recording_orb_toggle"))
                    .accessibilityHint(l10n.tr(Self.recordingOrbFooterKey(allowCapture: studio.showOrbInCapture)))
                SettingsFooterText(l10n.tr(Self.recordingOrbFooterKey(allowCapture: studio.showOrbInCapture)))
                Toggle(l10n.tr("settings.behavior.recording_bubble_toggle"), isOn: $studio.showBubbleInCapture)
                    .accessibilityLabel(l10n.tr("settings.behavior.recording_bubble_toggle"))
                    .accessibilityHint(l10n.tr(Self.recordingBubbleFooterKey(allowCapture: studio.showBubbleInCapture)))
                SettingsFooterText(l10n.tr(Self.recordingBubbleFooterKey(allowCapture: studio.showBubbleInCapture)))
                Toggle(l10n.tr("settings.behavior.recording_confirmation_toggle"), isOn: $studio.showConfirmationInCapture)
                    .accessibilityLabel(l10n.tr("settings.behavior.recording_confirmation_toggle"))
                    .accessibilityHint(l10n.tr(Self.recordingConfirmationFooterKey(allowCapture: studio.showConfirmationInCapture)))
            } header: {
                Text(l10n.tr("settings.behavior.recording_header"))
            } footer: {
                SettingsFooterText(l10n.tr(Self.recordingConfirmationFooterKey(allowCapture: studio.showConfirmationInCapture)))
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
                            .foregroundStyle(Color.uiNotice)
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
                    Toggle(isOn: $studio.isManual) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l10n.tr("settings.behavior.presentation_toggle"))
                            Text(l10n.tr("settings.behavior.presentation_until_quit"))
                                .font(.system(size: 11.5))
                                .foregroundStyle(SettingsTheme.inkSecondary)
                        }
                    }
                    .accessibilityLabel(l10n.tr("settings.behavior.presentation_toggle"))
                    .accessibilityHint(l10n.tr("settings.behavior.presentation_until_quit"))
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
            NoScreenshotsView(settings: settings)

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
    @ObservedObject var screenRelaunchState: ScreenPermissionRelaunchState
    var onOpenPermissionCard: ((PermissionKind) -> Void)? = nil
    var onRelaunchForScreenPermission: (() -> String?)? = nil
    @State private var screenRelaunchError: String?
    @ObservedObject private var l10n = AppLocalization.shared

    @MainActor
    init(
        permissions: UIPermissionMonitor,
        screenRelaunchState: ScreenPermissionRelaunchState? = nil,
        onOpenPermissionCard: ((PermissionKind) -> Void)? = nil,
        onRelaunchForScreenPermission: (() -> String?)? = nil
    ) {
        self.permissions = permissions
        self.screenRelaunchState = screenRelaunchState ?? ScreenPermissionRelaunchState()
        self.onOpenPermissionCard = onOpenPermissionCard
        self.onRelaunchForScreenPermission = onRelaunchForScreenPermission
    }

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

    @ViewBuilder
    private func permissionRow(for kind: PermissionKind) -> some View {
        let opensCard = kind == .screenRecording || kind == .accessibility
        let awaitsScreenReopen = kind == .screenRecording
            && !permissions.accessStatus(.screenRecording).isGranted
            && screenRelaunchState.openedSettingsWithoutGrant
        let openAction: () -> Void = {
            if kind == .screenRecording {
                screenRelaunchState.markSettingsOpened(currentlyGranted: permissions.accessStatus(.screenRecording).isGranted)
            }
            if opensCard, let onOpenPermissionCard {
                onOpenPermissionCard(kind)
            } else {
                permissions.openSystemSettings(kind)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            UIPermissionRow(
                title: kind.displayName,
                detail: kind.purpose,
                state: permissions.state(kind),
                isRequesting: permissions.requesting.contains(kind),
                neutralStatusText: awaitsScreenReopen ? l10n.tr("permission.status.reopen_needed") : nil,
                onGrant: {
                    if opensCard {
                        openAction()
                    } else {
                        permissions.request(kind)
                    }
                },
                onOpenSettings: openAction
            )
            if awaitsScreenReopen {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 10) {
                        Text(l10n.tr("permission.screen.relaunch_hint"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(l10n.tr("onboarding.screen.relaunch")) {
                            screenRelaunchError = nil
                            if let onRelaunchForScreenPermission {
                                screenRelaunchError = onRelaunchForScreenPermission()
                            } else {
                                do {
                                    try permissions.relaunchApp()
                                } catch {
                                    screenRelaunchError = (error as? LocalizedError)?.errorDescription ?? L10n.tr("permission.relaunch.failed")
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                    if let screenRelaunchError {
                        Text(screenRelaunchError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.uiNotice)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 28)
            }
            if kind == .accessibility, permissions.accessStatus(.accessibility) == .grantedUnknownScope {
                HStack(alignment: .center, spacing: 10) {
                    Text(l10n.tr("onboarding.clicking.unknown_scope.detail"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(l10n.tr("onboarding.permission.open_settings")) {
                        permissions.openSystemSettings(.accessibility)
                    }
                    .controlSize(.small)
                }
                .padding(.leading, 28)
            }
        }
    }
}
