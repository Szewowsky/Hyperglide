import AppKit
import SwiftUI
import GlideCore

/// The Settings window: a sidebar-navigated SwiftUI interface bound directly to `AppSettings`.
/// Always dark graphite (`darkAqua`), whatever the system appearance.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    /// Size of a first-time window.
    static let defaultContentSize = NSSize(width: 860, height: 660)
    /// Smallest content size. A saved frame below it (from an older, smaller window) is enlarged on show.
    static let minimumContentSize = NSSize(width: 640, height: 500)

    private let window: UIEditableWindow
    private let permissionMonitor: UIPermissionMonitor
    private let claudeStatus: UIClaudeStatusModel
    private let audioDevices: AudioInputDeviceCatalog
    private let shortcuts: ShortcutCenter
    private let loginItem: LoginItemController
    private let navigation: SettingsNavigationModel
    private let aiCenter: AIProviderCenterState
    private let standby: StandbyUIState
    private var hasBeenShown = false
    private let autosavesFrame: Bool

    /// `autosavesFrame: false` (debug snapshots) leaves the user's saved window frame alone.
    /// `shortcuts` registers changed shortcuts; nil (snapshots) accepts them without registering anything.
    /// `claudeCheck` checks Claude Code at the path edited (`""` = found automatically) and wins over `claudeStatus`,
    /// which doesn't look at the path (test doubles).
    init(settings: AppSettings, claudeStatus: @escaping () async -> ClaudeStatus = { ClaudeStatus() },
         claudeCheck: ((String) async -> ClaudeStatus)? = nil, permissions: PermissionsProviding,
         shortcuts: ShortcutCenter? = nil, loginItem: LoginItemController? = nil,
         keys: APIKeyStore? = nil,
         codexStatusProvider: (@MainActor () -> CodexAccountStatus?)? = nil,
         makeProviderState: (@MainActor () -> UIProviderSetupState)? = nil,
         updates: UpdateModel? = nil,
         saveStatus: SettingsSaveStatus? = nil,
         screenRelaunchState: ScreenPermissionRelaunchState? = nil,
         standby: StandbyUIState? = nil,
         onOpenPermissionCard: ((PermissionKind) -> Void)? = nil,
         onRelaunchForScreenPermission: (() -> String?)? = nil,
         onOpenSkills: (() -> Void)? = nil,
         agents: MCPAgents? = nil,
         onLicenses: @escaping () -> Void = {}, autosavesFrame: Bool = true) {
        self.autosavesFrame = autosavesFrame
        navigation = SettingsNavigationModel(hasAgents: agents != nil)
        permissionMonitor = UIPermissionMonitor(permissions: permissions)
        let claude = claudeCheck.map { UIClaudeStatusModel(check: $0) } ?? UIClaudeStatusModel(fetch: claudeStatus)
        self.claudeStatus = claude
        self.audioDevices = AudioInputDeviceCatalog()
        let activeShortcuts = shortcuts ?? ShortcutCenter(settings: settings, registrar: InertHotKeyRegistrar())
        self.shortcuts = activeShortcuts
        let activeLoginItem = loginItem ?? LoginItemController(service: InertLoginItemService())
        self.loginItem = activeLoginItem
        let resolvedKeys = keys ?? .shared
        let providerState = makeProviderState?() ?? UIProviderSetupState()
        // nil = the center's own default: the Codex tracker's status. Whether a CLI is installed is
        // `settings.cliInstallCheck`, as for both bars (isolated settings find no program).
        let center = AIProviderCenterState(
            liveSettings: settings,
            keys: resolvedKeys,
            claude: claude,
            providerState: providerState,
            codexStatusProvider: codexStatusProvider
        )
        self.aiCenter = center
        let activeStandby = standby ?? StandbyUIState()
        self.standby = activeStandby
        window = UIEditableWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true)
        super.init()

        center.onCloseWindow = { [weak self] in self?.performWindowClose() }
        center.onSwitchSection = { [weak self] section in
            self?.switchToSection(section)
        }

        window.title = SettingsBrand.wordmark
        // The connections section can contain a private path even before a folder is shared.
        if agents != nil { window.sharingType = .none }
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContentSize
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titlebarAppearsTransparent = true
        if autosavesFrame { window.setFrameAutosaveName("GlideSettingsWindow") }
        let host = NSHostingView(rootView: SettingsView(
            settings: settings,
            permissions: permissionMonitor,
            claude: claude,
            audioDevices: audioDevices,
            shortcuts: activeShortcuts,
            loginItem: activeLoginItem,
            navigation: navigation,
            aiCenter: center,
            updates: updates,
            saveStatus: saveStatus ?? .clean,
            screenRelaunchState: screenRelaunchState ?? ScreenPermissionRelaunchState(),
            standby: activeStandby,
            onSelectSection: { [weak self] section in self?.selectSection(section) },
            onOpenPermissionCard: onOpenPermissionCard,
            onRelaunchForScreenPermission: onRelaunchForScreenPermission,
            onOpenSkills: onOpenSkills,
            agents: agents,
            onLicenses: onLicenses,
            onDone: { [weak self] in _ = self?.requestClose() }))
        // Only enforce the minimum size; the user may resize the window freely.
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.delegate = self
    }

    /// Switches the active Settings section (guarding unsaved AI drafts and canceling shortcut recording).
    func selectSection(_ section: SettingsSection) {
        let previous = navigation.selectedSection
        _ = aiCenter.requestSectionSwitch(to: section, currentlyInAI: previous == .ai) { target in
            switchToSection(target)
        }
    }

    /// Navigates to the AI section on a specific target without showing/activating the window. Unsaved changes of
    /// the provider being edited are asked about first, also when the bar asks for that same provider again.
    func navigateToAI(_ target: SettingsAITarget = .overview) {
        if navigation.selectedSection != .ai {
            switchToSection(.ai)
        }
        aiCenter.requestNavigation(to: target)
    }

    private func switchToSection(_ target: SettingsSection) {
        if target != navigation.selectedSection {
            aiCenter.cancelOwnedModelSelection()
        }
        navigation.select(target, canceling: shortcuts)
        if target == .ai {
            recheckClaudeIfNeeded(onlyWhenUnchecked: true)
        }
    }

    /// Opens the AI section on a specific target (hub, expanded catalog, connections, or a specific provider)
    /// without creating a second window and while guarding any unsaved AI draft.
    func openAI(_ target: SettingsAITarget = .overview) {
        navigateToAI(target)
        show()
    }

    var windowForTesting: NSWindow {
        window
    }

    var selectedSection: SettingsSection {
        navigation.selectedSection
    }

    var hasUnsavedAIDraft: Bool {
        aiCenter.hasUnsavedChanges
    }

    /// Something here is typed, picked or being recorded and not saved yet: a provider's draft with its key, an editor or a
    /// question over the window, a shortcut, a sign-in waiting in the browser, or text the user is typing now.
    var hasOpenEdit: Bool {
        if aiCenter.hasUnsavedChanges || shortcuts.isRecording || CodexAccountStatusModel.signInsUnderWay > 0 { return true }
        guard window.isVisible || window.isMiniaturized else { return false }
        if window.attachedSheet != nil { return true }
        // Other fields save as one types, so the caret alone matters only while the window has the keyboard.
        guard window.isKeyWindow, let text = window.firstResponder as? NSTextView else { return false }
        return text.isEditable && !text.string.isEmpty
    }

    var pendingAIDiscardAction: AIProviderDiscardAction? {
        aiCenter.pendingDiscardAction
    }

    var inspectedAIProviderID: String? {
        aiCenter.inspectedProviderID
    }

    var isAICatalogExpanded: Bool {
        aiCenter.isCatalogExpanded
    }

    var aiCenterForTesting: AIProviderCenterState {
        aiCenter
    }

    /// Shows the window and activates Glide (it is a normal window).
    func show() {
        if !hasBeenShown {
            hasBeenShown = true
            if !autosavesFrame || !window.setFrameUsingName("GlideSettingsWindow") { window.center() }
            enforceMinimumSize()
        }
        keepOnScreen()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        permissionMonitor.setActive(true)
        audioDevices.startObserving()
        loginItem.refresh()
        recheckClaudeIfNeeded(onlyWhenUnchecked: false)
    }

    private var isShowingClaudePath: Bool {
        guard navigation.selectedSection == .ai else { return false }
        if let inspected = aiCenter.inspectedProviderID {
            return inspected == AppSettings.claudeProviderID
        }
        return aiCenter.liveSettings.usesClaudeCode
    }

    /// Only a check nobody asked for: it runs for the saved path, never for one just typed (`recheck()`).
    private func recheckClaudeIfNeeded(onlyWhenUnchecked: Bool) {
        guard isShowingClaudePath, !claudeStatus.isChecking else { return }
        if onlyWhenUnchecked && claudeStatus.currentStatus != nil { return }
        claudeStatus.recheck()
    }

    /// An autosaved frame from the old, smaller window would open cramped: grow it to at least the minimum.
    func enforceMinimumSize() {
        let content = window.contentRect(forFrameRect: window.frame).size
        let minimum = Self.minimumContentSize
        guard content.width < minimum.width || content.height < minimum.height else { return }
        window.setContentSize(NSSize(width: max(content.width, Self.defaultContentSize.width),
                                     height: max(content.height, Self.defaultContentSize.height)))
    }

    /// A saved frame from another display, or one taller than this screen, can put the title bar
    /// (and its close button) out of reach: shrink and move the window into the visible area.
    private func keepOnScreen() {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: false) }
    }

    /// Debug (`--panel-snapshot`): renders the window's content to a PNG.
    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    func close() {
        _ = requestClose()
    }

    /// Attempts to close the Settings window; prompts to discard when an AI draft has unsaved changes.
    @discardableResult
    func requestClose() -> Bool {
        aiCenter.requestWindowClose { [weak self] in
            self?.performWindowClose()
        }
    }

    private func performWindowClose() {
        window.close()
    }

    func forceCloseForTesting() {
        aiCenter.cleanupOnWindowClose()
        window.close()
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if aiCenter.hasUnsavedChanges {
            aiCenter.requestDiscard(.closeWindow)
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        shortcuts.recorder.stop()
        MicrophoneCheck.shared.cancel()
        permissionMonitor.setActive(false)
        audioDevices.stopObserving()
        loginItem.clearError()
        aiCenter.cleanupOnWindowClose()
        // Don't leave Glide active without a window: typing (the user's and the agent's) would
        // go nowhere instead of to the app they were using.
        if !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }) {
            UIActivation.yieldToPreviousApp()
        }
    }

    /// Polls permissions only while the window can actually be seen.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        let visible = window.isVisible && window.occlusionState.contains(.visible)
        permissionMonitor.setActive(visible)
        if visible {
            audioDevices.startObserving()
            loginItem.refresh()
        } else {
            audioDevices.stopObserving()
            MicrophoneCheck.shared.cancel()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        loginItem.refresh()
    }
}

