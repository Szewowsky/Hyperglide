import AppKit
import Combine
import SwiftUI
import GlideCore

/// The Codex account status one panel shows, and the check or sign-in behind it. Either starts a local Codex
/// process, never a conversation, and ends when the panel goes away or its window closes. Both windows that
/// show the panel keep their views after closing, so the model can't rely on being released.
@MainActor
final class CodexAccountStatusModel: ObservableObject {
    /// `true` (only `.checkAgain`) asks Codex to renew the session first; `false` never does.
    typealias Checker = @Sendable (Bool) async throws -> CodexAccountStatus
    /// Takes the account the user agreed to replace, whether a task uses the session, and what to call once
    /// the browser shows the sign-in page.
    typealias SignIn = @Sendable (CodexAccountStatus?, @escaping @Sendable () async -> Bool,
                                  @escaping @Sendable () -> Void) async throws -> CodexLoginOutcome

    @Published private(set) var display: CodexAccountDisplay
    /// The other account Codex uses, while the user is asked whether to replace it.
    @Published private(set) var accountToReplace: CodexAccountStatus?
    /// Goes up with every check or sign-in in this panel that confirmed a ChatGPT account.
    @Published private(set) var signInsCompleted = 0
    /// Sign-ins waiting in the browser, in any panel. Quitting the app would end them.
    static private(set) var signInsUnderWay = 0
    /// Checks and sign-ins of any panel, until their Codex process ended: `CodexStartupCheck` starts none meanwhile.
    static private(set) var runsUnderWay = 0
    /// Posted on the main actor right before a panel's check or sign-in starts: `CodexStartupCheck` ends its own.
    static let willRun = Notification.Name("app.hyperglide.codexAccountPanelWillRun")
    /// What is shown was started with a button, so it is worth announcing to VoiceOver.
    private(set) var startedByUser = false

    private let runCheck: Checker
    private let runSignIn: SignIn
    private let isSessionInUse: @MainActor @Sendable () -> Bool
    private let knownStatus: () -> CodexAccountStatus?
    private let checksAutomatically: Bool
    /// The newest status, whatever is shown: what a cancelled check or sign-in goes back to.
    private var account: CodexAccountStatus?
    private var isInHierarchy = false
    private var isWindowOpen = false
    private var isShown = false
    /// The user pressed Cancel: coming back to the panel doesn't start the check again.
    private var cancelledByUser = false
    /// What the tracker knew when the running check or sign-in began, and whether it told of a change since.
    private var knownAtStart: CodexAccountStatus?
    private var changedMeanwhile = false
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var changes: AnyCancellable?

    /// - Parameters:
    ///   - isSessionInUse: whether a running task uses the Codex session, which then can't be changed.
    ///   - checksAutomatically: off in tests, so that a panel they draw never starts the real Codex.
    init(check: @escaping Checker = { renewing in
             // `run(false)` would still renew after a refusal: only the user's retry may.
             renewing ? try await CodexAccountCheck.run(refreshingSession: true)
                      : try await CodexAccountCheck.forQuickSelection()
         },
         signIn: @escaping SignIn = { replacing, inUse, browserOpened in
             try await CodexLogin.run(replacing: replacing, isSessionInUse: inUse, openBrowser: { url in
                 await CodexAccountStatusModel.openBrowser(url)
             }, browserOpened: browserOpened)
         },
         isSessionInUse: @escaping @MainActor @Sendable () -> Bool = { false },
         knownStatus: @escaping () -> CodexAccountStatus? = { CodexAccountTracker.shared.snapshot.status },
         checksAutomatically: Bool = NSClassFromString("XCTestCase") == nil) {
        runCheck = check
        runSignIn = signIn
        self.isSessionInUse = isSessionInUse
        self.knownStatus = knownStatus
        self.checksAutomatically = checksAutomatically
        let known = knownStatus()
        account = known
        display = known.map { CodexAccountDisplay.status($0) } ?? .notChecked
        // Turns, clips and model lists learn about the account too.
        changes = NotificationCenter.default.publisher(for: CodexAccountTracker.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.showKnownStatus() }
    }

    /// Opens the sign-in page on the main actor only if the sign-in task was not cancelled on the way there.
    nonisolated static func openBrowser(
        _ url: URL,
        open: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) async -> Bool {
        await MainActor.run {
            guard !Task.isCancelled else { return false }
            return open(url)
        }
    }

