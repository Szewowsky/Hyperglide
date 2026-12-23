import AppKit
import Combine
import SwiftUI
import GlideCore

/// First-run window: the AI model (Claude Code or an API provider) plus the permissions Glide needs, with live state.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    /// Called after the user presses Start or Continue anyway (the window is already closed).
    var onFinish: (() -> Void)?

    private let settings: AppSettings
    private let draftSettings: AppSettings
    private let keys: APIKeyStore
    private let codexStatusProvider: () -> CodexAccountStatus?
    private let window: UIEditableWindow
    private let permissionMonitor: UIPermissionMonitor
    private let claudeStatus: UIClaudeStatusModel
    private let flow: OnboardingFlowState
    private let pager: OnboardingPager
    /// Where a running height change ends; the same height again never restarts it.
    private var heightTarget: CGFloat?
    private var heightRun = 0
    private var localizationCancellable: AnyCancellable?
    private var screenCancellable: AnyCancellable?

    /// `claudeCheck` checks Claude Code at the saved path (`""` = found automatically) and wins over `claudeStatus`,
    /// which doesn't look at the path (test doubles).
    init(settings: AppSettings, claudeStatus: @escaping () async -> ClaudeStatus = { ClaudeStatus() },
         claudeCheck: ((String) async -> ClaudeStatus)? = nil,
         permissions: PermissionsProviding, hotKeyName: String,
         keys: APIKeyStore? = nil,
         codexStatusProvider: @escaping () -> CodexAccountStatus? = { CodexAccountTracker.shared.snapshot.status },
         codexAccount: @escaping @MainActor () -> CodexAccountMark = { CodexAccountMark.current() },
         makeProviderState: (@MainActor () -> UIProviderSetupState)? = nil) {
        self.settings = settings
        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        self.draftSettings = draft
        let resolvedKeys = keys ?? .shared
        self.keys = resolvedKeys
        self.codexStatusProvider = codexStatusProvider
        let monitor = UIPermissionMonitor(permissions: permissions)
        permissionMonitor = monitor
        let claude = claudeCheck.map { UIClaudeStatusModel(check: $0) } ?? UIClaudeStatusModel(fetch: claudeStatus)
        self.claudeStatus = claude
        let providerState = (makeProviderState?()) ?? UIProviderSetupState()
        let flow = OnboardingFlowState(
            settings: settings,
            draftSettings: draft,
            keys: resolvedKeys,
            permissions: monitor,
            claude: claude,
            providerState: providerState,
            codexStatusProvider: codexStatusProvider,
            codexAccount: codexAccount)
        self.flow = flow
        flow.windowWillOpen()
        let pager = OnboardingPager(page: Self.firstPage(settings))
        self.pager = pager
        window = UIEditableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        super.init()

        flow.onFinish = { [weak self] in self?.finish() }
        // A confirmed "discard and close" (or a close with nothing unsaved) closes the window; windowWillClose cleans up.
        flow.onCloseWindow = { [weak self] in self?.window.close() }
        window.title = L10n.tr("onboarding.window_title")
        localizationCancellable = AppLocalization.shared.$revision.sink { [weak self] _ in
            self?.window.title = L10n.tr("onboarding.window_title")
        }
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.delegate = self
        let host = NSHostingView(rootView: OnboardingView(
            flow: flow,
            settings: settings,
            draftSettings: draft,
            keys: resolvedKeys,
            permissions: monitor,
            claude: claude,
            providerState: providerState,
            hotKeyName: hotKeyName,
            pager: pager))
        // The window follows the page's height (step 1 grows with an API provider's rows) instead.
        host.sizingOptions = []
        window.contentView = host
        pager.onHeightChange = { [weak self] in self?.fitHeight() }
        screenCancellable = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.fitHeight() } }
        pager.willLeave = { [weak self] in _ = self?.window.makeFirstResponder(nil) }
    }

    /// The look comes first only until setup was finished once; coming back is about the setup itself.
    private static func firstPage(_ settings: AppSettings) -> OnboardingPage {
        settings.hasCompletedOnboarding ? .setup : .climate
    }

    var windowForTesting: NSWindow { window }
    var draftSettingsForTesting: AppSettings { draftSettings }
    var flowForTesting: OnboardingFlowState { flow }
    var pagerForTesting: OnboardingPager { pager }
    func refreshPermissionsForTesting() { permissionMonitor.refresh() }

    /// The window for a page of `height`: the top edge stays, unless the screen ends below.
    static func frame(_ frame: NSRect, fitting height: CGFloat, in visible: NSRect?) -> NSRect {
        var fitted = frame
        fitted.size.height = min(ceil(height), visible?.height ?? .greatestFiniteMagnitude)
        fitted.origin.y = frame.maxY - fitted.height
        if let visible, fitted.minY < visible.minY { fitted.origin.y = visible.minY }
        return fitted
    }

    /// Where the window belongs for the current page. A page taller than the screen scrolls from now on.
    private func fittedFrame() -> NSRect? {
        guard let page = pager.heights[pager.page] else { return nil }
        let height = page + OnboardingFooterBar.height
        let target = Self.frame(window.frame, fitting: height, in: (window.screen ?? NSScreen.main)?.visibleFrame)
        let overflows = ceil(height) > target.height
        if pager.overflows != overflows { pager.overflows = overflows }
        return target
    }

    /// Follows the current page's height, with the pages' own duration and curve, from wherever the window is now.
    private func fitHeight() {
        guard let target = fittedFrame(), abs((heightTarget ?? window.frame.height) - target.height) > 0.5 else { return }
        guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            // Never from inside the layout that measured the page.
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.fitHeightNow() } }
            return
        }
        heightTarget = target.height
        heightRun += 1
        let run = heightRun
        NSAnimationContext.runAnimationGroup { context in
            let curve = OnboardingMotion.curve
            context.duration = OnboardingMotion.duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: Float(curve.0), Float(curve.1), Float(curve.2), Float(curve.3))
            window.animator().setFrame(target, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.heightRun == run else { return }
                self.heightTarget = nil
                self.fitHeight()
            }
        }
    }

    private func fitHeightNow() {
        guard let target = fittedFrame(), abs(target.height - window.frame.height) > 0.5 else { return }
        window.setFrame(target, display: true)
    }

    var isOpen: Bool { window.isVisible || window.isMiniaturized }

    func show() {
        NSApp.activate()
        if !window.isVisible {
            flow.windowWillOpen()
            pager.go(to: Self.firstPage(settings))
            window.contentView?.layoutSubtreeIfNeeded()
            fitHeightNow()
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        permissionMonitor.setActive(true)
        if settings.usesClaudeCode, !claudeStatus.isChecking { claudeStatus.recheck() }
    }

    /// Debug (`--panel-snapshot`): renders the window's content to a PNG.
    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    private func finish() {
        // Refused (a task, a pause or a clip): not completed, the window stays with the reason.
        if settings.aiActivationState == .unconfigured, !settings.skipAI() {
            flow.saveError = settings.activationBusyProblem() ?? L10n.tr("local_cmd.busy_task")
            return
        }
        settings.hasCompletedOnboarding = true
        window.close()
        onFinish?()
    }

    /// Closes the window from code (and from Esc, through `OnboardingFlowState.requestClose`). With unsaved AI
    /// changes nothing closes yet: `flow.pendingDiscardAction` becomes `.closeWindow` and waits for the user.
    @discardableResult
    func requestClose() -> Bool {
        flow.requestClose()
    }

    // MARK: - NSWindowDelegate

    /// The close button and ⌘W: asks first when the AI draft has unsaved changes (`flow.pendingDiscardAction`).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        flow.shouldCloseWindow()
    }

    /// Every close, also one that keeps the controller (and the window) in memory: the draft, the typed key and the
    /// results of tests and lists are dropped, nothing is saved, so showing the window again starts from Settings.
    func windowWillClose(_ notification: Notification) {
        permissionMonitor.setActive(false)
        flow.cleanupOnWindowClose()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        permissionMonitor.setActive(window.isVisible && window.occlusionState.contains(.visible))
    }

    /// Another display may be shorter than the page, or tall enough again.
    func windowDidChangeScreen(_ notification: Notification) { fitHeight() }

    /// Coming back from Terminal (after `claude auth login`) re-checks automatically.
    func windowDidBecomeKey(_ notification: Notification) {
        if settings.usesClaudeCode, !claudeStatus.isReady && !claudeStatus.isChecking { claudeStatus.recheck() }
    }
}

