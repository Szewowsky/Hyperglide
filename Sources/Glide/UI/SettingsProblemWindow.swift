import AppKit
import GlideCore
import SwiftUI

/// The app when its settings can't be read: one window and nothing else. It never creates `AppSettings`, the key store,
/// the menu bar icon or a shortcut.
@MainActor
final class SettingsProblemDelegate: NSObject, NSApplicationDelegate {
    private let window: SettingsProblemWindowController

    init(problem: SettingsProblem, settingsGuard: SettingsGuard?) {
        window = SettingsProblemWindowController(
            problem: problem,
            newSettings: { settingsGuard?.startWithNewSettings() ?? .lookAgain },
            keepPrevious: { settingsGuard?.keepPreviousSettings() ?? .lookAgain },
            confirmSave: { settingsGuard?.confirmSave($0) ?? .waiting }
        )
        super.init()
        window.takeQuitShortcut()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.show(takesKeyboard: !AppLaunchContext.isLaunchedAsLoginItem())
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.show(takesKeyboard: true)
        return true
    }
}

@MainActor
final class SettingsProblemModel: ObservableObject {
    enum Stage: Equatable {
        case problem
        /// Waiting for macOS to flush the settings to the plist file on disk.
        case saving
        /// macOS didn't take the new settings: the next launch asks what to do.
        case notAccepted
        /// New settings are saved on disk, but the app couldn't start itself again.
        case ready
        /// Previous settings were kept with stricter privacy on disk, but the app couldn't start itself again.
        case keptPrevious

        var isFinished: Bool { self == .ready || self == .keptPrevious }
    }

    let problem: SettingsProblem
    @Published var stage = Stage.problem
    /// What just failed, under the text.
    @Published var error: String?

    init(problem: SettingsProblem) { self.problem = problem }
}

@MainActor
final class SettingsProblemWindowController: NSObject, NSWindowDelegate {
    let model: SettingsProblemModel
    let window: UIEditableWindow

    /// Asks before new settings and answers once.
    typealias Question = @MainActor (_ window: NSWindow, _ isEarlierName: Bool, _ answer: @escaping (Bool) -> Void) -> Void

    private let newSettings: @MainActor () -> SettingsGuard.NewSettings
    private let keepPrevious: @MainActor () -> SettingsGuard.NewSettings
    private let confirmSave: @MainActor (SettingsGuard.PendingSave) -> SettingsGuard.SaveConfirmation
    private let relaunch: @MainActor () throws -> Void
    private let quit: @MainActor () -> Void
    private let reveal: @MainActor (URL) -> Void
    private let confirm: Question
    private let announce: @MainActor (String) -> Void
    private let pollInterval: TimeInterval
    private let saveTimeout: TimeInterval
    private let uptime: @MainActor () -> TimeInterval
    private let sleep: @MainActor (TimeInterval) async -> Void
    private var saveTask: Task<Void, Never>?

