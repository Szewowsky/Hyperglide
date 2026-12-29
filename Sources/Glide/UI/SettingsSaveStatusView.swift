import AppKit
import GlideCore
import SwiftUI

/// One shared view for Settings save status: icon, headline, and restart advice.
/// Shown in place of "Autosave" in Settings, ready for the setup wizard, and mirrored in the status item menu.
struct SettingsSaveStatusView: View {
    @ObservedObject var status: SettingsSaveStatus
    var compact: Bool = false
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        if let title = status.title {
            let advice = status.advice
            HStack(alignment: .top, spacing: compact ? 8 : 10) {
                Image(systemName: status.symbolName)
                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                    .foregroundStyle(Color.uiNotice)
                    .frame(width: compact ? 18 : 20, alignment: .center)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.uiNotice)
                        .fixedSize(horizontal: false, vertical: true)
                    if let advice, !advice.isEmpty {
                        Text(advice)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel([title, advice].compactMap { $0 }.joined(separator: ". "))
        }
    }
}

/// Shared ⌘Q handler for Hyperglide's windows (accessory app with no main menu bar).
@MainActor
enum UIQuitAction {
    static var handler: (@MainActor () -> Void)?
}

/// Handles user-initiated quit (Hyperglide menu and ⌘Q). Asks only when settings are in the confirmed save-failed
/// state, never during normal waiting and never for external termination (logout, shutdown, relaunch, update).
@MainActor
struct QuitConfirmationCoordinator {
    let shouldAsk: @MainActor () -> Bool
    let confirm: @MainActor () -> Bool
    /// A form may still read the copy of a picture, and quitting removes it. False when the user stays.
    let settleCopies: @MainActor () -> Bool
    let terminate: @MainActor () -> Void

    init(
        shouldAsk: @escaping @MainActor () -> Bool,
        confirm: @escaping @MainActor () -> Bool = {
            NSApp.activate()
            return QuitConfirmationCoordinator.makeAlert().runModal() == .alertSecondButtonReturn
        },
        settleCopies: @escaping @MainActor () -> Bool = { true },
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.shouldAsk = shouldAsk
        self.confirm = confirm
        self.settleCopies = settleCopies
        self.terminate = terminate
    }

    func requestUserQuit() {
        if shouldAsk(), !confirm() { return }
        // Last, because a yes removes the copies.
        if settleCopies() { terminate() }
    }

    enum Leaving: String { case quit, relaunch }

    /// Quitting: a yes closes the private window, and with it the copies go.
    static func settleCopies(of review: SkillReviewWindow?, confirm: (@MainActor () -> Bool)? = nil) -> Bool {
        guard let review, review.hasOpenHandover else { return true }
        guard mayEndHandover(of: review, by: .quit, confirm: confirm) else { return false }
        review.closeNow()
        return true
    }

    /// Asks when a form may still need a copy, or a file sheet that a skill opened may still wait. Changes nothing by itself: a
    /// restart can still fail after a yes, and what it does end is removed at the next start.
    static func mayEndHandover(of review: SkillReviewWindow?, by leaving: Leaving = .relaunch, confirm: (@MainActor () -> Bool)? = nil) -> Bool {
        guard let review, review.hasOpenHandover else { return true }
        if let confirm { return confirm() }
        NSApp.activate()
        return makeHandoverAlert(leaving, hasCopies: review.keepsCopies).runModal() == .alertSecondButtonReturn
    }

    static func makeHandoverAlert(_ leaving: Leaving, hasCopies: Bool) -> NSAlert {
        makeAlert(title: "skills.file.\(leaving.rawValue).\(hasCopies ? "title" : "sheet_title")",
                  detail: hasCopies ? "skills.file.close.message" : "skills.file.quit.sheet_message",
                  confirm: leaving == .quit ? "settings_save.quit_confirm.quit" : "onboarding.screen.relaunch")
    }

    /// External termination requests (logout, shutdown, another app, TCC relaunch, updater) never prompt.
    static let externalTerminationReply: NSApplication.TerminateReply = .terminateNow

    /// Warning alert matching the app's dark appearance. Esc cancels; Return does not quit accidentally.
    static func makeAlert(title: String = "settings_save.quit_confirm.title", detail: String = "settings_save.quit_confirm.detail",
                          confirm: String = "settings_save.quit_confirm.quit") -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr(title)
        alert.informativeText = L10n.tr(detail)
        alert.addButton(withTitle: L10n.tr("settings_save.quit_confirm.cancel")).keyEquivalent = "\u{1b}"
        let quit = alert.addButton(withTitle: L10n.tr(confirm))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }
}
