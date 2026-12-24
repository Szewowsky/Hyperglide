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
    let terminate: @MainActor () -> Void

    init(
        shouldAsk: @escaping @MainActor () -> Bool,
        confirm: @escaping @MainActor () -> Bool = {
            NSApp.activate()
            return QuitConfirmationCoordinator.makeAlert().runModal() == .alertSecondButtonReturn
        },
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.shouldAsk = shouldAsk
        self.confirm = confirm
        self.terminate = terminate
    }

    func requestUserQuit() {
        guard shouldAsk() else {
            terminate()
            return
        }
        if confirm() {
            terminate()
        }
    }

    /// External termination requests (logout, shutdown, another app, TCC relaunch, updater) never prompt.
    static let externalTerminationReply: NSApplication.TerminateReply = .terminateNow

    /// Warning alert matching the app's dark appearance. Esc cancels; Return does not quit accidentally.
    static func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("settings_save.quit_confirm.title")
        alert.informativeText = L10n.tr("settings_save.quit_confirm.detail")
        alert.addButton(withTitle: L10n.tr("settings_save.quit_confirm.cancel")).keyEquivalent = "\u{1b}"
        let quit = alert.addButton(withTitle: L10n.tr("settings_save.quit_confirm.quit"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.window.appearance = NSAppearance(named: .darkAqua)
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }
}