    init(problem: SettingsProblem,
         newSettings: @escaping @MainActor () -> SettingsGuard.NewSettings,
         keepPrevious: @escaping @MainActor () -> SettingsGuard.NewSettings = { .lookAgain },
         confirmSave: @escaping @MainActor (SettingsGuard.PendingSave) -> SettingsGuard.SaveConfirmation = { _ in .confirmed },
         relaunch: @escaping @MainActor () throws -> Void = { try AppRelauncher.start(Bundle.main.bundleURL) },
         quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
         reveal: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         confirm: @escaping Question = SettingsProblemWindowController.ask,
         announce: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() },
         pollInterval: TimeInterval = 0.5,
         saveTimeout: TimeInterval = 30,
         uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        model = SettingsProblemModel(problem: problem)
        self.newSettings = newSettings
        self.keepPrevious = keepPrevious
        self.confirmSave = confirmSave
        self.relaunch = relaunch
        self.quit = quit
        self.reveal = reveal
        self.confirm = confirm
        self.announce = announce
        self.pollInterval = pollInterval
        self.saveTimeout = saveTimeout
        self.uptime = uptime
        self.sleep = sleep
        window = UIEditableWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsProblemView.width, height: 260),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: true)
        super.init()

        window.title = Brand.name
        window.isReleasedWhenClosed = false
        // No autosaved frame and no saved state: this window writes nothing.
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titlebarAppearsTransparent = true
        let host = NSHostingView(rootView: SettingsProblemView(
            model: model,
            onCopy: { [weak self] in self?.showCopy() },
            onNewSettings: { [weak self] in self?.askForNewSettings() },
            onKeepPrevious: { [weak self] in self?.keepPreviousSettings() },
            onClose: { [weak self] in self?.window.close() },
            onRetry: { [weak self] in self?.startAgain() },
            onHeight: { [weak self] in self?.fit($0) }).followsLook())
        host.sizingOptions = []
        window.contentView = host
        window.delegate = self
        UIActivation.startTracking()
    }

    deinit {
        saveTask?.cancel()
    }

    /// Without the keyboard when the app started with the Mac: the user may be typing elsewhere.
    func show(takesKeyboard: Bool) {
        if !window.isVisible {
            window.contentView?.layoutSubtreeIfNeeded()
            window.center()
        }
        if takesKeyboard {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
    }

    /// ⌘Q does what Close does: this window comes up before the menu-bar icon and its menu.
    func takeQuitShortcut() {
        UIQuitAction.handler = { [weak self] in self?.window.close() }
    }

    func windowWillClose(_ notification: Notification) {
        saveTask?.cancel()
        saveTask = nil
        UIActivation.yieldToPreviousApp()
        quit()
    }

    // MARK: Buttons

    func showCopy() {
        if let copy = model.problem.copy { reveal(copy) }
    }

    /// A new process asks macOS again; this one could keep getting the same answer.
    func startAgain() {
        do {
            try relaunch()
            quit()
        } catch {
            if !model.stage.isFinished { setError(L10n.tr("settings_problem.error.relaunch")) }
        }
    }

    func askForNewSettings() {
        guard model.stage == .problem, model.problem.offersNewSettings, window.attachedSheet == nil else { return }
        confirm(window, model.problem.isEarlierName) { [weak self] agreed in
            if agreed { self?.startWithNewSettings() }
        }
    }

    func keepPreviousSettings() {
        guard model.stage == .problem, model.problem.kind == .newSettingsLost,
              model.problem.copy != nil, window.attachedSheet == nil else { return }
        model.error = nil
        switch keepPrevious() {
        case let .waiting(pending):
            waitForDisk(pending, targetStage: .keptPrevious)
        case .lookAgain:
            startAgain()
        case .noCopy:
            reportNoCopy()
        case .noNote:
            setError(L10n.tr("settings_problem.error.note"))
        case .notAccepted:
            setStage(.notAccepted)
        }
    }

    private func startWithNewSettings() {
        model.error = nil
        switch newSettings() {
        case let .waiting(pending):
            waitForDisk(pending, targetStage: .ready)
        case .lookAgain:
            startAgain()
        case .noCopy:
            reportNoCopy()
        case .noNote:
            setError(L10n.tr("settings_problem.error.note"))
        case .notAccepted:
            setStage(.notAccepted)
        }
    }

    /// Waits for `saveTask` to finish (used by tests to drive disk confirmation deterministically).
    func waitForSaveCompletion() async {
        await saveTask?.value
    }

    private func waitForDisk(_ pending: SettingsGuard.PendingSave, targetStage: SettingsProblemModel.Stage) {
        saveTask?.cancel()
        setStage(.saving)
        saveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = self.uptime() + self.saveTimeout
            while !Task.isCancelled {
                switch self.confirmSave(pending) {
                case .confirmed:
                    self.saveTask = nil
                    self.finishAndRelaunch(stage: targetStage)
                    return
                case .noNote:
                    self.saveTask = nil
                    self.model.stage = .problem
                    self.setError(L10n.tr("settings_problem.error.note"))
                    return
                case .waiting:
                    if self.uptime() >= deadline {
                        self.saveTask = nil
                        self.setStage(.notAccepted)
                        return
                    }
                    await self.sleep(self.pollInterval)
                }
            }
        }
    }

    private func finishAndRelaunch(stage: SettingsProblemModel.Stage) {
        model.stage = stage
        do {
            try relaunch()
            quit()
        } catch {
            announce(stageAnnouncement(for: stage))
        }
    }

    private func reportNoCopy() {
        if model.problem.copy != nil {
            setError(L10n.tr("settings_problem.error.copy"))
        } else {
            announce(L10n.tr("settings_problem.copy.none"))
        }
    }

    private func setError(_ message: String) {
        guard model.error != message else { return }
        model.error = message
        announce(message)
    }

    private func setStage(_ stage: SettingsProblemModel.Stage) {
        guard model.stage != stage else { return }
        model.stage = stage
        announce(stageAnnouncement(for: stage))
    }

    private func stageAnnouncement(for stage: SettingsProblemModel.Stage) -> String {
        switch stage {
        case .problem: return ""
        case .saving:
            return "\(L10n.tr("settings_problem.saving.title")) \(L10n.tr("settings_problem.saving.text"))"
        case .notAccepted:
            return "\(L10n.tr("settings_problem.not_accepted.title")) \(L10n.tr("settings_problem.not_accepted.text"))"
        case .ready:
            return "\(L10n.tr("settings_problem.ready.title")) \(L10n.tr("settings_problem.ready.text"))"
        case .keptPrevious:
            return "\(L10n.tr("settings_problem.ready.kept.title")) \(L10n.tr("settings_problem.ready.text"))"
        }
    }

    private static func ask(in window: NSWindow, isEarlierName: Bool, answer: @escaping (Bool) -> Void) {
        makeQuestion(isEarlierName: isEarlierName).beginSheetModal(for: window) { answer($0 == .alertSecondButtonReturn) }
    }

    /// Return does nothing here, Esc cancels.
    static func makeQuestion(isEarlierName: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("settings_problem.confirm.title")
        alert.informativeText = isEarlierName ? L10n.tr("settings_problem.confirm.text.earlier") : L10n.tr("settings_problem.confirm.text")
        alert.addButton(withTitle: L10n.tr("settings_problem.confirm.cancel")).keyEquivalent = "\u{1b}"
        let start = alert.addButton(withTitle: L10n.tr("settings_problem.button.new"))
        start.hasDestructiveAction = true
        start.keyEquivalent = ""
        alert.window.appearance = NSAppearance(named: .darkAqua)
        return alert
    }

    private func fit(_ height: CGFloat) {
        guard height > 0, let content = window.contentView, abs(content.frame.height - height) > 0.5 else { return }
        let top = window.frame.maxY
        window.setContentSize(NSSize(width: SettingsProblemView.width, height: ceil(height)))
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }
}