// MARK: - Flow State

/// What waits for the user's answer while the onboarding AI draft has unsaved changes.
///
/// Hooks for the view (not drawn here): show a confirmation while `OnboardingFlowState.pendingDiscardAction` is
/// not nil; "Discard" calls `confirmDiscard()`, "Keep editing" (and dismissing it) calls `cancelDiscard()`, which
/// keeps the draft as it is. Esc calls `requestClose()`. The picker, Skip, Continue anyway and the Codex row's
/// "Use the OpenAI API" already go through `selectProvider`, `skipAI` and `continueAnyway`, which ask first.
/// "Use model" is offered while `offersUseModel` is true.
enum OnboardingDiscardAction: Equatable {
    /// The close button, ⌘W, Esc or `OnboardingWindowController.requestClose()`.
    case closeWindow
    /// Another service in the picker ("" = the placeholder).
    case selectProvider(String)
    case skipAI
    case continueAnyway
}

@MainActor
final class OnboardingFlowState: ObservableObject {
    let settings: AppSettings
    let draftSettings: AppSettings
    let keys: APIKeyStore
    let permissions: UIPermissionMonitor
    let claude: UIClaudeStatusModel
    let providerState: UIProviderSetupState
    private let codexStatusProvider: () -> CodexAccountStatus?
    /// Codex's account now (`CodexAccountMark`), taken with `baseline` for a Codex draft.
    private let codexAccount: @MainActor () -> CodexAccountMark
    var onFinish: (() -> Void)?
    /// Closes the window (set by the controller); a flow without a window only cleans up.
    var onCloseWindow: (() -> Void)?

    @Published var selectedProviderTag: String
    @Published var editingAIAfterReturn = false
    @Published var codexStatus: CodexAccountStatus?
    @Published var saveError: String?
    /// Set instead of closing, switching the service or skipping while there are unsaved AI changes.
    @Published var pendingDiscardAction: OnboardingDiscardAction?

    private var lastSyncedActivationState: AIActivationState
    private var lastSyncedModel: String
    private var draftBaseURLSubscription: AnyCancellable?
    /// The selected service as saved when the draft started from it (no secret): what tells the user's edits from
    /// changes another window saved meanwhile. Taken again whenever the draft is put back to the saved values.
    private var baseline: ProviderConfigSnapshot?
    /// The Codex account `baseline` was taken under (nil: another service): another account since, even one signed in
    /// with ChatGPT too, is a change made elsewhere, like another saved model or address.
    private var baselineCodexAccount: CodexAccountMark?
    private var settingsSubscription: AnyCancellable?
    private var localizationSubscription: AnyCancellable?

