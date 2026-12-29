import AppKit
import Combine
import SwiftUI
import GlideCore

/// Seven-step first-run window: climate, presence, AI, screen, clicking, microphone, and trial.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    /// Called after the user completes the wizard on the final step (the window is already closed).
    var onFinish: (() -> Void)?
    /// Called after the user chooses "Skip setup" at the top right (the window is already closed).
    var onSkipSetup: (() -> Void)?

    private let settings: AppSettings
    private let draftSettings: AppSettings
    private let keys: APIKeyStore
    private let codexStatusProvider: () -> CodexAccountStatus?
    private let window: OnboardingWindow
    private let permissionMonitor: UIPermissionMonitor
    private let permissionSteps = OnboardingPermissionStepsState()
    private let permissionCard: PermissionCardController
    private let screenRelaunchState: ScreenPermissionRelaunchState?
    private var permissionCardObserverID: UUID?
    private let onRelaunchApp: (@MainActor () throws -> Void)?
    private let claudeStatus: UIClaudeStatusModel
    private let voiceModel: VoiceModelStore
    private let voiceState: OnboardingVoiceState
    private let trialState: OnboardingTrialState
    private let trialGate: TrialShortcutGate?
    private let flow: OnboardingFlowState
    private let pager: OnboardingPager
    private let yieldToPreviousApp: @MainActor () -> Void
    private var closingOnFinish = false
    private var bypassCloseConfirmation = false
    /// Where a running height change ends; the same height again never restarts it.
    private var heightTarget: CGFloat?
    private var heightRun = 0
    private var localizationCancellable: AnyCancellable?
    private var screenCancellable: AnyCancellable?
    private var permissionCancellable: AnyCancellable?
    private var appVisibilityCancellables = Set<AnyCancellable>()
    private var spaceObserver: NSObjectProtocol?
    private let workspaceNotificationCenter: NotificationCenter
    private let isWindowNotOccluded: @MainActor (NSWindow) -> Bool
    private var appIsHiding = false
    private var windowIsMiniaturizing = false
    private let occlusionReportDelay: Duration
    /// macOS says a moment after a window came to the front whether it can be seen. While this waits, the window counts as
    /// seen. Not for longer: one that came up behind another window gets no report at all.
    private var occlusionReport: Task<Void, Never>?

    /// `claudeCheck` checks Claude Code at the saved path (`""` = found automatically) and wins over `claudeStatus`,
    /// which doesn't look at the path (test doubles).
    init(settings: AppSettings,
         initialPage: OnboardingPage? = nil,
         claudeStatus: @escaping () async -> ClaudeStatus = { ClaudeStatus() },
         claudeCheck: ((String) async -> ClaudeStatus)? = nil,
         permissions: PermissionsProviding,
         hotKeyName: String,
         keys: APIKeyStore? = nil,
         codexStatusProvider: @escaping () -> CodexAccountStatus? = { CodexAccountTracker.shared.snapshot.status },
         codexAccount: @escaping @MainActor () -> CodexAccountMark = { CodexAccountMark.current() },
         makeProviderState: (@MainActor () -> UIProviderSetupState)? = nil,
         saveStatus: SettingsSaveStatus? = nil,
         permissionCard: PermissionCardController? = nil,
         screenRelaunchState: ScreenPermissionRelaunchState? = nil,
         onRelaunchApp: (@MainActor () throws -> Void)? = nil,
         permissionCardOffscreen: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
         voiceModel: VoiceModelStore? = nil,
         trialVoiceSession: TrialVoiceSession? = nil,
         trialGate: TrialShortcutGate? = nil,
         onWillBeginTrialVoice: (@MainActor () -> Bool)? = nil,
         isWindowNotOccluded: @escaping @MainActor (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) },
         occlusionReportDelay: Duration = .seconds(1),
         workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         yieldToPreviousApp: @escaping @MainActor () -> Void = { UIActivation.yieldToPreviousApp() }) {
        self.settings = settings
        self.isWindowNotOccluded = isWindowNotOccluded
        self.occlusionReportDelay = occlusionReportDelay
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.yieldToPreviousApp = yieldToPreviousApp
        self.onRelaunchApp = onRelaunchApp
        let draft = AppSettings.makeInMemoryDraft(copying: settings)
        self.draftSettings = draft
        let resolvedKeys = keys ?? .shared
        self.keys = resolvedKeys
        self.codexStatusProvider = codexStatusProvider
        let monitor = UIPermissionMonitor(permissions: permissions)
        permissionMonitor = monitor
        self.permissionCard = permissionCard ?? PermissionCardController(permissions: permissions, offscreen: permissionCardOffscreen)
        self.screenRelaunchState = screenRelaunchState
        let resolvedVoiceModel = voiceModel ?? .shared
        self.voiceModel = resolvedVoiceModel
        self.trialGate = trialGate
        let voiceState = OnboardingVoiceState(
            settings: settings,
            permissions: monitor,
            permissionsProvider: permissions,
            voiceModel: resolvedVoiceModel
        )
        self.voiceState = voiceState
        let trialState = OnboardingTrialState(
            settings: settings,
            permissions: monitor,
            voiceModel: resolvedVoiceModel,
            voiceSession: trialVoiceSession
        )
        trialState.onWillBeginVoiceCapture = onWillBeginTrialVoice
        self.trialState = trialState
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
        permissionSteps.syncOnOpen(permissions: monitor, settings: settings)
        let startPage = initialPage ?? Self.defaultInitialPage(for: settings)
        let pager = OnboardingPager(page: startPage)
        self.pager = pager
        window = OnboardingWindow(
            pager: pager,
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true)
        super.init()

        permissionCardObserverID = self.permissionCard.addCloseObserver { [weak self] kind, context, granted in
            guard let self, context == .onboarding else { return }
            self.permissionMonitor.refresh()
            let liveGranted = self.permissionMonitor.accessStatus(kind).isGranted || granted
            if kind == .screenRecording && liveGranted {
                self.screenRelaunchState?.sync(granted: true)
            }
            self.permissionSteps.noteCardClosed(for: kind, granted: liveGranted, settings: self.settings)
        }
        permissionCancellable = monitor.$accessStatuses
            .dropFirst()
            .sink { [weak self] statuses in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if statuses[.screenRecording]?.isGranted == true {
                        self.screenRelaunchState?.sync(granted: true)
                    }
                    self.permissionSteps.syncPermissionChange(statuses: statuses, settings: self.settings)
                    self.permissionCard.refreshNow()
                }
            }
        flow.onFinish = { [weak self] in self?.finish() }
        flow.onSkipSetup = { [weak self] in self?.completeSkipSetup() }
        flow.onAdvanceFromAI = { [weak self] in self?.pager.next() }
        // A confirmed "discard and close" (or a close with no unsaved API key) closes the window; windowWillClose cleans up.
        flow.onCloseWindow = { [weak self] in self?.closeWithoutPrompt() }
        window.title = L10n.tr("onboarding.setup.window_title")
        localizationCancellable = AppLocalization.shared.$revision.sink { [weak self] _ in
            self?.window.title = L10n.tr("onboarding.setup.window_title")
        }
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.delegate = self
        window.onEscape = { [weak self] in self?.handleWindowEscape() }
        window.onVisibilityChange = { [weak self] orderedFront in
            guard let self else { return }
            if orderedFront { self.expectOcclusionReport() } else { self.endOcclusionWait() }
            self.syncTrialGate(for: self.pager.page)
        }
        let host = NSHostingView(rootView: OnboardingView(
            flow: flow,
            settings: settings,
            draftSettings: draft,
            keys: resolvedKeys,
            permissions: monitor,
            permissionSteps: permissionSteps,
            claude: claude,
            providerState: providerState,
            voiceState: voiceState,
            trialState: trialState,
            voiceModel: resolvedVoiceModel,
            hotKeyName: hotKeyName,
            pager: pager,
            saveStatus: saveStatus ?? .clean,
            onOpenPermissionSettings: { [weak self] kind in self?.openPermissionSettings(kind) },
            onRelaunchForScreenPermission: { [weak self] in self?.relaunchForScreenPermission() }))
        // The window follows each step's height instead.
        host.sizingOptions = []
        window.contentView = host
        pager.onHeightChange = { [weak self] in self?.fitHeight() }
        pager.onPageChange = { [weak self] page in
            guard let self else { return }
            self.settings.recordOnboardingStep(page)
            if self.permissionCard.isOpen && self.permissionCard.model.context == .onboarding {
                let matchesScreen = page == .screen && self.permissionCard.model.kind == .screenRecording
                let matchesClicking = page == .clicking && self.permissionCard.model.kind == .accessibility
                if !matchesScreen && !matchesClicking {
                    self.permissionCard.close()
                }
            }
            if page != .microphone {
                self.voiceState.leaveStep()
            }
            self.syncTrialGate(for: page)
            if page == .ai, self.flow.selectedProviderTag == AppSettings.claudeProviderID,
               !self.claudeStatus.isChecking, self.claudeStatus.currentStatus == nil {
                self.claudeStatus.recheck()
            }
        }
        screenCancellable = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.fitHeight() } }
        NotificationCenter.default.publisher(for: NSApplication.willHideNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appIsHiding = true
                    self.closeTrialGateAndCancel()
                }
            }
            .store(in: &appVisibilityCancellables)
        NotificationCenter.default.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appIsHiding = true
                    self.closeTrialGateAndCancel()
                }
            }
            .store(in: &appVisibilityCancellables)
        NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appIsHiding = false
                    if self.window.isVisible { self.expectOcclusionReport() }
                    self.syncTrialGate(for: self.pager.page)
                }
            }
            .store(in: &appVisibilityCancellables)
        spaceObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncTrialGate(for: self.pager.page)
            }
        }
        pager.willLeave = { [weak self] in _ = self?.window.makeFirstResponder(nil) }
    }

    deinit {
        occlusionReport?.cancel()
        if let spaceObserver {
            workspaceNotificationCenter.removeObserver(spaceObserver)
        }
        if let id = permissionCardObserverID {
            let card = permissionCard
            Task { @MainActor in card.removeCloseObserver(id) }
        }
        let gate = trialGate
        let trial = trialState
        MainActor.assumeIsolated {
            trial.resetForDeactivation()
            gate?.trialDidClose()
        }
    }

    private static func defaultInitialPage(for settings: AppSettings) -> OnboardingPage {
        OnboardingLaunchPolicy.menuAction(for: settings).targetStep
    }

    var windowForTesting: NSWindow { window }
    var draftSettingsForTesting: AppSettings { draftSettings }
    var flowForTesting: OnboardingFlowState { flow }
    var pagerForTesting: OnboardingPager { pager }
    var permissionCardForTesting: PermissionCardController { permissionCard }
    var permissionStepsForTesting: OnboardingPermissionStepsState { permissionSteps }
    var voiceStateForTesting: OnboardingVoiceState { voiceState }
    var trialStateForTesting: OnboardingTrialState { trialState }
    func refreshPermissionsForTesting() {
        permissionMonitor.refresh()
        if permissionCard.isOpen {
            permissionCard.refreshNow()
        }
    }
    func syncTrialGateForTesting() { syncTrialGate(for: pager.page, forceOpen: true) }

    var isWindowKey: Bool { window.isKeyWindow }
    /// True only when the wizard window is visible to the user (not hidden, miniaturized, ordered out, or occluded).
    var isWindowReallyVisible: Bool {
        guard window.isVisible, !window.isMiniaturized, !windowIsMiniaturizing, !NSApp.isHidden, !appIsHiding else {
            return false
        }
        if isWindowNotOccluded(window) { return true }
        return occlusionReport != nil
    }

    private func endOcclusionWait() {
        occlusionReport?.cancel()
        occlusionReport = nil
    }

    private func expectOcclusionReport() {
        endOcclusionWait()
        guard !isWindowNotOccluded(window) else { return }
        occlusionReport = Task { [weak self, occlusionReportDelay] in
            try? await Task.sleep(for: occlusionReportDelay, tolerance: .zero)
            guard !Task.isCancelled, let self else { return }
            self.occlusionReport = nil
            self.syncTrialGate(for: self.pager.page)
        }
    }

    var isTrialOpen: Bool { isWindowReallyVisible && pager.page == .trial }
    var isTrialVoiceActive: Bool { trialState.isVoiceActive }
    /// Single-bit stream of whether the Step 7 trial microphone is live, for `ActiveMicrophoneIndicator`.
    var trialMicrophoneListeningPublisher: AnyPublisher<Bool, Never> {
        trialState.voiceSession.$phase
            .map { $0 == .recording }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Cancels an active trial voice session when Esc arrives while another app owns keyboard focus.
    @discardableResult
    func cancelTrialVoiceIfActive() -> Bool {
        guard pager.page == .trial && trialState.isVoiceActive else { return false }
        trialState.cancelVoiceFromEscape()
        return true
    }

    /// Single Esc handler for `OnboardingWindow`: stops trial microphone first, then closes the floating
    /// Permission Card if open for onboarding, and only on the next Esc closes the wizard window.
    /// One Esc performs exactly one action.
    func handleWindowEscape() {
        if flow.pendingDiscardAction != nil {
            flow.cancelDiscard()
        } else if trialState.isVoiceActive {
            trialState.cancelVoiceFromEscape()
        } else if permissionCard.isOpen && permissionCard.model.context == .onboarding {
            permissionCard.close()
        } else {
            _ = flow.requestClose()
        }
    }

    private func closeTrialGateAndCancel() {
        trialGate?.trialDidClose()
        trialState.resetForDeactivation()
    }

    private func syncTrialGate(for page: OnboardingPage, forceOpen: Bool = false) {
        if page == .trial && (forceOpen || isWindowReallyVisible) {
            trialState.prepareInstalledLocalModelIfNeeded()
            trialState.requestFieldFocus()
            if forceOpen {
                trialGate?.isTrialWindowVisible = nil
            } else {
                trialGate?.isTrialWindowVisible = { [weak self] in self?.isWindowReallyVisible ?? false }
            }
            trialGate?.onTrialPress = { [weak self] in
                guard let self, forceOpen || self.isWindowReallyVisible else { return }
                self.trialState.pressVoice(trigger: .shortcut)
            }
            trialGate?.onTrialRelease = { [weak self] in self?.trialState.releaseVoice() }
            trialGate?.onTrialCancel = { [weak self] in self?.trialState.cancelVoiceFromEscape() }
            trialGate?.trialDidOpen()
        } else {
            closeTrialGateAndCancel()
        }
    }

    /// Opens System Settings for any permission: Screen Recording and Accessibility also show the floating
    /// Permission Card (except when Accessibility is already `.grantedUnknownScope` on macOS 27.3+);
    /// Microphone and Speech Recognition open System Settings directly without the card.
    /// Stops any active trial microphone and closes the Step 7 shortcut gate first.
    func openPermissionSettings(_ kind: PermissionKind) {
        closeTrialGateAndCancel()
        if kind == .microphone || kind == .speechRecognition {
            permissionMonitor.openSystemSettings(kind)
            return
        }
        voiceState.leaveStep()
        settings.recordOnboardingStep(kind == .screenRecording ? .screen : .clicking)
        if kind == .accessibility && permissionMonitor.accessStatus(.accessibility) == .grantedUnknownScope {
            permissionMonitor.openSystemSettings(.accessibility)
            return
        }
        if kind == .screenRecording {
            screenRelaunchState?.markSettingsOpened(currentlyGranted: permissionMonitor.accessStatus(.screenRecording).isGranted)
        }
        permissionSteps.noteCardOpened(for: kind, settings: settings)
        permissionMonitor.openSystemSettings(kind)
        permissionCard.show(kind: kind, context: .onboarding)
    }

    /// Records the relaunch attempt (step `.screen` is already saved), closes any active microphone/trial gate,
    /// and relaunches Hyperglide via `AppRelauncher` so macOS refreshes `CGPreflightScreenCaptureAccess`.
    /// On launch failure, stays open and shows an error.
    func relaunchForScreenPermission() {
        permissionSteps.screenRelaunchError = nil
        closeTrialGateAndCancel()
        voiceState.leaveStep()
        settings.recordOnboardingStep(.screen)
        let shouldMarkRelaunchAttempt = !settings.isOnboardingFinished
        if shouldMarkRelaunchAttempt {
            settings.setOnboardingScreenRelaunchAttempted(true)
        }
        if permissionCard.isOpen && permissionCard.model.context == .onboarding {
            permissionCard.close()
        }
        do {
            if let onRelaunchApp {
                try onRelaunchApp()
            } else {
                try permissionMonitor.relaunchApp()
            }
        } catch {
            if shouldMarkRelaunchAttempt {
                settings.setOnboardingScreenRelaunchAttempted(false)
            }
            guard error as? PermissionRelaunchError != .keptByUser else { return }
            permissionSteps.screenRelaunchError = (error as? LocalizedError)?.errorDescription ?? L10n.tr("permission.relaunch.failed")
        }
    }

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
        let height = page + pager.extraHeight + OnboardingFooterBar.height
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

    func show(startingAt page: OnboardingPage? = nil) {
        appIsHiding = false
        windowIsMiniaturizing = false
        NSApp.activate()
        if !window.isVisible {
            flow.windowWillOpen()
            permissionMonitor.refresh()
            permissionSteps.syncOnOpen(permissions: permissionMonitor, settings: settings)
            voiceState.windowWillOpen()
            trialState.resetForWindowOpen()
            let target = page ?? Self.defaultInitialPage(for: settings)
            pager.go(to: target)
            settings.recordOnboardingStep(target)
            window.contentView?.layoutSubtreeIfNeeded()
            fitHeightNow()
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        expectOcclusionReport()
        permissionMonitor.setActive(true)
        syncTrialGate(for: pager.page)
        if pager.page == .ai, flow.selectedProviderTag == AppSettings.claudeProviderID, !claudeStatus.isChecking {
            claudeStatus.recheck()
        }
    }

    /// Debug (`--panel-snapshot`): renders the window's content to a PNG.
    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    private func closeWithoutPrompt() {
        bypassCloseConfirmation = true
        window.close()
        bypassCloseConfirmation = false
    }

    private func finish() {
        // Refused (a task, a pause or a clip) when AI is unconfigured and skipping it is blocked.
        if settings.aiActivationState == .unconfigured, !settings.skipAI() {
            flow.saveError = settings.activationBusyProblem() ?? L10n.tr("local_cmd.busy_task")
            return
        }
        trialGate?.trialDidClose()
        trialState.resetForDeactivation()
        voiceState.leaveStep()
        settings.markOnboardingCompleted()
        closingOnFinish = true
        closeWithoutPrompt()
        closingOnFinish = false
        onFinish?()
    }

    private func completeSkipSetup() {
        trialGate?.trialDidClose()
        trialState.resetForDeactivation()
        voiceState.leaveStep()
        settings.markOnboardingSkipped()
        closeWithoutPrompt()
        onSkipSetup?()
    }

    /// Closes the window from code (and from Esc, through `OnboardingFlowState.requestClose`). With an unsaved typed
    /// API key nothing closes yet: `flow.pendingDiscardAction` becomes `.closeWindow` and waits for the user.
    @discardableResult
    func requestClose() -> Bool {
        flow.requestClose()
    }

    // MARK: - NSWindowDelegate

    /// The close button and ⌘W: asks first only when an API key was typed and not saved.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if bypassCloseConfirmation { return true }
        return flow.shouldCloseWindow()
    }

    /// Every close, also one that keeps the controller (and the window) in memory: any unsaved typed API key and
    /// transient results are dropped, nothing is written, and the saved step/draft stay intact.
    func windowWillClose(_ notification: Notification) {
        endOcclusionWait()
        if permissionCard.isOpen && permissionCard.model.context == .onboarding {
            permissionCard.close()
        }
        permissionMonitor.setActive(false)
        trialGate?.trialDidClose()
        trialState.resetForDeactivation()
        voiceState.cleanupOnWindowClose()
        flow.cleanupOnWindowClose()
        if !closingOnFinish,
           !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }) {
            yieldToPreviousApp()
        }
    }

    func windowWillMiniaturize(_ notification: Notification) {
        windowIsMiniaturizing = true
        endOcclusionWait()
        closeTrialGateAndCancel()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        windowIsMiniaturizing = true
        endOcclusionWait()
        closeTrialGateAndCancel()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        windowIsMiniaturizing = false
        if window.isVisible { expectOcclusionReport() }
        syncTrialGate(for: pager.page)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        endOcclusionWait()
        permissionMonitor.setActive(window.isVisible && isWindowNotOccluded(window))
        syncTrialGate(for: pager.page)
    }

    /// Another display may be shorter than the page, or tall enough again.
    func windowDidChangeScreen(_ notification: Notification) { fitHeight() }

    /// Coming back from Terminal (after `claude auth login`) re-checks automatically when Claude is selected on step 3.
    func windowDidBecomeKey(_ notification: Notification) {
        if window.isVisible { expectOcclusionReport() }
        syncTrialGate(for: pager.page)
        if pager.page == .ai, flow.selectedProviderTag == AppSettings.claudeProviderID,
           !claudeStatus.isReady && !claudeStatus.isChecking {
            claudeStatus.recheck()
        }
        if pager.page == .screen || pager.page == .clicking {
            permissionMonitor.refresh()
            permissionCard.refreshNow()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        trialState.cancelKeyboardVoiceIfActive()
    }
}