    deinit { task?.cancel() }

    /// The panel entered or left the view hierarchy (another provider, another section).
    func setInHierarchy(_ value: Bool) {
        isInHierarchy = value
        updateShown()
    }

    /// The panel's own window opened or closed.
    func setWindowOpen(_ value: Bool) {
        isWindowOpen = value
        updateShown()
    }

    /// Every time the panel shows up: one check that leaves the session's token alone, unless the user
    /// cancelled the last one. When it goes away: the running check or sign-in ends. Coming back from the
    /// browser changes nothing here: the window was open all along.
    private func updateShown() {
        let shown = isInHierarchy && isWindowOpen
        guard shown != isShown else { return }
        isShown = shown
        if !shown {
            accountToReplace = nil
            stop()
        } else if checksAutomatically, !cancelledByUser {
            check(refreshingSession: false, byUser: false)
        }
    }

    /// Runs a step that belongs to the check or the sign-in; the view handles the others (links, another provider).
    func perform(_ action: CodexAccountAction) {
        switch action {
        case .check: check(refreshingSession: false, byUser: true)
        case .checkAgain: check(refreshingSession: true, byUser: true)
        case .signIn: askToSignIn()
        case .cancel:
            // A cancelled sign-in may have finished in the browser, so the next visit does check.
            if display == .checking { cancelledByUser = true }
            stop()
        case .install, .update, .useOpenAIAPI: break
        }
    }

    private func check(refreshingSession: Bool, byUser: Bool) {
        guard !display.isBusy else { return }
        let current = begin(.checking, byUser: byUser)
        let run = runCheck
        task = Task { @MainActor [weak self] in
            defer { Self.runsUnderWay -= 1 }
            let status = try? await run(refreshingSession)
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.task = nil
            // Without a status the check was cancelled.
            if let status { self.accept(status) } else { self.showAccount() }
        }
    }

    /// The caller starts the task that takes `runsUnderWay` back.
    private func begin(_ display: CodexAccountDisplay, byUser: Bool) -> UInt64 {
        NotificationCenter.default.post(name: Self.willRun, object: nil)
        Self.runsUnderWay += 1
        cancelledByUser = false
        knownAtStart = knownStatus()
        changedMeanwhile = false
        startedByUser = byUser
        self.display = display
        generation &+= 1
        return generation
    }

    private func show(_ status: CodexAccountStatus) {
        account = status
        display = .status(status)
        if status == .chatGPT { signInsCompleted += 1 }
    }

    /// The answer of this panel's check or sign-in. Codex's own check and sign-in record a ChatGPT account in
    /// the tracker before they return, so a ChatGPT answer stands only while the tracker still holds one, or
    /// when it is unchanged since the start and told of nothing. Otherwise the account was signed out, replaced
    /// or ended after the answer was read: what is known now is shown, nothing is confirmed or loaded.
    private func accept(_ status: CodexAccountStatus) {
        let now = knownStatus()
        guard status == .chatGPT, now != .chatGPT, now != knownAtStart || changedMeanwhile else { return show(status) }
        account = now
        showAccount()
    }

    private func showAccount() {
        display = account.map { CodexAccountDisplay.status($0) } ?? .notChecked
    }

    // MARK: Signing in

    /// Codex's session is shared with the CLI, so replacing another account needs a yes first.
    private func askToSignIn() {
        guard !display.isBusy else { return }
        if let account, CodexAccountDisplay.sessionChangeMessage(for: account) != nil {
            accountToReplace = account
        } else {
            signIn(replacing: nil)
        }
    }

    func keepAccount() { accountToReplace = nil }