    init(settings: AppSettings, draftSettings: AppSettings, keys: APIKeyStore,
         permissions: UIPermissionMonitor, claude: UIClaudeStatusModel,
         providerState: UIProviderSetupState,
         codexStatusProvider: @escaping () -> CodexAccountStatus?,
         codexAccount: @escaping @MainActor () -> CodexAccountMark = { CodexAccountMark.current() }) {
        self.settings = settings
        self.draftSettings = draftSettings
        self.keys = keys
        self.permissions = permissions
        self.claude = claude
        self.providerState = providerState
        self.codexStatusProvider = codexStatusProvider
        self.codexAccount = codexAccount
        self.selectedProviderTag = settings.isAIActivated ? settings.providerID : ""
        self.codexStatus = codexStatusProvider()
        self.lastSyncedActivationState = settings.aiActivationState
        self.lastSyncedModel = settings.model
        self.baseline = settings.isAIActivated ? ProviderConfigSnapshot(settings, providerID: settings.providerID) : nil
        self.baselineCodexAccount = settings.isAIActivated && settings.apiPreset?.backend == .codex ? codexAccount() : nil
        self.draftBaseURLSubscription = draftSettings.$providerBaseURLs
            .dropFirst()
            .sink { [weak self] newBaseURLs in
                self?.syncProviderBaseURLDraft(from: newBaseURLs)
            }
        // The same draft rules as Settings: the test and the list follow the draft and the key store.
        providerState.observeDraft(draftSettings)
        providerState.observeKeyStore(keys)
        // Another interface language: a stop message in the previous one goes (Start says it again, in the new one);
        // the choice and the draft stay as they are.
        localizationSubscription = AppLocalization.shared.$revision.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.saveError = nil }
        }
        // Setup doesn't edit the path: Claude Code is checked, and used, at the saved one.
        claude.currentPath = { [weak settings] in settings?.claudePath ?? "" }
        claude.mayCheckWithoutAsking = { _ in true }
        // `@Published` publishes before storing: read the saved values on the next turn of the main queue.
        settingsSubscription = Publishers.MergeMany(
            settings.$model.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$providerBaseURLs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$providerImageModes.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$providerModels.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$codexEfforts.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$effort.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            settings.$claudePath.dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            MainActor.assumeIsolated {
                self?.claude.pathDidChange() // Another path saved elsewhere.
                self?.followSettingsIfClean()
            }
        }
    }

    var missingRequiredPermissions: Bool {
        PermissionKind.allCases.contains { $0.isRequired && permissions.state($0) != .granted }
    }

    /// The window was opened for a missing permission. It stays about that when the permission is granted: Start must not
    /// ask for a ready AI then.
    private var cameForPermissions = false

    var isPermissionsOnlyReturn: Bool {
        settings.onboardingReturnsForPermissionsOnly(missingRequiredPermissions: missingRequiredPermissions || cameForPermissions)
    }

    func windowWillOpen() { cameForPermissions = missingRequiredPermissions }

    var codexDisplay: CodexAccountDisplay {
        codexStatus.map(CodexAccountDisplay.status) ?? .notChecked
    }

    var claudeState: PermissionState {
        guard !claude.isChecking, let status = claude.status(for: settings.claudePath) else { return .notDetermined }
        return status.isInstalled && status.loggedIn ? .granted : .denied
    }

    /// Claude Code is selected and a finished check of the saved path, the one Start uses, found it ready.
    var isClaudeReadyForStart: Bool {
        selectedProviderTag == AppSettings.claudeProviderID && claude.isReady(for: settings.claudePath)
    }

    var aiReady: Bool {
        guard !selectedProviderTag.isEmpty else { return false }
        if selectedProviderTag == AppSettings.claudeProviderID { return isClaudeReadyForStart }
        // Not when the draft holds another service, or none: never Claude Code's readiness instead.
        guard let preset = draftSettings.apiPreset, preset.id == selectedProviderTag else { return false }
        guard draftMatchesEditor(preset) else { return false }
        // With the key the draft will have: a key typed here counts before it is saved, at Start.
        guard providerState.draftSetupProblem(for: preset, settings: draftSettings, keys: keys) == nil else { return false }
        // A local server's or OpenCode's model from its current list; the active connection left as it is needs none.
        guard providerState.localActivationIssue(for: preset, settings: draftSettings, saved: settings) == nil else {
            return false
        }
        if preset.backend == .codex { return codexDisplay.isReady }
        return true
    }

    /// Step 1: skipped is separate from AI readiness; only an activated/ready AI provider satisfies AI readiness.
    var aiState: PermissionState {
        if settings.isAISkipped && selectedProviderTag.isEmpty { return .notDetermined }
        if isPermissionsOnlyReturn && !editingAIAfterReturn && settings.canCompleteOnboarding {
            return settings.isAISkipped ? .notDetermined : (aiReady ? .granted : .notDetermined)
        }
        if selectedProviderTag.isEmpty { return .notDetermined }
        if selectedProviderTag != AppSettings.claudeProviderID {
            return aiReady ? .granted : .denied
        }
        return claudeState
    }

    var canContinueAnyway: Bool {
        !missingRequiredPermissions
    }

    /// When skipped (or returning only for revoked permissions), Start requires only the required macOS permissions;
    /// otherwise AI readiness plus required macOS permissions.
    var canStart: Bool {
        let permissionsGranted = !missingRequiredPermissions
        if settings.isAISkipped && selectedProviderTag.isEmpty { return permissionsGranted }
        if isPermissionsOnlyReturn && !editingAIAfterReturn && settings.canCompleteOnboarding { return permissionsGranted }
        return aiReady && permissionsGranted
    }

    func onAppear() {
        codexStatus = codexStatusProvider()
        if settings.aiActivationState != lastSyncedActivationState || settings.model != lastSyncedModel {
            syncFromSettings()
        } else {
            resetProviderState()
        }
    }

    /// Codex's notice (or a return to setup): the status is read again, and a draft without edits follows another
    /// account. An edited one stays as it is; Start then stops on `hasConflictingSavedChange`.
    func refreshCodexStatus() {
        codexStatus = codexStatusProvider()
        if hasConflictingSavedChange { followSettingsIfClean() }
    }

    func syncFromSettings() {
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        // AI activated or skipped in another window: an edited draft is kept as it is (Start then stops on the
        // conflict, `hasConflictingSavedChange`); only a draft without edits takes the saved values and selection.
        guard pendingDiscardAction == nil, !hasUnsavedChanges else { return }
        if settings.isAIActivated {
            if selectedProviderTag != settings.providerID {
                selectedProviderTag = settings.providerID
            }
        } else if settings.isAISkipped {
            selectedProviderTag = ""
        }
        restoreDraftFromSettings()
        resetProviderState()
    }

    private func syncProviderBaseURLDraft(from newBaseURLs: [String: String]) {
        let presetID = providerState.presetID
        guard !presetID.isEmpty else { return }
        let stored = newBaseURLs[presetID] ?? ""
        if providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) != stored {
            providerState.baseURLDraft = stored
        }
    }

    func resetProviderState() {
        if selectedProviderTag != AppSettings.claudeProviderID,
           !selectedProviderTag.isEmpty,
           let preset = ModelPreset.preset(id: selectedProviderTag) ?? draftSettings.apiPreset,
           providerState.presetID != preset.id {
            providerState.reset(for: preset, settings: draftSettings)
        }
    }

    // MARK: Unsaved changes

    /// Whether the draft holds something the user typed or picked for the selected API service and hasn't saved:
    /// a key change, a model id being typed, another model, address, image input or reasoning level. Compared with
    /// what the draft started from (`baseline`), so neither picking a service nor a change saved in another window
    /// is an edit.
    var hasUnsavedChanges: Bool {
        guard let preset = selectedAPIPreset else { return false }
        if providerState.presetID == preset.id {
            if providerState.hasPendingKeyChange { return true }
            if !providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        }
        return draftDiffersFromBaseline(for: preset)
    }

    /// Whether "Use model" has something to do: the selected API service is ready (with the key typed here) and is
    /// not the active one yet, or the draft changes it, its key included, also for the same model.
    var offersUseModel: Bool {
        guard aiReady, let preset = selectedAPIPreset, draftSettings.apiPreset?.id == preset.id else { return false }
        if !settings.isAIActivated || settings.providerID != preset.id { return true }
        if providerState.presetID == preset.id, providerState.hasPendingKeyChange { return true }
        return draftDiffersFromBaseline(for: preset)
    }

    /// Whether the selected API service was saved elsewhere (Settings, the bar, another window) after the draft
    /// started from it. Read from the saved settings themselves, so it holds before their change reaches the main
    /// queue.
    var hasConflictingSavedChange: Bool {
        guard let preset = selectedAPIPreset, let baseline else { return false }
        if ProviderConfigSnapshot(settings, providerID: preset.id) != baseline { return true }
        // Another Codex account (another window, a terminal), also when it too reports ChatGPT.
        guard preset.backend == .codex, let before = baselineCodexAccount else { return false }
        return !before.continues(to: codexAccount())
    }

    /// Whether the draft is what the editor shows: about the selected service, and, where the address can be
    /// entered, with the address in the field. The view saves a typed address into the draft only on its next
    /// change, so until then the draft still holds the previous one (its list, its key): nothing is ready or saved.
    private func draftMatchesEditor(_ preset: ModelPreset) -> Bool {
        guard preset.id == selectedProviderTag else { return false }
        guard preset.allowsCustomBaseURL else { return true }
        return providerState.presetID == preset.id
            && providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                == (draftSettings.providerBaseURLs[preset.id] ?? "")
    }

    private var selectedAPIPreset: ModelPreset? {
        guard !selectedProviderTag.isEmpty, selectedProviderTag != AppSettings.claudeProviderID else { return nil }
        return ModelPreset.preset(id: selectedProviderTag)
    }

    private func draftDiffersFromBaseline(for preset: ModelPreset) -> Bool {
        guard let base = baseline ?? ProviderConfigSnapshot(settings, providerID: preset.id),
              let draft = ProviderConfigSnapshot(draftSettings, providerID: preset.id) else { return false }
        if draft != base { return true }
        return providerState.presetID == preset.id
            && providerState.baseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) != base.baseURL
    }

    // MARK: Discarding

    /// Esc and closing from code: closes at once when nothing is unsaved, otherwise asks (`.closeWindow`).
    @discardableResult
    func requestClose() -> Bool {
        guard shouldCloseWindow() else { return false }
        if let onCloseWindow {
            onCloseWindow()
        } else {
            cleanupOnWindowClose()
        }
        return true
    }

    /// For `windowShouldClose`: false, with the question pending, while there are unsaved changes.
    func shouldCloseWindow() -> Bool {
        guard hasUnsavedChanges else { return true }
        pendingDiscardAction = .closeWindow
        return false
    }

    /// The user chose to discard: the draft goes back to what is saved (nothing is written, no CLI is started),
    /// then the action they asked for runs.
    func confirmDiscard() {
        guard let action = pendingDiscardAction else { return }
        pendingDiscardAction = nil
        switch action {
        case .closeWindow:
            cleanupOnWindowClose()
            onCloseWindow?()
        case .selectProvider(let tag):
            discardDraft()
            applySelectProvider(tag)
        case .skipAI:
            // Busy meanwhile: the draft stays.
            if refuseWhileActivationBusy() { return }
            discardDraft()
            applySkipAI()
        case .continueAnyway:
            if refuseWhileActivationBusy() { return }
            discardDraft()
            applyContinueAnyway()
        }
    }

    /// Back to editing: the draft, the typed key and the results stay as they are.
    func cancelDiscard() {
        pendingDiscardAction = nil
    }

    /// The window closed (confirmed, with nothing unsaved, after Start, or from code): the draft, the typed key,
    /// the list, the test and any error are dropped, and the selection is the saved one again, so opening the
    /// window again restores nothing that was abandoned. Writes nothing.
    func cleanupOnWindowClose() {
        pendingDiscardAction = nil
        claude.reset() // The window may stay in memory.
        editingAIAfterReturn = false
        selectedProviderTag = settings.isAIActivated ? settings.providerID : ""
        discardDraft()
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        resetProviderState()
    }

    /// Stops the service's tests and lists, forgets the typed key, model id and staged key decision, and puts the
    /// draft and its results back to what is saved, with the selected service selected in it.
    private func discardDraft() {
        saveError = nil
        providerState.cancelPendingOperations()
        claude.cancelCheck()
        restoreDraftFromSettings()
        if let preset = ModelPreset.preset(id: providerState.presetID) {
            // Also the list, the test and the address field, so the same service picked again starts clean.
            providerState.reset(for: preset, settings: draftSettings)
        }
    }

    /// The draft instance is shared with the view, so it is put back in place: exactly the saved values (the
    /// remembered models and reasoning levels too), with the selected service selected, and the baseline taken
    /// again. A draft that isn't in memory only gets the service selected.
    private func restoreDraftFromSettings() {
        let tag = selectedProviderTag.isEmpty ? nil : selectedProviderTag
        if !draftSettings.restoreInMemoryDraft(from: settings, selectingProvider: tag), let tag {
            draftSettings.selectProvider(tag)
        }
        baseline = tag.flatMap { ProviderConfigSnapshot(settings, providerID: $0) }
        baselineCodexAccount = tag.flatMap { ModelPreset.preset(id: $0) }?.backend == .codex ? codexAccount() : nil
    }

    /// Another window (or Start, or Skip) changed what is saved. A draft without unsaved changes follows, keeping
    /// the selected service, so what is shown is what Start would save. An edited draft stays as it is; Start then
    /// stops with `provider.detail.changed_elsewhere` before writing anything (`hasConflictingSavedChange`).
    private func followSettingsIfClean() {
        guard pendingDiscardAction == nil, !hasUnsavedChanges else { return }
        restoreDraftFromSettings()
    }

    // MARK: Actions

    /// Another service in the picker. With unsaved changes for the current one it asks first (`.selectProvider`).
    func selectProvider(_ tag: String) {
        if tag != selectedProviderTag, hasUnsavedChanges {
            pendingDiscardAction = .selectProvider(tag)
            return
        }
        applySelectProvider(tag)
    }

    private func applySelectProvider(_ tag: String) {
        // The service already selected, picked again: its draft, edited or not, stays as it is.
        guard tag != selectedProviderTag else {
            saveError = nil
            if tag == AppSettings.claudeProviderID, !claude.isChecking { claude.recheck() }
            return
        }
        selectedProviderTag = tag
        saveError = nil
        claude.cancelCheck() // A check for the previous choice never answers into this one.
        if tag.isEmpty {
            return
        }
        // Picking a service starts its draft from what is saved (no edit, no remembered model recorded).
        if tag == AppSettings.claudeProviderID {
            providerState.cancelPendingOperations()
            restoreDraftFromSettings()
            claude.recheck() // Afresh: an older result never activates.
        } else {
            restoreDraftFromSettings()
            resetProviderState()
        }
    }

    /// Skip for now. With unsaved changes it asks first (`.skipAI`).
    func skipAI() {
        if refuseWhileActivationBusy() { return }
        if hasUnsavedChanges {
            pendingDiscardAction = .skipAI
            return
        }
        applySkipAI()
    }

    private func applySkipAI() {
        guard !refuseWhileActivationBusy(), settings.skipAI() else { return }
        selectedProviderTag = ""
        editingAIAfterReturn = false
        saveError = nil
        providerState.cancelPendingOperations()
        claude.cancelCheck()
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
    }

    func beginEditingAIAfterReturn() {
        editingAIAfterReturn = true
    }

    func chooseClaudeAfterSkip() {
        selectProvider(AppSettings.claudeProviderID)
    }

    @discardableResult
    func commitDraftAndActivateAI() -> Bool {
        if selectedProviderTag == AppSettings.claudeProviderID {
            guard !settings.isConnectionInUse(settings.providerID) else {
                saveError = L10n.tr("provider.key.in_use")
                return false
            }
            if refuseWhileActivationBusy() { return false }
            // Here too, not only through Start and the button.
            guard isClaudeReadyForStart else {
                saveError = claudeBlocker
                return false
            }
            let claudeModel = draftSettings.apiPreset == nil
                ? draftSettings.model
                : (settings.providerModels[AppSettings.claudeProviderID] ?? "sonnet")
            guard settings.activateAI(model: claudeModel) else {
                saveError = settings.activationBusyProblem() ?? L10n.tr("local_cmd.busy_task")
                return false
            }
            lastSyncedActivationState = settings.aiActivationState
            lastSyncedModel = settings.model
            restoreDraftFromSettings()
            saveError = nil
            return true
        }
        if let preset = draftSettings.apiPreset {
            guard !settings.isConnectionInUse(settings.providerID),
                  !settings.isConnectionInUse(preset.id) else {
                saveError = L10n.tr("provider.key.in_use")
                return false
            }
            if refuseWhileActivationBusy() { return false }
            // A model id typed but not taken with "Use": the one before it would be activated in its place.
            guard providerState.presetID != preset.id
                    || providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                saveError = L10n.tr("onboarding.ai.model_not_used")
                return false
            }
            // Before anything is written: an address typed but not in the draft yet, or another service, would
            // save the previous configuration under what the screen shows.
            guard draftMatchesEditor(preset) else {
                saveError = L10n.tr("provider.key.changed_meanwhile")
                return false
            }
            // Codex's account as it is now, not as last drawn: a sign-out or another account since (the browser, a
            // terminal) drops the earlier account's list and test, and only a ChatGPT session read now is used.
            if preset.backend == .codex {
                providerState.revalidateAccount()
                codexStatus = codexStatusProvider()
                guard codexDisplay.isReady else {
                    saveError = codexDisplay.title
                    return false
                }
            }
            // Saved elsewhere since the draft started (another address, model or option): stop before the key or
            // anything else is written, so a key typed for one address is never saved next to another. A draft
            // without edits takes the saved values now: what is shown is what a retry would save.
            if hasConflictingSavedChange {
                followSettingsIfClean()
                saveError = L10n.tr("provider.detail.changed_elsewhere")
                return false
            }
            guard let base = ProviderConfigSnapshot(settings, providerID: preset.id),
                  let draft = ProviderConfigSnapshot(draftSettings, providerID: preset.id) else { return false }
            // Checked again right before writing: the draft, the Keychain and the task may have changed since Start
            // was enabled. Nothing is activated unless every step below succeeds.
            if let issue = providerState.commitIssue(for: preset, settings: draftSettings,
                                                     savedAddress: settings.keyAddress(for: preset), savedModel: nil,
                                                     keys: keys, activating: true, saved: settings,
                                                     isInUse: settings.isConnectionInUse) {
                saveError = issue.message
                return false
            }
            if let problem = providerState.draftSetupProblem(for: preset, settings: draftSettings, keys: keys) {
                saveError = problem
                return false
            }
            // Again right before the first write, the key.
            if refuseWhileActivationBusy() { return false }
            // The key and its address first, in one Keychain call: a refusal leaves the old pair and every setting.
            if let change = providerState.commitKeyDecision(for: preset, settings: draftSettings, keys: keys), change != .done {
                saveError = ProviderDraftIssue.keyChangeFailed(change).message
                return false
            }
            // Only the fields that differ (no conflict, so the saved values are the baseline); the active model last.
            if draft.baseURL != base.baseURL {
                guard settings.setBaseURL(draft.baseURL, for: preset) else {
                    saveError = L10n.tr("provider.key.in_use")
                    return false
                }
            }
            if draft.imageMode != base.imageMode {
                settings.setImageMode(draftSettings.imageMode(for: preset), for: preset)
            }
            let fullModelID = ModelChoice.apiID(preset: preset, model: draft.model)
            if preset.backend == .codex, !draft.effort.isEmpty, settings.reasoningEffort(for: fullModelID) != draft.effort {
                settings.setReasoningEffort(draft.effort, for: fullModelID)
            }
            guard settings.activateAI(model: fullModelID) else {
                saveError = settings.activationBusyProblem() ?? L10n.tr("local_cmd.busy_task")
                return false
            }
            lastSyncedActivationState = settings.aiActivationState
            lastSyncedModel = settings.model
            // What is saved now is the draft's new starting point.
            restoreDraftFromSettings()
            saveError = nil
            return true
        }
        return false
    }

    /// Why Claude Code can't be used yet at the saved path: checking, not checked, not installed or not signed in.
    private var claudeBlocker: String {
        if claude.isChecking { return L10n.tr("settings.claude.checking") }
        guard let status = claude.status(for: settings.claudePath) else { return L10n.tr("settings.claude.not_checked") }
        return L10n.tr(status.isInstalled ? "app.hint.claude_signed_out" : "app.hint.claude_missing")
    }

    /// Continue anyway (skips AI and closes). With unsaved changes it asks first (`.continueAnyway`).
    func continueAnyway() {
        guard canContinueAnyway else { return }
        if refuseWhileActivationBusy() { return }
        if hasUnsavedChanges {
            pendingDiscardAction = .continueAnyway
            return
        }
        applyContinueAnyway()
    }

    private func applyContinueAnyway() {
        guard canContinueAnyway, !refuseWhileActivationBusy(), settings.skipAI() else { return }
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        onFinish?()
    }

    func start() {
        guard canStart else { return }
        if !selectedProviderTag.isEmpty && aiReady && !(isPermissionsOnlyReturn && !editingAIAfterReturn) {
            guard commitDraftAndActivateAI() else { return }
        }
        // Finishing without a choice skips AI (`OnboardingWindowController.finish`): not while the activation is busy.
        if settings.aiActivationState == .unconfigured, refuseWhileActivationBusy() { return }
        onFinish?()
    }

    /// `AppSettings.activationBusyProblem`: true, with the reason shown and the draft and the choice kept, while a
    /// task, a pause or a clip runs. Otherwise an earlier refusal of this kind doesn't stay on screen.
    private func refuseWhileActivationBusy() -> Bool {
        if let busy = settings.activationBusyProblem() {
            saveError = busy
            return true
        }
        if saveError == L10n.tr("local_cmd.busy_task") { saveError = nil }
        return false
    }
}