// MARK: - Root Settings View

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var audioDevices: AudioInputDeviceCatalog
    @ObservedObject var shortcuts: ShortcutCenter
    @ObservedObject var loginItem: LoginItemController
    @ObservedObject var navigation: SettingsNavigationModel
    @ObservedObject var aiCenter: AIProviderCenterState
    /// nil in a copy that can't check for updates (not started from an app bundle).
    let updates: UpdateModel?
    @ObservedObject var saveStatus: SettingsSaveStatus
    @ObservedObject var screenRelaunchState: ScreenPermissionRelaunchState
    @ObservedObject var standby: StandbyUIState
    @ObservedObject private var voiceModel = VoiceModelStore.shared
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var containerWidth: CGFloat = SettingsWindowController.defaultContentSize.width
    var onSelectSection: ((SettingsSection) -> Void)? = nil
    /// Opens System Settings + floating Permission Card for Screen Recording or Accessibility.
    var onOpenPermissionCard: ((PermissionKind) -> Void)? = nil
    /// Relaunches Hyperglide for Screen Recording, returning an error message if relaunch failed.
    var onRelaunchForScreenPermission: (() -> String?)? = nil
    /// Opens the shared local Skills library window.
    var onOpenSkills: (() -> Void)? = nil
    /// Agents connected over MCP. Without it there is no such section.
    var agents: MCPAgents? = nil
    /// Opens the Licenses window.
    var onLicenses: () -> Void = {}
    /// Closes the window (Done button, Esc).
    var onDone: () -> Void = {}

    @MainActor
    init(
        settings: AppSettings,
        permissions: UIPermissionMonitor,
        claude: UIClaudeStatusModel,
        audioDevices: AudioInputDeviceCatalog,
        shortcuts: ShortcutCenter,
        loginItem: LoginItemController,
        navigation: SettingsNavigationModel,
        aiCenter: AIProviderCenterState? = nil,
        updates: UpdateModel? = nil,
        saveStatus: SettingsSaveStatus? = nil,
        screenRelaunchState: ScreenPermissionRelaunchState? = nil,
        standby: StandbyUIState? = nil,
        onSelectSection: ((SettingsSection) -> Void)? = nil,
        onOpenPermissionCard: ((PermissionKind) -> Void)? = nil,
        onRelaunchForScreenPermission: (() -> String?)? = nil,
        onOpenSkills: (() -> Void)? = nil,
        agents: MCPAgents? = nil,
        onLicenses: @escaping () -> Void = {},
        onDone: @escaping () -> Void = {}
    ) {
        self.settings = settings
        self.permissions = permissions
        self.claude = claude
        self.audioDevices = audioDevices
        self.shortcuts = shortcuts
        self.loginItem = loginItem
        self.navigation = navigation
        self.aiCenter = aiCenter ?? AIProviderCenterState(
            liveSettings: settings,
            keys: .shared,
            claude: claude
        )
        self.updates = updates
        self.saveStatus = saveStatus ?? .clean
        self.screenRelaunchState = screenRelaunchState ?? ScreenPermissionRelaunchState()
        self.standby = standby ?? StandbyUIState()
        self.onSelectSection = onSelectSection
        self.onOpenPermissionCard = onOpenPermissionCard
        self.onRelaunchForScreenPermission = onRelaunchForScreenPermission
        self.onOpenSkills = onOpenSkills
        self.agents = agents
        self.onLicenses = onLicenses
        self.onDone = onDone
    }

    /// Below this width the sidebar narrows and rows stack their text.
    static let compactWidth: CGFloat = 760
    private var isCompactWidth: Bool { containerWidth < Self.compactWidth }
    private var sidebarSaveMode: SettingsSidebarSaveMode {
        guard navigation.selectedSection == .ai, aiCenter.inspectedProviderID != nil else {
            return .autosave
        }
        return aiCenter.hasUnsavedChanges ? .unsavedChanges : .manualSave
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebarView(
                navigation: navigation,
                settings: settings,
                permissions: permissions,
                shortcuts: shortcuts,
                saveStatus: saveStatus,
                compact: isCompactWidth,
                saveMode: sidebarSaveMode,
                onSelectSection: switchSection,
                onLicenses: onLicenses,
                onDone: onDone
            )
            detailPane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsTheme.canvas)
        .frame(minWidth: SettingsWindowController.minimumContentSize.width,
               minHeight: SettingsWindowController.minimumContentSize.height)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
            if abs(containerWidth - width) > 1 {
                containerWidth = width
            }
        }
        .followsLook()
    }

    private func switchSection(_ section: SettingsSection) {
        if let onSelectSection {
            onSelectSection(section)
        } else {
            if section != navigation.selectedSection {
                aiCenter.cancelOwnedModelSelection()
            }
            navigation.select(section, canceling: shortcuts)
        }
    }

    private var detailPane: some View {
        VStack(spacing: 0) {
            // The look starts with its live preview; the sidebar names the section.
            if navigation.selectedSection != .appearance {
                SettingsDetailHeader(
                    section: navigation.selectedSection,
                    badgeText: headerBadge?.text,
                    badgeTone: headerBadge?.tone ?? .neutral,
                    compact: isCompactWidth
                )
            }
            sectionContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .tint(Color.uiAccent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch navigation.selectedSection {
        case .appearance:
            SettingsAppearanceView(settings: settings, compact: isCompactWidth)
        case .ai:
            SettingsAISectionView(
                settings: settings,
                claude: claude,
                keys: aiCenter.keys,
                providerState: aiCenter.providerState,
                aiCenter: aiCenter
            )
        case .voice:
            SettingsVoiceSectionView(
                settings: settings,
                audioDevices: audioDevices,
                voiceModel: voiceModel,
                standby: standby
            )
        case .shortcuts:
            SettingsShortcutsSectionView(
                settings: settings,
                shortcuts: shortcuts
            )
        case .commands:
            SettingsCommandsSectionView(settings: settings, compact: isCompactWidth, onOpenSkills: onOpenSkills)
        case .astraClips:
            SettingsAstraClipsSectionView(
                settings: settings,
                shortcuts: shortcuts,
                aiCenter: aiCenter,
                onOpenShortcuts: { switchSection(.shortcuts) },
                onOpenCodex: {
                    switchSection(.ai)
                    aiCenter.requestNavigation(to: .provider(ModelChoice.codexPresetID))
                }
            )
        case .behavior:
            SettingsBehaviorSectionView(settings: settings, loginItem: loginItem, updates: updates, onOpenAppearance: { switchSection(.appearance) })
        case .permissions:
            SettingsPermissionsSectionView(
                permissions: permissions,
                screenRelaunchState: screenRelaunchState,
                onOpenPermissionCard: onOpenPermissionCard,
                onRelaunchForScreenPermission: onRelaunchForScreenPermission
            )
        case .agents:
            if let agents { MCPConnectionsView(connections: agents.connections, t3: agents.t3) }
        }
    }

    /// Only sections with a live status get a badge; model and keys already show in the rows below.
    private var headerBadge: (text: String, tone: SettingsBadgeTone)? {
        switch navigation.selectedSection {
        case .astraClips:
            let summary = SettingsAstraClipSummary.evaluate(settings: settings, shortcuts: shortcuts)
            let tone: SettingsBadgeTone = switch summary.tone {
            case .ready: .positive
            case .needsSwitchToAstra: .accent
            case .blocked: .warning
            case .off: .neutral
            }
            return (summary.badgeText, tone)
        case .permissions:
            let all = PermissionKind.allCases
            let grantedCount = all.filter { permissions.state($0) == .granted }.count
            let missingRequired = all.contains { $0.isRequired && permissions.state($0) != .granted }
            return (L10n.format("permissions.header.badge", String(grantedCount), String(all.count)), missingRequired ? .warning : .positive)
        case .appearance, .ai, .voice, .shortcuts, .commands, .behavior, .agents:
            return nil
        }
    }
}

/// Path, version and sign-in state of the local Claude Code CLI at the path edited, with a Re-check button. A result
/// for another path isn't shown: a path just typed reads "Not checked" until Re-check.
struct UIClaudeStatusRows: View {
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        LabeledContent(l10n.tr("settings.claude.status")) {
            HStack(spacing: 8) {
                if claude.isChecking {
                    ProgressView().controlSize(.small)
                        .accessibilityHidden(true)
                }
                Text(summary).foregroundStyle(claude.isReady ? .primary : .secondary)
                Button(l10n.tr("settings.claude.recheck")) { claude.recheckAsked() }
                    .disabled(claude.isChecking)
                    .accessibilityHint(claude.needsAskedCheck ? l10n.tr("settings.claude.path_needs_check") : "")
            }
        }
        if claude.needsAskedCheck {
            Text(l10n.tr("settings.claude.path_needs_check"))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let status = claude.currentStatus {
            LabeledContent(l10n.tr("settings.claude.path")) {
                Text(status.cliPath ?? l10n.tr("settings.claude.not_found"))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let version = UIClaudeStatusModel.displayVersion(status) {
                LabeledContent(l10n.tr("settings.claude.version"), value: version)
            }
            if let detail = status.detail, !detail.isEmpty, !claude.isReady {
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summary: String {
        guard let status = claude.currentStatus else {
            return claude.isChecking ? l10n.tr("settings.claude.checking") : l10n.tr("settings.claude.not_checked")
        }
        guard status.isInstalled else { return l10n.tr("settings.claude.not_installed") }
        guard status.loggedIn else { return l10n.tr("settings.claude.not_signed_in") }
        return UIClaudeStatusModel.signInSummary(status)
    }
}
