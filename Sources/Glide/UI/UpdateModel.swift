import Foundation
import GlideCore

/// What the update window, the menu line and Settings show. `UpdateCoordinator` fills it; the views only read it and
/// call back.
@MainActor
final class UpdateModel: ObservableObject {
    enum Check: Equatable {
        case idle, checking
        /// The answer to "Check now", until something else happens.
        case answered(UpdateCheckResult)
    }

    let installed: UpdateVersion

    @Published var state: UpdateState = .none
    @Published var check: Check = .idle
    /// False once this package was refused, also after another check (`Updater.offersBrowser`).
    @Published var offersBrowser = true
    /// Why a restart has to wait now; nil when it doesn't, and in every state but `ready`.
    @Published var waitingFor: UpdateBlocker?
    /// The bar shows a conversation, which a restart ends.
    @Published var endsConversation = false
    /// Tab went to another control than the highlighted button. Only the window's Return asks.
    var isFocusElsewhere = false

    var onDownload: () -> Void = {}
    var onCancel: () -> Void = {}
    var onRestart: () -> Void = {}
    var onLater: () -> Void = {}
    var onBrowser: () -> Void = {}
    var onChanges: () -> Void = {}
    var onCheck: () -> Void = {}
    var onShowWindow: () -> Void = {}
    /// The height the window's content needs.
    var onHeight: (CGFloat) -> Void = { _ in }

    init(installed: UpdateVersion) { self.installed = installed }

    /// Whether the window leads to the file or its page: not when this package was refused.
    var showsBrowser: Bool {
        if case let .failed(_, failure) = state, !failure.leadsToBrowser { return false }
        return offersBrowser
    }

    /// What Return and the highlighted button do now.
    var primaryAction: (() -> Void)? {
        switch state {
        case .none, .downloading, .installing: nil
        case .available: onDownload
        case .ready: waitingFor == nil ? onRestart : nil
        case let .failed(_, failure): failure.canRetry ? onDownload : showsBrowser ? onBrowser : nil
        }
    }
}

// MARK: - Words

extension UpdateFailure {
    /// Whether trying again may end differently. Where this copy sits won't change by itself.
    var canRetry: Bool {
        switch self {
        case .download, .package, .install, .cannotReplace(.notEnoughSpace), .cannotReplace(.anotherCopyRunning): true
        case .cannotReplace: false
        }
    }

    /// A package that was refused is never offered by hand either: the browser would fetch the same file.
    var leadsToBrowser: Bool { if case .package = self { false } else { true } }

    var message: String {
        let key: String = switch self {
        case .download: "update.failed.download"
        case .package: "update.failed.package"
        case .install: "update.failed.install"
        case let .cannotReplace(blocker):
            switch blocker {
            case .notReleaseBuild, .notAnApp, .unsupportedVolume: "update.failed.this_copy"
            case .translocated, .readOnlyVolume: "update.failed.move"
            case .notWritable: "update.failed.not_writable"
            case .notEnoughSpace: "update.failed.space"
            case .anotherCopyRunning: "update.failed.another_copy"
            case .changedOnDisk: "update.failed.changed"
            }
        }
        return L10n.tr(key)
    }
}

extension UpdateState {
    /// The line in the menu, from the state alone. nil when there is nothing to say.
    var menuTitle: String? {
        switch self {
        case .none: nil
        case let .available(update): L10n.format("update.menu.available", update.displayVersion)
        case let .downloading(_, progress):
            progress < 1 ? L10n.format("update.menu.downloading", Self.percent(progress)) : L10n.tr("update.verifying")
        case .ready: L10n.tr("update.menu.ready")
        case .installing: L10n.tr("update.menu.installing")
        case .failed: L10n.tr("update.menu.failed")
        }
    }

    /// The window's headline, also what VoiceOver says when the window opens by itself.
    var title: String {
        switch self {
        case .none, .available: L10n.tr("update.title.available")
        case let .downloading(_, progress): L10n.tr(progress < 1 ? "update.title.downloading" : "update.title.verifying")
        case .ready: L10n.tr("update.title.ready")
        case .installing: L10n.tr("update.title.installing")
        case .failed: L10n.tr("update.title.failed")
        }
    }

    /// "42": whole percents, and 100 only when everything is here.
    static func percent(_ progress: Double) -> String { String(Int(min(1, max(0, progress)) * 100)) }
}

extension UpdateManifest {
    /// At most three points, in the app's language.
    var shownNotes: [String] { Array((L10n.currentLanguage == .polish ? notes.pl : notes.en).prefix(3)) }
    var systemText: String { minimumSystemVersion.map(String.init).joined(separator: ".") }
}

extension UpdateModel {
    /// Settings: how the last check ended or where the update is now. nil before anything is known.
    var statusText: String? {
        switch check {
        case .checking: return L10n.tr("update.status.checking")
        case .answered(.failed): return L10n.tr("update.status.check_failed")
        case let .answered(.needsNewerSystem(update)):
            return L10n.format("update.status.needs_system", update.displayVersion, update.systemText)
        case .answered(.upToDate), .answered(.available), .idle: break
        }
        switch state {
        case .none: return check == .answered(.upToDate) ? L10n.tr("update.status.up_to_date") : nil
        case let .available(update): return L10n.format("update.status.available", update.displayVersion)
        case let .downloading(update, progress):
            guard progress < 1 else { return L10n.tr("update.verifying") }
            return L10n.format("update.status.downloading", update.displayVersion, UpdateState.percent(progress))
        case let .ready(update): return L10n.format("update.status.ready", update.displayVersion)
        case .installing: return L10n.tr("update.menu.installing")
        case let .failed(update, _): return L10n.format("update.status.failed", update.displayVersion)
        }
    }
}