// MARK: - View

private struct OnboardingView: View {
    @ObservedObject var flow: OnboardingFlowState
    let settings: AppSettings
    let draftSettings: AppSettings
    let keys: APIKeyStore
    let permissions: UIPermissionMonitor
    let claude: UIClaudeStatusModel
    let providerState: UIProviderSetupState
    let hotKeyName: String
    @ObservedObject var pager: OnboardingPager
    @State private var isDiscardDialogPresented = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                OnboardingPageSlot(page: .climate, pager: pager) {
                    OnboardingClimatePage(settings: settings, isCurrent: pager.page == .climate)
                }
                OnboardingPageSlot(page: .presence, pager: pager) {
                    OnboardingPresencePage(settings: settings)
                }
                OnboardingPageSlot(page: .setup, pager: pager) {
                    setup
                }
            }
            .frame(maxHeight: .infinity)
            .clipped()
            OnboardingFooter(pager: pager) {
                OnboardingSetupActions(flow: flow, settings: settings, draftSettings: draftSettings, keys: keys, permissions: permissions,
                                       claude: claude, providerState: providerState, pager: pager)
            }
        }
        .frame(width: 560)
        .frame(maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
        .background(SettingsTheme.canvas.ignoresSafeArea())
        .background {
            Button(action: handleEscape) {
                EmptyView()
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .focusable(false)
            .accessibilityHidden(true)
            .keyboardShortcut(.cancelAction)
        }
        .background(OnboardingDraftSync(flow: flow, settings: settings, draftSettings: draftSettings))
        .environmentObject(pager)
        .followsLook()
        .onAppear {
            flow.onAppear()
            isDiscardDialogPresented = flow.pendingDiscardAction != nil
        }
        .onChange(of: flow.pendingDiscardAction) { _, action in
            isDiscardDialogPresented = action != nil
        }
        .onChange(of: isDiscardDialogPresented) { _, presented in
            guard !presented, let dismissedAction = flow.pendingDiscardAction else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if !isDiscardDialogPresented, flow.pendingDiscardAction == dismissedAction {
                        flow.cancelDiscard()
                    }
                }
            }
        }
        .onExitCommand { handleEscape() }
        .confirmationDialog(
            l10n.tr("provider.discard.title"),
            isPresented: $isDiscardDialogPresented,
            titleVisibility: .visible
        ) {
            Button(l10n.tr("provider.discard.confirm"), role: .destructive) {
                flow.confirmDiscard()
            }
            Button(l10n.tr("provider.discard.keep_editing"), role: .cancel) {
                flow.cancelDiscard()
            }
        } message: {
            Text(l10n.tr("provider.discard.message"))
        }
        .onReceive(NotificationCenter.default.publisher(for: CodexAccountTracker.didChange).receive(on: DispatchQueue.main)) { _ in
            flow.refreshCodexStatus()
        }
    }

    private func handleEscape() {
        if flow.pendingDiscardAction != nil {
            flow.cancelDiscard()
        } else {
            _ = flow.requestClose()
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            OnboardingWelcome(settings: settings).padding(.bottom, 8)
            OnboardingAIStep(flow: flow, settings: settings, draftSettings: draftSettings, keys: keys, permissions: permissions,
                             claude: claude, providerState: providerState)
                .background(SettingsCardBackground())
            VStack(alignment: .leading, spacing: 0) {
                OnboardingPermissionStep(number: 2, kinds: [.screenRecording], title: l10n.tr("onboarding.step2.title"),
                                         detail: l10n.tr("onboarding.step2.detail"), permissions: permissions)
                Divider().overlay(SettingsTheme.hairline).padding(.leading, 48).padding(.trailing, 14)
                OnboardingPermissionStep(number: 3, kinds: [.accessibility], title: l10n.tr("onboarding.step3.title"),
                                         detail: PermissionKind.accessibility.purpose, permissions: permissions)
                Divider().overlay(SettingsTheme.hairline).padding(.leading, 48).padding(.trailing, 14)
                OnboardingPermissionStep(number: 4, kinds: [.microphone, .speechRecognition], title: l10n.tr("onboarding.step4.title"),
                                         detail: l10n.tr("onboarding.step4.detail"), optional: true, permissions: permissions)
            }
            .background(SettingsCardBackground())
            Text(l10n.format("onboarding.footer.shortcut", hotKeyName))
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        }
    }
}

