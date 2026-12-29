import AppKit
import Combine
import GlideCore

/// Joins the updater to the app: when to check, when its window may come, and what a click does. Nothing downloads,
/// installs or restarts without one.
@MainActor
final class UpdateCoordinator {
    /// How long it has to stay quiet before the window comes by itself.
    static let calm: TimeInterval = 5
    /// The updater decides itself whether a check is due (once a day).
    static let checkEvery: TimeInterval = 60 * 60
    /// A second click of a double click must not press the button that has just taken the first one's place.
    static let settle: TimeInterval = 0.4
    private static let recordingRefresh: TimeInterval = 60
    /// While someone waits for it in the window.
    private static let recordingRefreshInWindow: TimeInterval = 5

    let model: UpdateModel
    /// The line in the menu follows this.
    var onState: (UpdateState) -> Void = { _ in }
    /// The bar shows a conversation, which a restart ends.
    var hasConversation: () -> Bool = { false }
    /// Asks Screen Studio whether it records. A recording started or finished in its own window tells nobody.
    var refreshRecording: (() async -> Void)?
    /// Looks again whether a skill's file sheet is still open. It closes in another app, which tells nobody.
    var refreshSkillSheet: (() async -> Void)?
    /// True while controlled settings have pending changes awaiting disk confirmation.
    var hasPendingSettingsSave: @MainActor () -> Bool = { false }
    /// Cancels an active settings-save wait (e.g. when the user clicks "Later").
    var cancelSettingsSaveWait: @MainActor () -> Void = {}
    /// Waits up to 15 s from the last change for pending controlled settings to be confirmed on disk.
    var waitForSettingsSave: (@MainActor (@escaping @MainActor () -> Bool) async -> SettingsSaveWaitResult)?
    var announce: (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private let updater: Updater
    private let settings: AppSettings
    private let window: UpdateWindowController
    private let blocker: (UpdateQuiet.Moment) -> UpdateBlocker?
    private let now: () -> TimeInterval
    private let runsTimers: Bool

    private var hourly: Timer?
    private var poll: Timer?
    private var following: AnyCancellable?
    private var quietSince: TimeInterval?
    private var stepChangedAt = -TimeInterval.infinity
    private var recordingAskedAt = -TimeInterval.infinity
    /// Something under way that the user knew about when asking for the window: it stays open for that.
    private var tolerated: UpdateBlocker?
    /// The window went away because something started, not because anyone closed it.
    private var isOwed = false
    /// "Restart" was clicked and had to wait: how that goes on is worth saying aloud.
    private var isAwaited = false
    /// The question to Screen Studio is still out.
    private var isAskingAboutRecording = false
    private var isAskingAboutSheet = false
    private var isRestarting = false
    private var isWaitingForSettingsSave = false
    private var restartGeneration: UInt64 = 0

    /// - Parameters:
    ///   - blocker: `UpdateQuiet.blocker(for:)`.
    ///   - now: seconds on a clock that never goes back.
    init(updater: Updater, settings: AppSettings, window: UpdateWindowController, model: UpdateModel,
         blocker: @escaping (UpdateQuiet.Moment) -> UpdateBlocker?,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, runsTimers: Bool = true) {
        self.updater = updater
        self.settings = settings
        self.window = window
        self.model = model
        self.blocker = blocker
        self.now = now
        self.runsTimers = runsTimers
        model.offersBrowser = updater.offersBrowser || updater.state == .none
        model.state = updater.state
        updater.onChange = { [weak self] in self?.updaterChanged() }
        window.onDismiss = { [weak self] in self?.later() }
        model.onDownload = { [weak self] in self?.pressed { $0.download() } }
        model.onCancel = { [weak self] in self?.pressed { $0.cancel() } }
        model.onRestart = { [weak self] in self?.pressed { it in Task { await it.restart() } } }
        model.onBrowser = { [weak self] in self?.pressed { $0.openInBrowser() } }
        model.onLater = { [weak self] in self?.later() }
        model.onChanges = { [weak self] in self?.updater.openReleasePage() }
        model.onCheck = { [weak self] in Task { await self?.checkNow() } }
        model.onShowWindow = { [weak self] in self?.showWindow() }
    }

    /// The first check, one about every hour, and one when the switch in Settings goes on.
    func start() {
        // Delivers the current value too: that is the check at launch.
        following = settings.$checksForUpdates.removeDuplicates().sink { [weak self] _ in
            // The setting itself changes only after this.
            Task { @MainActor in await self?.tick() }
        }
        guard runsTimers else { return }
        let timer = Timer(timeInterval: Self.checkEvery, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        timer.tolerance = Self.checkEvery / 10
        RunLoop.main.add(timer, forMode: .common)
        hourly = timer
    }

    /// Also without automatic checks: "Later" for an update found by hand ends the next day as well.
    func tick() async {
        if settings.checksForUpdates { await updater.checkIfDue() }
        schedulePoll()
    }

    // MARK: The window

    /// The line in the menu, or "Show" in Settings: at once, whatever is going on.
    func showWindow() {
        guard updater.state != .none else { return }
        tolerated = blocker(.prompt)
        open(byUser: true)
    }

    private func open(byUser: Bool) {
        isOwed = false
        quietSince = nil
        model.endsConversation = hasConversation()
        updateReason()
        window.open(byUser: byUser)
        schedulePoll()
    }

    private func close() {
        isOwed = false
        tolerated = nil
        isAwaited = false
        isWaitingForSettingsSave = false
        restartGeneration &+= 1
        cancelSettingsSaveWait()
        model.waitingFor = nil
        window.close()
        schedulePoll()
    }

    private var wantsWindow: Bool {
        if updater.shouldPrompt { return true }
        switch updater.state {
        case .available, .ready, .failed: return isOwed
        case .none, .downloading, .installing: return false
        }
    }

    /// Once a second, only while the window is open or waits for its turn.
    func look() {
        let found = blocker(.prompt)
        if found == .recording { askAboutRecording() }
        if window.isOpen {
            stayOrStepAside(found)
        } else if wantsWindow, found == nil {
            if quietSince == nil { askAboutRecording(always: true) }
            let since = quietSince ?? now()
            quietSince = since
            if now() - since >= Self.calm, !isAskingAboutRecording {
                open(byUser: false)
                announce("\(model.state.title). Hyperglide \(model.state.manifest?.displayVersion ?? "")")
            }
        } else {
            quietSince = nil
        }
        schedulePoll()
    }

    /// The headline, with what the window says below it when that matters.
    private func spoken(_ state: UpdateState) -> String {
        switch state {
        case let .failed(_, failure): "\(state.title). \(failure.message)"
        case .ready where model.endsConversation: "\(state.title). \(L10n.tr("update.ready.conversation"))"
        default: state.title
        }
    }

    private func stayOrStepAside(_ found: UpdateBlocker?) {
        let hasConversation = hasConversation()
        if model.endsConversation != hasConversation { model.endsConversation = hasConversation }
        updateReason()
        if model.waitingFor == .skillSheet { askAboutSheet() }
        guard let found else { return tolerated = nil }
        // Installing asks again by itself, and its answer belongs in the window.
        if case .installing = updater.state { return }
        guard found != tolerated, found.needsScreen else { return }
        window.close()
        model.waitingFor = nil
        isAwaited = false
        tolerated = nil
        isOwed = true
        quietSince = nil
    }

    /// What a restart would wait for right now: shown before anyone clicks.
    private func updateReason() {
        let waitingFor: UpdateBlocker?
        if case .ready = updater.state {
            if let blocked = blocker(.restart) {
                waitingFor = blocked
            } else if isWaitingForSettingsSave {
                waitingFor = .savingSettings
            } else if model.waitingFor == .savingSettings, hasPendingSettingsSave() {
                waitingFor = .savingSettings
            } else {
                waitingFor = nil
            }
        } else {
            waitingFor = nil
        }
        guard waitingFor != model.waitingFor else { return }
        model.waitingFor = waitingFor
        guard isAwaited else { return }
        announce(waitingFor?.message ?? L10n.tr("update.wait.over"))
        if waitingFor == nil { isAwaited = false }
    }

    private func schedulePoll() {
        let isNeeded = window.isOpen || wantsWindow
        if !isNeeded { quietSince = nil }
        guard runsTimers, isNeeded != (poll != nil) else { return }
        poll?.invalidate()
        poll = nil
        guard isNeeded else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    private func askAboutRecording(always: Bool = false) {
        let pause = model.waitingFor == .recording ? Self.recordingRefreshInWindow : Self.recordingRefresh
        guard let refreshRecording, !isAskingAboutRecording, always || now() - recordingAskedAt >= pause else { return }
        recordingAskedAt = now()
        isAskingAboutRecording = true
        Task {
            await refreshRecording()
            isAskingAboutRecording = false
        }
    }

    /// Only while the window says that a restart waits for the sheet, so it goes on as soon as the user closes it.
    private func askAboutSheet() {
        guard let refreshSkillSheet, !isAskingAboutSheet else { return }
        isAskingAboutSheet = true
        Task {
            await refreshSkillSheet()
            isAskingAboutSheet = false
            updateReason()
        }
    }

    // MARK: Clicks

    private func pressed(_ action: (UpdateCoordinator) -> Void) {
        guard now() - stepChangedAt >= Self.settle else { return }
        action(self)
    }

    private func download() {
        Task { await updater.download() }
        window.giveBackKeyboard()
    }

    private func cancel() {
        updater.cancelDownload()
        close()
    }

    private func openInBrowser() {
        updater.openInBrowser()
        close()
    }

    /// "Later", the X, Escape. Not while installing: there is nothing left to put off.
    func later() {
        if case .installing = updater.state { return }
        updater.later()
        close()
    }

    /// Installs and restarts, unless something would be lost. Then it says what it waits for and does nothing by itself.
    func restart() async {
        guard !isRestarting else { return }
        isRestarting = true
        let generation = restartGeneration
        defer {
            isWaitingForSettingsSave = false
            isRestarting = false
        }
        await refreshRecording?()
        await refreshSkillSheet?()
        guard restartGeneration == generation, case .ready = updater.state else { return }
        if let existing = blocker(.restart) {
            model.waitingFor = existing
            isAwaited = true
            tolerated = blocker(.prompt)
            announce(existing.message)
            schedulePoll()
            return
        }
        if let waitForSettingsSave {
            if hasPendingSettingsSave() {
                isWaitingForSettingsSave = true
                model.waitingFor = .savingSettings
                isAwaited = true
                tolerated = blocker(.prompt)
                announce(UpdateBlocker.savingSettings.message)
                schedulePoll()
            }
            let outcome = await waitForSettingsSave { [weak self] in
                guard let self else { return true }
                return self.restartGeneration != generation || !self.window.isOpen
            }
            isWaitingForSettingsSave = false
            // "Later", window close, or withdrawn update during the wait stops everything: nothing is staged or replaced.
            guard restartGeneration == generation, window.isOpen, case .ready = updater.state else { return }
            switch outcome {
            case .saved:
                model.waitingFor = nil
                isAwaited = false
            case .cancelled:
                return
            case .failed:
                let found = blocker(.restart) ?? .settingsSaveFailed
                model.waitingFor = found
                isAwaited = true
                tolerated = blocker(.prompt)
                announce(found.message)
                schedulePoll()
                return
            case .stillSaving:
                let found = blocker(.restart) ?? .savingSettings
                model.waitingFor = found
                isAwaited = true
                tolerated = blocker(.prompt)
                announce(found.message)
                schedulePoll()
                return
            }
        }
        var found: UpdateBlocker?
        let result = await updater.install(ifIdle: {
            found = self.blocker(.restart)
            return found == nil
        }, prepareForReplace: { [weak self] in
            guard let self, let waitForSettingsSave = self.waitForSettingsSave else { return true }
            let outcome = await waitForSettingsSave { [weak self] in
                guard let self else { return true }
                return self.restartGeneration != generation
            }
            switch outcome {
            case .saved:
                return true
            case .failed:
                found = self.blocker(.restart) ?? .settingsSaveFailed
                return false
            case .stillSaving, .cancelled:
                found = self.blocker(.restart) ?? .savingSettings
                return false
            }
        })
        guard result == .busy, let found else { return }
        model.waitingFor = found
        isAwaited = true
        tolerated = blocker(.prompt)
        announce(found.message)
        schedulePoll()
    }

    /// "Check now". What it finds shows at once, or waits its turn when something is going on.
    func checkNow() async {
        guard model.check != .checking else { return }
        model.check = .checking
        let result = await updater.checkNow()
        await refreshRecording?()
        model.check = .answered(result)
        if case .available = result, !window.isOpen, wantsWindow, blocker(.prompt) == nil { open(byUser: false) }
        if let answer = model.statusText { announce(answer) }
        schedulePoll()
    }

    // MARK: The updater

    private func updaterChanged() {
        let state = updater.state
        if state != model.state {
            let isNewStep = state.step != model.state.step
            model.offersBrowser = updater.offersBrowser
            model.state = state
            window.updateTitle()
            if case .answered = model.check { model.check = .idle }
            onState(state)
            if isNewStep {
                stepChangedAt = now()
                if window.isOpen {
                    updateReason()
                    if state.step != .available, state.step != .none { announce(spoken(state)) }
                }
            }
            // Withdrawn, perhaps in the middle of the download: nothing left to show.
            if state == .none { close() }
        }
        schedulePoll()
    }
}

extension UpdateBlocker {
    /// Uses the screen, the sound or the bar: an open update window steps aside for it.
    var needsScreen: Bool {
        switch self {
        case .question, .task, .command, .voice, .recording, .presentation, .clip: true
        case .setup, .settingsEdit, .draft, .openEditor, .voiceModelDownload, .savingSettings, .settingsSaveFailed, .skillFile, .skillSheet: false
        }
    }
}

private extension UpdateState {
    enum Step { case none, available, downloading, verifying, ready, installing, failed }

    var step: Step {
        switch self {
        case .none: .none
        case .available: .available
        case let .downloading(_, progress): progress < 1 ? .downloading : .verifying
        case .ready: .ready
        case .installing: .installing
        case .failed: .failed
        }
    }
}