struct SettingsProblemView: View {
    static let width: CGFloat = 480

    @ObservedObject var model: SettingsProblemModel
    let onCopy: () -> Void
    let onNewSettings: () -> Void
    let onKeepPrevious: () -> Void
    let onClose: () -> Void
    let onRetry: () -> Void
    let onHeight: (CGFloat) -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    private var isRelaunchError: Bool {
        model.error == l10n.tr("settings_problem.error.relaunch")
    }

    private var showsCard: Bool {
        guard !model.stage.isFinished, model.stage != .saving else { return false }
        if (model.problem.kind == .newSettingsNotAccepted || model.problem.kind == .cannotWriteNote),
           model.problem.copy == nil {
            return false
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 14) {
                if model.stage == .saving {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: model.stage.isFinished ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 21))
                        .foregroundStyle(model.stage.isFinished ? Color.green : Color.uiNotice)
                        .frame(width: 26)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.system(size: 18, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(SettingsTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                    if !isRelaunchError {
                        Text(detail)
                            .font(.system(size: 13))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                    }
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                            .padding(.top, 4)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showsCard { card }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button(l10n.tr("settings_problem.button.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
                if !model.stage.isFinished, model.stage != .saving, !isRelaunchError {
                    if model.stage == .problem, model.problem.kind == .newSettingsLost {
                        Button(l10n.tr("settings_problem.button.keep_previous"), action: onKeepPrevious)
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                            .tint(Color.uiAccent)
                            .disabled(model.problem.copy == nil)
                    } else {
                        Button(l10n.tr("settings_problem.button.retry"), action: onRetry)
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                            .tint(Color.uiAccent)
                    }
                }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 24)
        .frame(width: Self.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(SettingsTheme.canvas)
        .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(icon: "doc.on.doc", text: copyText) {
                Button(l10n.tr("settings_problem.button.copy"), action: onCopy).disabled(model.problem.copy == nil)
            }
            if model.stage == .problem, model.problem.offersNewSettings {
                Rectangle().fill(SettingsTheme.hairline).frame(height: 1)
                row(icon: "arrow.counterclockwise", text: model.problem.isEarlierName ? l10n.tr("settings_problem.new.earlier") : l10n.tr("settings_problem.new")) {
                    Button(l10n.tr("settings_problem.button.new"), role: .destructive, action: onNewSettings)
                }
            }
        }
        .background(SettingsCardBackground())
    }

    private func row(icon: String, text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(SettingsTheme.well))
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(SettingsTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            button().fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var title: String {
        switch model.stage {
        case .saving: return l10n.tr("settings_problem.saving.title")
        case .notAccepted: return l10n.tr("settings_problem.not_accepted.title")
        case .ready: return l10n.tr("settings_problem.ready.title")
        case .keptPrevious: return l10n.tr("settings_problem.ready.kept.title")
        case .problem: break
        }
        switch model.problem.kind {
        case .newSettingsLost: return l10n.tr("settings_problem.new_lost.title")
        case .newSettingsNotAccepted: return l10n.tr("settings_problem.not_accepted.title")
        case .cannotWriteNote: return l10n.tr("settings_problem.no_note.title")
        case .damaged, .unread: return l10n.tr("settings_problem.title")
        }
    }

    private var detail: String {
        switch model.stage {
        case .saving: return l10n.tr("settings_problem.saving.text")
        case .notAccepted: return l10n.tr("settings_problem.not_accepted.text")
        case .ready, .keptPrevious: return l10n.tr("settings_problem.ready.text")
        case .problem: break
        }
        switch model.problem.kind {
        case .newSettingsLost:
            return l10n.tr("settings_problem.new_lost.text")
        case .newSettingsNotAccepted:
            return l10n.tr("settings_problem.not_accepted.text")
        case .cannotWriteNote:
            return l10n.tr("settings_problem.no_note.text")
        case .damaged:
            return model.problem.isEarlierName ? l10n.tr("settings_problem.damaged.earlier") : l10n.tr("settings_problem.damaged")
        case .unread:
            return model.problem.survivedRestart ? l10n.tr("settings_problem.unread.again") : l10n.tr("settings_problem.unread")
        }
    }

    private var copyText: String {
        guard model.problem.copy != nil else { return l10n.tr("settings_problem.copy.none") }
        return model.problem.copyIsDamaged ? l10n.tr("settings_problem.copy.damaged") : l10n.tr("settings_problem.copy")
    }
}