/// Keeps the draft in step with the choices, without redrawing the pages for every change of the settings.
private struct OnboardingDraftSync: View {
    let flow: OnboardingFlowState
    @ObservedObject var settings: AppSettings
    @ObservedObject var draftSettings: AppSettings

    var body: some View {
        Color.clear
            .onChange(of: draftSettings.providerID) { _, _ in flow.resetProviderState() }
            .onChange(of: settings.aiActivationState) { _, _ in flow.syncFromSettings() }
    }
}

/// The step on the left, the ways on the right. On the setup page `finish` takes the place of Skip and Next.
struct OnboardingFooter<Finish: View>: View {
    @ObservedObject var pager: OnboardingPager
    @ViewBuilder let finish: Finish
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(l10n.format("onboarding.look.step", String(pager.page.rawValue + 1), String(OnboardingPage.allCases.count)))
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(SettingsTheme.inkSecondary)
                .contentTransition(.opacity)
            Spacer(minLength: 0)
            if pager.page != .climate {
                Button(l10n.tr("onboarding.look.back")) { pager.back() }
                    .buttonStyle(.borderless)
                    .transition(.opacity)
            }
            if pager.page == .setup {
                finish.transition(.opacity)
            } else {
                Button(l10n.tr("onboarding.look.skip")) { pager.skip() }
                    .buttonStyle(.borderless)
                    .transition(.opacity)
                Button { pager.next() } label: {
                    Text(l10n.tr("onboarding.look.next")).frame(minWidth: 64)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.uiAccent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: pager.page)
        .padding(.horizontal, 28)
        .frame(height: OnboardingFooterBar.height)
        .overlay(alignment: .top) { Rectangle().fill(SettingsTheme.hairline).frame(height: 1) }
    }
}