// MARK: - Flow State

/// What waits for the user's answer while an API key was typed and not saved yet.
enum OnboardingDiscardAction: Equatable {
    /// The close button, ⌘W, Esc or `OnboardingWindowController.requestClose()`.
    case closeWindow
    /// Top-right "Skip setup" ("Pomiń konfigurację").
    case skipSetup
    /// Another service in step 3 ("" = nothing selected).
    case selectProvider(String)
    /// Bottom "Skip for now" on step 3 (advances one step; preserves active AI if already active).
    case skipAIStep
    /// Legacy helper: explicit skip AI without advancing.
    case skipAI
    /// Legacy helper: continue anyway.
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
    var onSkipSetup: (() -> Void)?
    var onAdvanceFromAI: (() -> Void)?
    /// Closes the window (set by the controller); a flow without a window only cleans up.
    var onCloseWindow: (() -> Void)?

    @Published var selectedProviderTag: String
    @Published var editingAIAfterReturn = false
    @Published var codexStatus: CodexAccountStatus?
    @Published var saveError: String?
    /// Set instead of closing, switching the service or skipping while an API key is typed and unsaved.
    @Published var pendingDiscardAction: OnboardingDiscardAction?

    private var lastSyncedActivationState: AIActivationState
    private var lastSyncedModel: String
    private var draftBaseURLSubscription: AnyCancellable?
    /// The selected service as saved when the draft started from it (no secret): what tells the user's edits from
    /// changes another window saved meanwhile. Taken again whenever the draft is put back to the saved values.
    private var baseline: ProviderConfigSnapshot?
    /// The Codex account `baseline` was taken under (nil: another service).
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
        let initialTag = Self.initialProviderTag(for: settings)
        self.selectedProviderTag = initialTag
        self.codexStatus = codexStatusProvider()
        self.lastSyncedActivationState = settings.aiActivationState
        self.lastSyncedModel = settings.model
        self.baseline = initialTag.isEmpty ? nil : ProviderConfigSnapshot(settings, providerID: initialTag)
        self.baselineCodexAccount = initialTag == ModelPreset.codex.id ? codexAccount() : nil
        self.draftBaseURLSubscription = draftSettings.$providerBaseURLs
            .dropFirst()
            .sink { [weak self] newBaseURLs in
                self?.syncProviderBaseURLDraft(from: newBaseURLs)
            }
        providerState.observeDraft(draftSettings)
        providerState.observeKeyStore(keys)
        localizationSubscription = AppLocalization.shared.$revision.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.saveError = nil }
        }
        claude.currentPath = { [weak settings] in settings?.claudePath ?? "" }
        claude.mayCheckWithoutAsking = { _ in true }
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
                self?.claude.pathDidChange()
                self?.followSettingsIfClean()
            }
        }
        if !initialTag.isEmpty {
            restoreDraftFromSettings()
            resetProviderState()
        }
    }

    private static func initialProviderTag(for settings: AppSettings) -> String {
        if settings.isAIActivated { return settings.providerID }
        if !settings.isOnboardingFinished, AppSettings.isKnownProvider(settings.onboardingAIDraftProvider) {
            return settings.onboardingAIDraftProvider
        }
        return ""
    }

    var missingRequiredPermissions: Bool {
        PermissionKind.allCases.contains { $0.isRequired && permissions.state($0) != .granted }
    }

    /// Kept for compatibility with callers/tests that inspect whether permissions are missing on return.
    private var cameForPermissions = false

    var isPermissionsOnlyReturn: Bool {
        settings.onboardingReturnsForPermissionsOnly(missingRequiredPermissions: missingRequiredPermissions || cameForPermissions)
    }

    func windowWillOpen() {
        cameForPermissions = missingRequiredPermissions
        let restoredTag = Self.initialProviderTag(for: settings)
        if selectedProviderTag != restoredTag {
            selectedProviderTag = restoredTag
        }
        restoreDraftFromSettings()
        resetProviderState()
    }

    var codexDisplay: CodexAccountDisplay {
        codexStatus.map(CodexAccountDisplay.status) ?? .notChecked
    }

    var claudeState: PermissionState {
        guard !claude.isChecking, let status = claude.status(for: settings.claudePath) else { return .notDetermined }
        return status.isInstalled && status.loggedIn ? .granted : .denied
    }

    /// Claude Code is selected and a finished check of the saved path found it ready.
    var isClaudeReadyForStart: Bool {
        selectedProviderTag == AppSettings.claudeProviderID && claude.isReady(for: settings.claudePath)
    }

    /// True when the currently selected provider in step 3 is already the active AI and has no unsaved edits.
    /// In this case the primary button is "Next" and advances without modifying or re-activating AI.
    var isSelectedProviderAlreadyActive: Bool {
        settings.isAIActivated
            && !selectedProviderTag.isEmpty
            && selectedProviderTag == settings.providerID
            && !hasUnsavedChanges
    }

    var aiReady: Bool {
        guard !selectedProviderTag.isEmpty else { return false }
        if selectedProviderTag == AppSettings.claudeProviderID { return isClaudeReadyForStart }
        guard let preset = draftSettings.apiPreset, preset.id == selectedProviderTag else { return false }
        guard draftMatchesEditor(preset) else { return false }
        guard providerState.draftSetupProblem(for: preset, settings: draftSettings, keys: keys) == nil else { return false }
        guard providerState.localActivationIssue(for: preset, settings: draftSettings, saved: settings) == nil else {
            return false
        }
        if preset.backend == .codex { return codexDisplay.isReady }
        return true
    }

    /// Step 3 status: skipped is separate from AI readiness; only an activated/ready AI provider satisfies AI readiness.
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

    /// In the seven-step wizard, every permission step is skippable so finishing never requires macOS permissions.
    var canContinueAnyway: Bool { true }

    /// Whether the final step can finish onboarding.
    var canStart: Bool {
        if settings.isAISkipped && selectedProviderTag.isEmpty { return true }
        if isSelectedProviderAlreadyActive { return true }
        if selectedProviderTag.isEmpty { return true }
        return aiReady
    }

    /// Whether the step 3 primary button ("Connect" / "Next") is enabled.
    var canPrimaryActionOnAIStep: Bool {
        isSelectedProviderAlreadyActive || aiReady
    }

    func onAppear() {
        codexStatus = codexStatusProvider()
        if settings.aiActivationState != lastSyncedActivationState || settings.model != lastSyncedModel {
            syncFromSettings()
        } else {
            resetProviderState()
        }
    }

    func refreshCodexStatus() {
        codexStatus = codexStatusProvider()
        if hasConflictingSavedChange { followSettingsIfClean() }
    }

    func syncFromSettings() {
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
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

    // MARK: Unsaved changes & API key discard guard

    /// Spec (Preview 9, section A): "Odrzucić zmiany?" appears ONLY when an API key was typed and not saved.
    var hasUnsavedTypedAPIKey: Bool {
        guard let preset = selectedAPIPreset, preset.usesSavedKey, providerState.presetID == preset.id else {
            return false
        }
        return !providerState.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the draft holds any unsaved edit (key, model id, model, address, image mode, or reasoning level).
    /// Used for `offersUseModel`, conflict detection, and avoiding clobbering edits from external changes.
    var hasUnsavedChanges: Bool {
        guard let preset = selectedAPIPreset else { return false }
        if providerState.presetID == preset.id {
            if providerState.hasPendingKeyChange { return true }
            if !providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        }
        return draftDiffersFromBaseline(for: preset)
    }

    /// Whether connecting/saving has changes to apply for the selected API service.
    var offersUseModel: Bool {
        guard aiReady, let preset = selectedAPIPreset, draftSettings.apiPreset?.id == preset.id else { return false }
        if !settings.isAIActivated || settings.providerID != preset.id { return true }
        if providerState.presetID == preset.id, providerState.hasPendingKeyChange { return true }
        return draftDiffersFromBaseline(for: preset)
    }

    /// Whether the selected API service was saved elsewhere after the draft started from it.
    var hasConflictingSavedChange: Bool {
        guard let preset = selectedAPIPreset, let baseline else { return false }
        if ProviderConfigSnapshot(settings, providerID: preset.id) != baseline { return true }
        guard preset.backend == .codex, let before = baselineCodexAccount else { return false }
        return !before.continues(to: codexAccount())
    }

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

    // MARK: Discarding (only when an unsaved API key was typed)

    /// Esc and closing from code: closes at once unless an API key was typed and not saved.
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

    /// For `windowShouldClose`: asks only when an API key was typed and not saved.
    func shouldCloseWindow() -> Bool {
        guard hasUnsavedTypedAPIKey else { return true }
        pendingDiscardAction = .closeWindow
        return false
    }

    /// Top-right "Skip setup" ("Pomiń konfigurację"): asks only when an API key was typed and not saved.
    func requestSkipSetup() {
        if hasUnsavedTypedAPIKey {
            pendingDiscardAction = .skipSetup
            return
        }
        applySkipSetup()
    }

    private func applySkipSetup() {
        discardDraft()
        onSkipSetup?()
    }

    /// User confirmed "Discard": drops the unsaved key and draft without writing anything, then performs the action.
    func confirmDiscard() {
        guard let action = pendingDiscardAction else { return }
        pendingDiscardAction = nil
        switch action {
        case .closeWindow:
            cleanupOnWindowClose()
            onCloseWindow?()
        case .skipSetup:
            applySkipSetup()
        case .selectProvider(let tag):
            discardDraft()
            applySelectProvider(tag)
        case .skipAIStep:
            discardDraft()
            applySkipAIStep()
        case .skipAI:
            if refuseWhileActivationBusy() { return }
            discardDraft()
            applySkipAI()
        case .continueAnyway:
            if refuseWhileActivationBusy() { return }
            discardDraft()
            applyContinueAnyway()
        }
    }

    /// User chose "Keep editing": keeps the typed key and draft untouched.
    func cancelDiscard() {
        pendingDiscardAction = nil
    }

    /// The window closed: drops any typed API key, transient tests/lists, and errors. Never writes a key to disk.
    func cleanupOnWindowClose() {
        pendingDiscardAction = nil
        claude.reset()
        editingAIAfterReturn = false
        selectedProviderTag = Self.initialProviderTag(for: settings)
        discardDraft()
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        resetProviderState()
    }

    private func discardDraft() {
        saveError = nil
        providerState.cancelPendingOperations()
        claude.cancelCheck()
        restoreDraftFromSettings()
        if let preset = ModelPreset.preset(id: providerState.presetID) {
            providerState.reset(for: preset, settings: draftSettings)
        }
    }

    private func restoreDraftFromSettings() {
        let tag = selectedProviderTag.isEmpty ? nil : selectedProviderTag
        if !draftSettings.restoreInMemoryDraft(from: settings, selectingProvider: tag), let tag {
            draftSettings.selectProvider(tag)
        }
        baseline = tag.flatMap { ProviderConfigSnapshot(settings, providerID: $0) }
        baselineCodexAccount = tag.flatMap { ModelPreset.preset(id: $0) }?.backend == .codex ? codexAccount() : nil
    }

    private func followSettingsIfClean() {
        guard pendingDiscardAction == nil, !hasUnsavedChanges else { return }
        restoreDraftFromSettings()
    }

    // MARK: Actions

    /// Picks another AI provider in step 3. Asks first only when an API key was typed and not saved.
    func selectProvider(_ tag: String) {
        if tag != selectedProviderTag, hasUnsavedTypedAPIKey {
            pendingDiscardAction = .selectProvider(tag)
            return
        }
        applySelectProvider(tag)
    }

    private func applySelectProvider(_ tag: String) {
        guard tag != selectedProviderTag else {
            saveError = nil
            if tag == AppSettings.claudeProviderID, !claude.isChecking { claude.recheck() }
            return
        }
        selectedProviderTag = tag
        saveError = nil
        claude.cancelCheck()
        if !settings.isOnboardingFinished, !settings.isAIActivated {
            settings.recordOnboardingAIDraft(tag)
        }
        if tag.isEmpty {
            return
        }
        if tag == AppSettings.claudeProviderID {
            providerState.cancelPendingOperations()
            restoreDraftFromSettings()
            claude.recheck()
        } else {
            restoreDraftFromSettings()
            resetProviderState()
        }
    }

    /// Bottom "Skip for now" on step 3: skips one step. Never modifies or disables already active AI.
    func skipAIStep() {
        if hasUnsavedTypedAPIKey {
            pendingDiscardAction = .skipAIStep
            return
        }
        applySkipAIStep()
    }

    private func applySkipAIStep() {
        if settings.isAIActivated {
            // Reopened wizard or active AI already configured: skipping step 3 leaves active AI intact.
            selectedProviderTag = settings.providerID
            discardDraft()
            onAdvanceFromAI?()
            return
        }
        if refuseWhileActivationBusy() { return }
        guard settings.skipAI() else { return }
        settings.recordOnboardingAIDraft("")
        selectedProviderTag = ""
        editingAIAfterReturn = false
        saveError = nil
        providerState.cancelPendingOperations()
        claude.cancelCheck()
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        onAdvanceFromAI?()
    }

    /// Primary button on step 3: advances directly if the selected AI is already active unchanged,
    /// otherwise connects/activates the draft and advances on success.
    func connectAIAndAdvance() {
        if isSelectedProviderAlreadyActive {
            saveError = nil
            onAdvanceFromAI?()
            return
        }
        guard commitDraftAndActivateAI() else { return }
        settings.recordOnboardingAIDraft("")
        onAdvanceFromAI?()
    }

    /// Explicit skip AI (used by tests and programmatic callers). Asks first only on an unsaved typed API key.
    func skipAI() {
        if refuseWhileActivationBusy() { return }
        if hasUnsavedTypedAPIKey {
            pendingDiscardAction = .skipAI
            return
        }
        applySkipAI()
    }

    private func applySkipAI() {
        guard !refuseWhileActivationBusy(), settings.skipAI() else { return }
        settings.recordOnboardingAIDraft("")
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
            settings.recordOnboardingAIDraft("")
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
            guard providerState.presetID != preset.id
                    || providerState.customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                saveError = L10n.tr("onboarding.ai.model_not_used")
                return false
            }
            guard draftMatchesEditor(preset) else {
                saveError = L10n.tr("provider.key.changed_meanwhile")
                return false
            }
            if preset.backend == .codex {
                providerState.revalidateAccount()
                codexStatus = codexStatusProvider()
                guard codexDisplay.isReady else {
                    saveError = codexDisplay.title
                    return false
                }
            }
            if hasConflictingSavedChange {
                followSettingsIfClean()
                saveError = L10n.tr("provider.detail.changed_elsewhere")
                return false
            }
            guard let base = ProviderConfigSnapshot(settings, providerID: preset.id),
                  let draft = ProviderConfigSnapshot(draftSettings, providerID: preset.id) else { return false }
            // Checked again right before writing: the draft, the Keychain and the task may have changed since the button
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
            settings.recordOnboardingAIDraft("")
            lastSyncedActivationState = settings.aiActivationState
            lastSyncedModel = settings.model
            restoreDraftFromSettings()
            saveError = nil
            return true
        }
        return false
    }

    private var claudeBlocker: String {
        if claude.isChecking { return L10n.tr("settings.claude.checking") }
        guard let status = claude.status(for: settings.claudePath) else { return L10n.tr("settings.claude.not_checked") }
        return L10n.tr(status.isInstalled ? "app.hint.claude_signed_out" : "app.hint.claude_missing")
    }

    func continueAnyway() {
        if refuseWhileActivationBusy() { return }
        if hasUnsavedTypedAPIKey {
            pendingDiscardAction = .continueAnyway
            return
        }
        applyContinueAnyway()
    }

    private func applyContinueAnyway() {
        guard !refuseWhileActivationBusy(), settings.skipAI() else { return }
        lastSyncedActivationState = settings.aiActivationState
        lastSyncedModel = settings.model
        onFinish?()
    }

    /// Completes the wizard from step 7 without changing active AI or requiring permissions.
    func completeWizard() {
        if settings.aiActivationState == .unconfigured, refuseWhileActivationBusy() { return }
        onFinish?()
    }

    /// Commits a ready AI draft (if any) and completes onboarding.
    func start() {
        guard canStart else { return }
        if !selectedProviderTag.isEmpty && aiReady && !isSelectedProviderAlreadyActive {
            guard commitDraftAndActivateAI() else { return }
        }
        if settings.aiActivationState == .unconfigured, refuseWhileActivationBusy() { return }
        onFinish?()
    }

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
    let permissionSteps: OnboardingPermissionStepsState
    let claude: UIClaudeStatusModel
    let providerState: UIProviderSetupState
    let voiceState: OnboardingVoiceState
    let trialState: OnboardingTrialState
    let voiceModel: VoiceModelStore
    let hotKeyName: String
    @ObservedObject var pager: OnboardingPager
    @ObservedObject var saveStatus: SettingsSaveStatus
    let onOpenPermissionSettings: (PermissionKind) -> Void
    let onRelaunchForScreenPermission: () -> Void
    @State private var isDiscardDialogPresented = false
    @State private var skipSetupHovered = false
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
                OnboardingPageSlot(page: .ai, pager: pager) {
                    OnboardingAIStepView(
                        flow: flow,
                        settings: settings,
                        draftSettings: draftSettings,
                        keys: keys,
                        claude: claude,
                        providerState: providerState
                    )
                }
                OnboardingPageSlot(page: .screen, pager: pager) {
                    OnboardingScreenStepView(
                        settings: settings,
                        permissions: permissions,
                        steps: permissionSteps,
                        onRelaunch: onRelaunchForScreenPermission
                    )
                }
                OnboardingPageSlot(page: .clicking, pager: pager) {
                    OnboardingClickingStepView(
                        settings: settings,
                        permissions: permissions,
                        steps: permissionSteps,
                        onOpenSettings: { onOpenPermissionSettings(.accessibility) }
                    )
                }
                OnboardingPageSlot(page: .microphone, pager: pager) {
                    OnboardingVoiceStepView(
                        voice: voiceState,
                        settings: settings,
                        permissions: permissions,
                        voiceModel: voiceModel,
                        pager: pager,
                        hotKeyName: hotKeyName
                    )
                }
                OnboardingPageSlot(page: .trial, pager: pager) {
                    OnboardingTrialStepView(
                        trial: trialState,
                        settings: settings,
                        permissions: permissions,
                        voiceModel: voiceModel,
                        hotKeyName: hotKeyName,
                        isCurrent: pager.page == .trial
                    )
                }
            }
            .frame(maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .topTrailing) {
                Button(l10n.tr("onboarding.skip_setup")) {
                    flow.requestSkipSetup()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(skipSetupHovered ? SettingsTheme.ink : SettingsTheme.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(skipSetupHovered ? Color.white.opacity(0.08) : (pager.overflows ? SettingsTheme.canvas.opacity(0.92) : Color.clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(pager.overflows ? SettingsTheme.hairline : Color.clear)
                )
                .contentShape(Rectangle())
                .onHover { skipSetupHovered = $0 }
                .padding(.trailing, 20)
                .padding(.top, 9)
                .accessibilityLabel(l10n.tr("onboarding.skip_setup"))
            }

            if saveStatus.issue != nil {
                SettingsSaveStatusView(status: saveStatus)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 8)
                    .background(SettingsTheme.sidebar)
                    .overlay(alignment: .top) {
                        Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
                    }
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                        pager.measuredExtraHeight($0)
                    }
            }

            OnboardingFooter(
                pager: pager,
                flow: flow,
                settings: settings,
                draftSettings: draftSettings,
                keys: keys,
                claude: claude,
                providerState: providerState,
                permissions: permissions,
                permissionSteps: permissionSteps,
                onOpenPermissionSettings: onOpenPermissionSettings,
                voiceState: voiceState,
                trialState: trialState,
                voiceModel: voiceModel
            )
        }
        .frame(width: 560)
        .frame(maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
        .background(SettingsTheme.canvas.ignoresSafeArea())
        .onChange(of: saveStatus.issue == nil) { _, isClean in
            if isClean { pager.measuredExtraHeight(0) }
        }
        .background(OnboardingDraftSync(flow: flow, settings: settings, draftSettings: draftSettings))
        .environmentObject(pager)
        .followsLook()
        .onAppear {
            flow.onAppear()
            isDiscardDialogPresented = flow.pendingDiscardAction != nil
            if saveStatus.issue == nil { pager.measuredExtraHeight(0) }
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
            Text(l10n.tr("onboarding.discard_key.message"))
        }
        .onReceive(NotificationCenter.default.publisher(for: CodexAccountTracker.didChange).receive(on: DispatchQueue.main)) { _ in
            flow.refreshCodexStatus()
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

/// The step counter on the left, Back / Skip / primary action on the right.
struct OnboardingFooter: View {
    @ObservedObject var pager: OnboardingPager
    @ObservedObject var flow: OnboardingFlowState
    let settings: AppSettings
    let draftSettings: AppSettings
    let keys: APIKeyStore
    let claude: UIClaudeStatusModel
    let providerState: UIProviderSetupState
    @ObservedObject var permissions: UIPermissionMonitor
    @ObservedObject var permissionSteps: OnboardingPermissionStepsState
    let onOpenPermissionSettings: (PermissionKind) -> Void
    let voiceState: OnboardingVoiceState
    let trialState: OnboardingTrialState
    let voiceModel: VoiceModelStore
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(l10n.format("onboarding.look.step", String(pager.page.stepNumber), String(OnboardingPage.allCases.count)))
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(SettingsTheme.inkSecondary)
                .contentTransition(.opacity)
                .accessibilityValue(l10n.format("onboarding.step_counter.a11y", String(pager.page.stepNumber), String(OnboardingPage.allCases.count)))
            Spacer(minLength: 0)
            if pager.page != .climate {
                Button(l10n.tr("onboarding.look.back")) { pager.back() }
                    .buttonStyle(.borderless)
                    .transition(.opacity)
            }
            stepActions
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: pager.page)
        .padding(.horizontal, 28)
        .frame(height: OnboardingFooterBar.height)
        .overlay(alignment: .top) { Rectangle().fill(SettingsTheme.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private var stepActions: some View {
        switch pager.page {
        case .climate, .presence:
            Button(l10n.tr("onboarding.look.skip")) { pager.skip() }
                .buttonStyle(.borderless)
                .transition(.opacity)
            Button {
                if pager.acceptsPrimaryAction() { pager.next() }
            } label: {
                Text(l10n.tr("onboarding.look.next")).frame(minWidth: 64)
            }
            .prominentAccentButton()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .transition(.opacity)

        case .ai:
            OnboardingAIFooterActions(
                pager: pager,
                flow: flow,
                settings: settings,
                draftSettings: draftSettings,
                keys: keys,
                claude: claude,
                providerState: providerState
            )
            .transition(.opacity)

        case .screen:
            guidedPermissionActions(
                kind: .screenRecording,
                state: permissionSteps.screenState(permissions: permissions, settings: settings)
            )

        case .clicking:
            guidedPermissionActions(
                kind: .accessibility,
                state: permissionSteps.clickingState(permissions: permissions)
            )

        case .microphone:
            OnboardingVoiceFooterActions(
                pager: pager,
                voice: voiceState,
                permissions: permissions,
                voiceModel: voiceModel,
                onSkip: { pager.skip() },
                onNext: { pager.next() }
            )
            .transition(.opacity)

        case .trial:
            OnboardingTrialFooterActions(
                pager: pager,
                trial: trialState,
                onSkip: { flow.completeWizard() },
                onFinish: { flow.completeWizard() }
            )
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func guidedPermissionActions(kind: PermissionKind, state: OnboardingPermissionStepState) -> some View {
        let primaryKey: String = if state.isGranted {
            "onboarding.look.next"
        } else if state == .returnedWithoutPermission || state == .stillDeniedAfterRelaunch {
            "onboarding.permission.back_to_settings"
        } else {
            "onboarding.permission.open_settings"
        }
        let role = "\(pager.page.storageKey).\(state.isGranted ? "next" : "open_settings")"
        HStack(spacing: 12) {
            if !state.isGranted {
                Button(l10n.tr("onboarding.look.skip")) { pager.skip() }
                    .buttonStyle(.borderless)
                    .transition(.opacity)
            }
            Button {
                guard pager.acceptsPrimaryAction() else { return }
                if state.isGranted {
                    pager.next()
                } else {
                    onOpenPermissionSettings(kind)
                }
            } label: {
                Text(l10n.tr(primaryKey))
                    .frame(minWidth: 64)
            }
            .prominentAccentButton()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .transition(.opacity)
        }
        .onAppear { pager.notePrimaryActionRole(role) }
        .onChange(of: role) { _, nextRole in pager.notePrimaryActionRole(nextRole) }
    }
}

/// Observes live AI readiness sources only while step 3 is active, so polling permissions on other steps never redraws AI.
private struct OnboardingAIFooterActions: View {
    let pager: OnboardingPager
    @ObservedObject var flow: OnboardingFlowState
    @ObservedObject var settings: AppSettings
    @ObservedObject var draftSettings: AppSettings
    @ObservedObject var keys: APIKeyStore
    @ObservedObject var claude: UIClaudeStatusModel
    @ObservedObject var providerState: UIProviderSetupState
    @ObservedObject private var l10n = AppLocalization.shared

    private var primaryActionRole: String {
        flow.isSelectedProviderAlreadyActive ? "ai.next" : "ai.connect"
    }

    var body: some View {
        HStack(spacing: 12) {
            if !flow.isSelectedProviderAlreadyActive {
                Button(l10n.tr("onboarding.ai.skip")) { flow.skipAIStep() }
                    .buttonStyle(.borderless)
            }
            Button {
                if pager.acceptsPrimaryAction() { flow.connectAIAndAdvance() }
            } label: {
                Text(l10n.tr(flow.isSelectedProviderAlreadyActive ? "onboarding.look.next" : "onboarding.ai.connect"))
                    .frame(minWidth: 64)
            }
            .prominentAccentButton()
            .controlSize(.large)
            .disabled(!flow.canPrimaryActionOnAIStep)
            .keyboardShortcut(.defaultAction)
        }
        .onAppear { pager.notePrimaryActionRole(primaryActionRole) }
        .onChange(of: primaryActionRole) { _, role in pager.notePrimaryActionRole(role) }
    }
}

/// Onboarding window that passes the active AppKit event to `OnboardingPager`, handles Esc in one place,
/// tracks window visibility transitions for the Step 7 shortcut gate,
/// and swallows key repeats and post-step-change Return/Space presses so one key hold can never confirm two decisions.
private final class OnboardingWindow: UIEditableWindow {
    private weak var pager: OnboardingPager?
    var onEscape: (@MainActor () -> Void)?
    /// Passes `true` when ordered to the front and `false` when ordered out or sent behind other windows.
    var onVisibilityChange: (@MainActor (Bool) -> Void)?
    private var lastHandledEscapeTimestamp: TimeInterval?

    init(pager: OnboardingPager, contentRect: NSRect, styleMask: NSWindow.StyleMask,
         backing: NSWindow.BackingStoreType, defer flag: Bool) {
        self.pager = pager
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        onVisibilityChange?(false)
    }

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        super.order(place, relativeTo: otherWin)
        onVisibilityChange?(place == .above)
    }

    private func isEscape(_ event: NSEvent) -> Bool {
        event.keyCode == 53
    }

    private func isReturnOrEnter(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    private func isSpace(_ event: NSEvent) -> Bool {
        event.keyCode == 49 || event.charactersIgnoringModifiers == " "
    }

    private var isEditingTextField: Bool {
        firstResponder is NSTextView
    }

    private func handleEscapeEventIfNeeded(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, isEscape(event) else { return false }
        if event.isARepeat { return true }
        if event.timestamp != 0, lastHandledEscapeTimestamp == event.timestamp { return true }
        lastHandledEscapeTimestamp = event.timestamp
        onEscape?()
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if UISyntheticInputFilter.isSynthetic(event) { return true }
        if handleEscapeEventIfNeeded(event) { return true }
        if event.type == .keyDown {
            if isReturnOrEnter(event) {
                if event.isARepeat { return true }
                if !isEditingTextField, pager?.isInPrimaryActionSettleWindow == true { return true }
            } else if isSpace(event), !isEditingTextField {
                if event.isARepeat || pager?.isInPrimaryActionSettleWindow == true { return true }
            }
        }
        let previous = pager?.currentEvent
        pager?.currentEvent = event
        defer { pager?.currentEvent = previous }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        if handleEscapeEventIfNeeded(event) { return }
        if event.type == .keyDown {
            if isReturnOrEnter(event) {
                if event.isARepeat { return }
                if !isEditingTextField, pager?.isInPrimaryActionSettleWindow == true { return }
            } else if isSpace(event), !isEditingTextField {
                if event.isARepeat || pager?.isInPrimaryActionSettleWindow == true { return }
            }
        }
        let previous = pager?.currentEvent
        pager?.currentEvent = event
        defer { pager?.currentEvent = previous }
        super.sendEvent(event)
    }
}

enum OnboardingFooterBar {
    static let height: CGFloat = 66
}

/// How many times the parts of the onboarding step views were evaluated, for tests.
enum OnboardingRedraws {
    nonisolated(unsafe) static var total = 0
    static func count() { total += 1 }
}