    /// - Parameter replacing: the account the user agreed to replace.
    func signIn(replacing: CodexAccountStatus?) {
        guard !display.isBusy else { return }
        accountToReplace = nil
        guard !isSessionInUse() else {
            startedByUser = true
            display = .signInFailed(.sessionInUse)
            return
        }
        let current = begin(.signingIn(browserOpened: false), byUser: true)
        let run = runSignIn
        let sessionInUse = isSessionInUse
        let inUse: @Sendable () async -> Bool = { await sessionInUse() }
        let browserOpened: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.browserOpened(current) }
        }
        task = Task { @MainActor [weak self] in
            Self.signInsUnderWay += 1
            defer {
                Self.signInsUnderWay -= 1
                Self.runsUnderWay -= 1
            }
            let outcome = try? await run(replacing, inUse, browserOpened)
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.task = nil
            switch outcome {
            case let .account(status)?:
                self.accept(status)
            case let .failed(problem)?:
                // The attempt may have found another account than the one shown before.
                if let known = self.knownStatus() { self.account = known }
                self.display = .signInFailed(problem)
            case nil:
                self.showAccount()
            }
        }
    }

    private func browserOpened(_ attempt: UInt64) {
        guard attempt == generation, display == .signingIn(browserOpened: false) else { return }
        display = .signingIn(browserOpened: true)
    }

    // MARK: Ending

    /// Ends the running check or sign-in, if any, and goes back to the last known status; a late result is
    /// ignored.
    private func stop() {
        guard display.isBusy else { return }
        generation &+= 1
        task?.cancel()
        task = nil
        // Not a result: nothing to announce.
        startedByUser = false
        showAccount()
    }

    /// nil after a change: the account ended (`CodexAccountTracker.endAccount`) and none is known yet, so an
    /// earlier confirmation no longer holds.
    private func showKnownStatus() {
        let status = knownStatus()
        let isNew = status != account
        account = status
        // A running check or sign-in reports its own result; this is what a cancellation goes back to.
        if display.isBusy {
            changedMeanwhile = true
            return
        }
        // Why a sign-in failed stays readable until something else is learned.
        if case .signInFailed = display, !isNew { return }
        display = status.map { CodexAccountDisplay.status($0) } ?? .notChecked
    }
}

/// Tells whether the window this view sits in is open. Other windows don't matter.
struct CodexHostWindowObserver: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) { view.onChange = onChange }

    final class ObserverView: NSView {
        var onChange: (Bool) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
                // A window that opens becomes key, or (while another app is active) only visible.
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
                    center.addObserver(self, selector: #selector(windowMayHaveOpened), name: name, object: window)
                }
            }
            // Later: SwiftUI may be in the middle of an update.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onChange(self.window?.isVisible ?? false)
            }
        }

        @objc private func windowWillClose(_ notification: Notification) { onChange(false) }

        @objc private func windowMayHaveOpened(_ notification: Notification) {
            // Also posted when the window is covered, minimized or just closed.
            if window?.isVisible == true { onChange(true) }
        }
    }
}

/// The account's model list, loaded by the panel around the Codex row.
struct CodexModelList {
    var isLoading = false
    /// Why the last attempt failed, where the panel doesn't say so itself.
    var problem: String?
    var load: @MainActor () -> Void = {}
}

/// The ChatGPT row of the Codex provider: name, account status and the next step on the right, with the
/// explanation underneath. The steps move below the status when they don't fit beside it.
struct CodexAccountStatusView: View {
    let compact: Bool
    /// The Codex CLI page, for installing and updating.
    let helpURL: URL?
    let onUseOpenAIAPI: () -> Void
    /// Loaded once a check or sign-in in this panel confirmed a ChatGPT account.
    let models: CodexModelList