enum OnboardingFooterBar {
    static let height: CGFloat = 66
}

/// Continue anyway and Start, with their rules.
private struct OnboardingSetupActions: View {
    @ObservedObject var flow: OnboardingFlowState
    @ObservedObject var settings: AppSettings
    @ObservedObject var draftSettings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var providerState: UIProviderSetupState
    let pager: OnboardingPager
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let _ = OnboardingRedraws.count()
        if !settings.isAISkipped && !flow.isPermissionsOnlyReturn {
            Button(l10n.tr("onboarding.footer.continue_anyway")) {
                if pager.acceptsFinish(NSApp.currentEvent) { flow.continueAnyway() }
            }
            .buttonStyle(.borderless)
            .disabled(!flow.canContinueAnyway)
        }
        Button(action: {
            if pager.acceptsFinish(NSApp.currentEvent) { flow.start() }
        }) {
            Text(l10n.tr("onboarding.footer.start")).frame(minWidth: 64)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.uiAccent)
        .controlSize(.large)
        .disabled(!flow.canStart)
    }
}

/// How many times the parts of the setup page were evaluated, for tests.
enum OnboardingRedraws {
    nonisolated(unsafe) static var total = 0
    static func count() { total += 1 }
}

private struct OnboardingWelcome: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            OrbView(style: settings.appearance, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.tr("onboarding.window_title"))
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(SettingsTheme.ink)
                    .modifier(OnboardingSpokenTitle(page: .setup))
                Text(l10n.tr("onboarding.header_subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 2)
    }
}