    @StateObject private var status: CodexAccountStatusModel
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.openURL) private var openURL

    @MainActor
    init(compact: Bool, helpURL: URL?, onUseOpenAIAPI: @escaping () -> Void, models: CodexModelList = CodexModelList(),
         isSessionInUse: @escaping @MainActor @Sendable () -> Bool = { false }, model: CodexAccountStatusModel? = nil) {
        self.compact = compact
        self.helpURL = helpURL
        self.onUseOpenAIAPI = onUseOpenAIAPI
        self.models = models
        _status = StateObject(wrappedValue: model ?? CodexAccountStatusModel(isSessionInUse: isSessionInUse))
    }

    private var display: CodexAccountDisplay { status.display }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    heading(wraps: false)
                    Spacer(minLength: 8)
                    HStack(spacing: 8) { actionButtons }
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading(wraps: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { actionButtons }
                        VStack(alignment: .leading, spacing: 6) { actionButtons }
                    }
                }
            }
            Text(display.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let command = display.signInCommand {
                UICommandSnippet(command: command)
            }
            if display.isReady, let problem = models.problem, !models.isLoading { modelListProblem(problem) }
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(compact ? Color.primary.opacity(0.05) : SettingsTheme.well)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(compact ? Color.primary.opacity(0.08) : SettingsTheme.hairline)
                )
        )
        .accessibilityElement(children: .contain)
        .background(CodexHostWindowObserver { status.setWindowOpen($0) })
        .onAppear { status.setInHierarchy(true) }
        .onDisappear { status.setInHierarchy(false) }
        .onChange(of: status.display) { old, new in
            guard status.startedByUser, new.isWorthAnnouncing(after: old) else { return }
            AccessibilityNotification.Announcement("\(new.title). \(new.detail)").post()
        }
        .onChange(of: status.signInsCompleted) { _, _ in models.load() }
        .confirmationDialog(l10n.tr("codex.login.replace.title"), isPresented: asksToReplace, titleVisibility: .visible,
                            presenting: status.accountToReplace) { account in
            Button(l10n.tr("codex.login.replace.confirm")) { status.signIn(replacing: account) }
            Button(l10n.tr("codex.status.cancel"), role: .cancel) {}
        } message: { account in
            Text(CodexAccountDisplay.sessionChangeMessage(for: account) ?? "")
        }
    }

    private var asksToReplace: Binding<Bool> {
        Binding(get: { status.accountToReplace != nil }, set: { if !$0 { status.keepAccount() } })
    }

    private func modelListProblem(_ problem: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(problem)
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsBadgeTone.warning.foreground)
                .fixedSize(horizontal: false, vertical: true)
            Button(l10n.tr("provider.ui.refresh_models")) { models.load() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }

    private func heading(wraps: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if display.isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: display.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(display.tone.foreground)
                }
            }
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.tr("codex.status.account_name"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(display.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(display.tone.foreground)
            }
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: !wraps, vertical: true)
            .accessibilityElement(children: .combine)
        }
    }

    private var actionButtons: some View {
        // By position: a button that turns into "Cancel" keeps the keyboard focus.
        ForEach(Array(display.actions.enumerated()), id: \.offset) { index, action in
            Group {
                if index == 0, display.leadsToFix {
                    button(action).buttonStyle(.borderedProminent).tint(Color.uiAccent)
                } else {
                    button(action).buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
            .fixedSize()
        }
    }

    private func button(_ action: CodexAccountAction) -> some View {
        Button(action.title) { perform(action) }
            .disabled((action == .install || action == .update) && helpURL == nil)
    }

    private func perform(_ action: CodexAccountAction) {
        // "Cancel" takes the place of the button that was just pressed: a double click isn't a cancellation.
        if action == .cancel, let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
        switch action {
        case .check, .checkAgain, .signIn, .cancel: status.perform(action)
        case .install, .update: if let helpURL { openURL(helpURL) }
        case .useOpenAIAPI: onUseOpenAIAPI()
        }
    }
}

extension CodexAccountDisplay {
    var tone: SettingsBadgeTone {
        switch self {
        case .notChecked, .checking, .signingIn: return .neutral
        case .status(.chatGPT): return .positive
        case .status, .signInFailed: return .warning
        }
    }

    /// Whether the first step gets the accent: not while something runs, nor once everything works.
    var leadsToFix: Bool { !isBusy && !isReady }

    /// A result, or the moment the user has to go on in the browser.
    func isWorthAnnouncing(after old: CodexAccountDisplay) -> Bool {
        if self == .signingIn(browserOpened: true) { return true }
        if case .signInFailed = self { return true }
        return old.isBusy && !isBusy
    }

    var symbol: String {
        switch self {
        case .notChecked, .checking, .signingIn: return "person.crop.circle"
        case .signInFailed(.updateRequired): return "arrow.down.circle"
        case .signInFailed: return "person.crop.circle.badge.exclamationmark"
        case let .status(status):
            switch status {
            case .chatGPT: return "checkmark.circle.fill"
            case .notInstalled, .updateRequired: return "arrow.down.circle"
            case .signedOut, .otherAccount: return "person.crop.circle.badge.exclamationmark"
            case .apiKey: return "key.fill"
            case .programFailed, .configurationRejected, .unavailable: return "exclamationmark.triangle.fill"
            }
        }
    }
}