/// Step 1: the AI provider, with its draft.
private struct OnboardingAIStep: View {
    @ObservedObject var flow: OnboardingFlowState
    @ObservedObject var settings: AppSettings
    @ObservedObject var draftSettings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var providerState: UIProviderSetupState
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let _ = OnboardingRedraws.count()
        OnboardingStep(number: 1, title: step1Title,
                       state: flow.aiState, isBusy: flow.selectedProviderTag == AppSettings.claudeProviderID && claude.isChecking) {
            aiStepContent
        }
    }

    private var step1Title: String {
        if flow.isPermissionsOnlyReturn && !flow.editingAIAfterReturn {
            if settings.isAISkipped { return l10n.tr("onboarding.step1.skipped_title") }
            return l10n.format("onboarding.step1.title", settings.apiPreset?.localizedTitle ?? "Claude Code")
        }
        if settings.isAISkipped && flow.selectedProviderTag.isEmpty {
            return l10n.tr("onboarding.step1.skipped_title")
        }
        if flow.selectedProviderTag.isEmpty {
            return l10n.tr("onboarding.step1.unselected_title")
        }
        let title = flow.selectedProviderTag == AppSettings.claudeProviderID
            ? "Claude Code"
            : (ModelPreset.preset(id: flow.selectedProviderTag)?.localizedTitle ?? "Claude Code")
        return l10n.format("onboarding.step1.title", title)
    }

    @ViewBuilder
    private var aiStepContent: some View {
        if flow.isPermissionsOnlyReturn && !flow.editingAIAfterReturn {
            VStack(alignment: .leading, spacing: 8) {
                let summary = settings.isAISkipped
                    ? l10n.tr("onboarding.ai.permissions_return_skipped")
                    : ModelChoice.displayName(for: settings.model)
                Text(l10n.format("onboarding.ai.permissions_return_detail", summary))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(l10n.tr("onboarding.ai.change")) {
                    flow.beginEditingAIAfterReturn()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityHint(l10n.tr("bar.hint.choose_ai.a11y_hint"))
            }
        } else if settings.isAISkipped && flow.selectedProviderTag.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(l10n.tr("onboarding.ai.skipped_detail"))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(l10n.tr("onboarding.ai.change")) {
                    flow.chooseClaudeAfterSkip()
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.uiAccent)
                .controlSize(.small)
                .accessibilityLabel(l10n.tr("onboarding.ai.change"))
                .accessibilityHint(l10n.tr("bar.hint.choose_ai.a11y_hint"))
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if flow.selectedProviderTag.isEmpty {
                    Text(l10n.tr("onboarding.ai.choose_prompt"))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Picker(l10n.tr("settings.ai.model"), selection: Binding(
                        get: { flow.selectedProviderTag },
                        set: { flow.selectProvider($0) }
                    )) {
                        Text(l10n.tr("onboarding.ai.choose_placeholder")).tag("")
                        Divider()
                        Text(l10n.tr("settings.ai.claude_subscription")).tag(AppSettings.claudeProviderID)
                        Divider()
                        ForEach(ModelPreset.all) { Text($0.localizedTitle).tag($0.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel(l10n.tr("voice.model.a11y"))

                    Button(l10n.tr("onboarding.ai.skip")) {
                        flow.skipAI()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .accessibilityLabel(l10n.tr("onboarding.ai.skip"))
                }

                if flow.selectedProviderTag == AppSettings.claudeProviderID {
                    claudeDetail
                    if flow.isClaudeReadyForStart && !settings.isAIActivated {
                        Button(l10n.tr("onboarding.ai.use_model")) {
                            _ = flow.commitDraftAndActivateAI()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color.uiAccent)
                        .controlSize(.small)
                    }
                } else if !flow.selectedProviderTag.isEmpty, let preset = draftSettings.apiPreset {
                    VStack(alignment: .leading, spacing: 8) {
                        UIProviderSetup(preset: preset, settings: draftSettings, keys: keys,
                                        state: providerState, compact: true,
                                        onUseOpenAIAPI: { flow.selectProvider(ModelPreset.openai.id) })
                        Text(draftSettings.privacyNote(for: preset))
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                        if flow.offersUseModel {
                            Button(l10n.tr("onboarding.ai.use_model")) {
                                _ = flow.commitDraftAndActivateAI()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.uiAccent)
                            .controlSize(.small)
                        }
                    }
                }

                if let saveError = flow.saveError {
                    Text(saveError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(saveError)
                }
            }
        }
    }

    @ViewBuilder
    private var claudeDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let status = claude.currentStatus, !status.isInstalled {
                Text(l10n.tr("onboarding.claude.install"))
                UICommandSnippet(command: "curl -fsSL https://claude.ai/install.sh | bash")
            } else if claude.isReady, let status = claude.currentStatus {
                Text(UIClaudeStatusModel.displayVersion(status).map { l10n.format("onboarding.claude.ready_version", $0) } ?? l10n.tr("onboarding.claude.ready"))
            } else {
                Text(l10n.tr("onboarding.claude.signin_hint"))
            }
            HStack(spacing: 10) {
                if !claude.isReady {
                    UICommandSnippet(command: "claude")
                }
                Button(l10n.tr("onboarding.recheck")) { claude.recheckAsked() }
                    .disabled(claude.isChecking)
            }
            if let detail = claude.currentStatus?.detail, !detail.isEmpty, !claude.isReady {
                Text(detail).font(.system(size: 11)).foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A macOS permission. Only its own row is drawn again when it is granted.
private struct OnboardingPermissionStep: View {
    let number: Int
    let kinds: [PermissionKind]
    let title: String
    let detail: String
    var optional = false
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let _ = OnboardingRedraws.count()
        let state = PermissionState.uiCombined(kinds.map(permissions.state))
        let requesting = kinds.contains { permissions.requesting.contains($0) }
        OnboardingStep(number: number, title: title, optional: optional, state: state, isBusy: requesting) {
            VStack(alignment: .leading, spacing: 8) {
                Text(detail)
                if state != .granted {
                    HStack(spacing: 10) {
                        Button(l10n.tr("onboarding.grant")) { permissions.requestInOrder(kinds) }
                            .disabled(requesting)
                        Button(l10n.tr("onboarding.open_settings")) {
                            let missing = kinds.first { permissions.state($0) != .granted } ?? kinds[0]
                            permissions.openSystemSettings(missing)
                        }
                        .buttonStyle(.link)
                    }
                    .transition(.opacity)
                }
            }
        }
    }
}

/// One numbered checklist row with a live status icon.
private struct OnboardingStep<Detail: View>: View {
    let number: Int
    let title: String
    var optional = false
    let state: PermissionState
    let isBusy: Bool
    @ViewBuilder let detail: () -> Detail
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if isBusy {
                    ProgressView().controlSize(.small)
                } else if state == .granted {
                    UIStateIcon(state: .granted)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
                } else {
                    Text("\(number)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .overlay(Circle().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1))
                }
            }
            .frame(width: 22, height: 20)
            .animation(reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.36, dampingFraction: 0.56), value: state)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    if optional {
                        Text(l10n.tr("onboarding.optional")).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                detail()
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.format("onboarding.step.a11y", String(number), title, l10n.tr(state == .granted ? "onboarding.step.done" : "onboarding.step.not_done")))
    }
}
