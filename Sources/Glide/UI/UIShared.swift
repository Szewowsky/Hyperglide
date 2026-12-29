import AppKit
import SwiftUI
import GlideCore

// Shared pieces for Glide's windows: editing shortcuts, permission polling, Claude Code
// status, and small reusable SwiftUI views. Everything here is prefixed `UI` to stay clear
// of other components in the module.

extension NSAppearance {
    /// Whether this appearance is a dark one (for colors that differ between light and dark).
    var uiIsDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

// MARK: - Editing shortcuts

/// Cut/copy/paste/select-all/undo for windows of an accessory app, which may have no Edit
/// menu to supply those key equivalents.
@MainActor
enum UIEditingShortcuts {
    static func perform(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let action: Selector?
        if flags == .command {
            switch key {
            case "x": action = #selector(NSText.cut(_:))
            case "c": action = #selector(NSText.copy(_:))
            case "v": action = #selector(NSText.paste(_:))
            case "a": action = #selector(NSText.selectAll(_:))
            case "z": action = Selector(("undo:"))
            default: action = nil
            }
        } else if flags == [.command, .shift], key == "z" {
            action = Selector(("redo:"))
        } else {
            action = nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: nil)
    }
}

// MARK: - Glide's own input

/// Recognizes keyboard and mouse events Glide posted itself (stamped with
/// `SyntheticInput.eventTag`). Glide's windows drop them: the agent must never type into,
/// submit, approve or click its own panel or settings, whichever window is key or under the pointer.
@MainActor
enum UISyntheticInputFilter {
    static func isSynthetic(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged,
             .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
            return event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
        default:
            return false
        }
    }
}

// MARK: - Agent pointer

/// The overlay announces every point the agent's pointer heads for (the executor moves the cursor
/// badge there before it clicks, drags or scrolls), so the command panel can let those clicks
/// through to the app below it. Posted synchronously on the main thread.
enum UIAgentPointer {
    static let willMoveNotification = Notification.Name("app.hyperglide.ui.agentPointerWillMove")

    static func postWillMove(to point: CGPoint, duration: TimeInterval) {
        NotificationCenter.default.post(name: willMoveNotification, object: nil, userInfo: [
            "point": NSValue(point: point),
            "duration": duration,
        ])
    }

    /// The target (Quartz global) and glide duration of a `willMoveNotification`.
    static func move(from notification: Notification) -> (point: CGPoint, duration: TimeInterval)? {
        guard let value = notification.userInfo?["point"] as? NSValue else { return nil }
        return (value.pointValue, notification.userInfo?["duration"] as? TimeInterval ?? 0)
    }
}

// MARK: - Activation

/// Hands activation back to the app the user was working in. Settings, onboarding and a normal
/// launch can leave Glide active; while it is, every keystroke (the agent's included) goes to
/// Glide instead of the app the agent operates (the same app perception targets).
@MainActor
enum UIActivation {
    private static let ownPID = ProcessInfo.processInfo.processIdentifier
    private static var lastExternalApp: NSRunningApplication?
    private static var observer: NSObjectProtocol?

    /// Starts remembering the most recently activated app that isn't Glide. Idempotent.
    static func startTracking() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { UIActivation.remember(app) }
        }
        remember(NSWorkspace.shared.frontmostApplication)
    }

    private static func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ownPID else { return }
        lastExternalApp = app
    }

    /// If Glide is the active app, activates the last other app (Finder if none is known).
    static func yieldToPreviousApp() {
        guard NSApp.isActive else { return }
        let previous = lastExternalApp.flatMap { $0.isTerminated ? nil : $0 }
            ?? NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        guard let previous else {
            NSApp.deactivate()
            return
        }
        NSApp.yieldActivation(to: previous)
        previous.activate()
    }
}

extension NSWindow {
    /// Debug (`--panel-snapshot`): renders the content view to a PNG and describes its size.
    func uiDebugSnapshot(to url: URL) -> String {
        guard let view = contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no content view" }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: rep)
        // The content may be transparent (the window draws its background): put it on that background,
        // or light text on a transparent PNG is invisible.
        var background = NSColor.windowBackgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // Resolve the dynamic color for this window's light/dark appearance.
            background = (backgroundColor ?? .windowBackgroundColor).usingColorSpace(.sRGB) ?? .gray
        }
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        background.setFill()
        NSRect(origin: .zero, size: view.bounds.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: view.bounds.size), from: .zero, operation: .sourceOver,
                 fraction: 1, respectFlipped: false, hints: nil)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let flattened = NSBitmapImageRep(data: tiff),
              let png = flattened.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
            return "could not write \(url.path)"
        }
        return "window \(frame) view \(view.bounds)"
    }
}

/// A standard titled window that supports editing shortcuts and ⌘W without an app menu.
class UIEditableWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if UISyntheticInputFilter.isSynthetic(event) { return true }
        if super.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "q", let onQuit = UIQuitAction.handler {
            if !event.isARepeat { onQuit() }
            return true
        }
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w", styleMask.contains(.closable) {
            performClose(nil)
            return true
        }
        return UIEditingShortcuts.perform(event)
    }
}

// MARK: - Permissions

/// Polls TCC permission states once a second while active (TCC posts no change notifications).
@MainActor
final class UIPermissionMonitor: ObservableObject {
    @Published private(set) var states: [PermissionKind: PermissionState] = [:]
    @Published private(set) var accessStatuses: [PermissionKind: PermissionAccessStatus] = [:]
    @Published private(set) var requesting: Set<PermissionKind> = []

    let permissions: PermissionsProviding
    private var pollTask: Task<Void, Never>?

    init(permissions: PermissionsProviding) {
        self.permissions = permissions
        refresh()
    }

    var osVersion: PermissionOSVersion { permissions.osVersion }

    func state(_ kind: PermissionKind) -> PermissionState { states[kind] ?? .notDetermined }

    func accessStatus(_ kind: PermissionKind) -> PermissionAccessStatus {
        accessStatuses[kind] ?? permissions.accessStatus(kind)
    }

    func settingsWindowFrame() -> CGRect? { permissions.settingsWindowFrame() }
    func isSystemSettingsRunning() -> Bool { permissions.isSystemSettingsRunning() }
    func appBundleURL() -> URL? { permissions.appBundleURL() }
    func appBundleInstallState() -> PermissionBundleInstallState { permissions.appBundleInstallState() }
    func relaunchApp() throws { try permissions.relaunchApp() }

    func refresh() {
        var nextStates: [PermissionKind: PermissionState] = [:]
        var nextAccess: [PermissionKind: PermissionAccessStatus] = [:]
        let version = permissions.osVersion
        for kind in PermissionKind.allCases {
            let currentState = permissions.state(kind)
            nextStates[kind] = currentState
            nextAccess[kind] = PermissionAccessStatus.from(kind: kind, state: currentState, osVersion: version)
        }
        if nextStates != states { states = nextStates }
        if nextAccess != accessStatuses { accessStatuses = nextAccess }
    }

    /// Starts or stops the 1 s polling loop (call with the owning window's visibility).
    func setActive(_ active: Bool) {
        if active {
            refresh()
            guard pollTask == nil else { return }
            pollTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    self?.refresh()
                }
            }
        } else {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    func request(_ kind: PermissionKind) {
        guard !requesting.contains(kind) else { return }
        requesting.insert(kind)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.permissions.request(kind)
            self.requesting.remove(kind)
            self.refresh()
        }
    }

    /// Requests several permissions one after another (e.g. microphone, then speech).
    func requestInOrder(_ kinds: [PermissionKind]) {
        let pending = kinds.filter { state($0) != .granted && !requesting.contains($0) }
        guard !pending.isEmpty else { return }
        requesting.formUnion(pending)
        Task { @MainActor [weak self] in
            for kind in pending {
                guard let self else { return }
                _ = await self.permissions.request(kind)
                self.requesting.remove(kind)
                self.refresh()
            }
        }
    }

    func openSystemSettings(_ kind: PermissionKind) {
        permissions.openSystemSettings(kind)
    }
}

// MARK: - Claude Code status

/// Fetches `ClaudeStatus` on demand, for one path at a time; a newer check supersedes one in flight.
///
/// A result belongs to the path it was checked for (`checkedPath`): only a finished check of the path being edited
/// (`currentPath`, set by the window's state) is shown or makes it ready. Views: `recheck()` is a check nobody asked
/// for (a window or card opening, Return in the field) and runs only where `mayCheckWithoutAsking` allows (the saved
/// path); the Re-check button calls `recheckAsked()`. `needsAskedCheck`: only Re-check will check the path typed.
@MainActor
final class UIClaudeStatusModel: ObservableObject {
    @Published private(set) var status: ClaudeStatus?
    @Published private(set) var isChecking = false
    /// The path `status` belongs to (`normalized`, "" = found automatically); nil without a result.
    @Published private(set) var checkedPath: String?

    var currentPath: @MainActor () -> String = { "" }
    var mayCheckWithoutAsking: @MainActor (String) -> Bool = { _ in true }

    private let check: (String) async -> ClaudeStatus
    private var task: Task<Void, Never>?
    private var checkingPath: String?
    /// Only the check started last may store its result, whatever a dropped one answers later.
    private var generation: UInt64 = 0

    /// A check that doesn't look at the path (test doubles, previews).
    init(fetch: @escaping () async -> ClaudeStatus) {
        self.check = { _ in await fetch() }
    }

    init(check: @escaping (String) async -> ClaudeStatus) {
        self.check = check
    }

    nonisolated static func normalized(_ path: String) -> String {
        path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var path: String { Self.normalized(currentPath()) }

    var currentStatus: ClaudeStatus? { status(for: currentPath()) }

    func status(for path: String) -> ClaudeStatus? {
        guard let status, checkedPath == Self.normalized(path) else { return nil }
        return status
    }

    var isReady: Bool { isReady(for: currentPath()) }

    func isReady(for path: String) -> Bool {
        guard !isChecking, let status = status(for: path) else { return false }
        return status.isInstalled && status.loggedIn
    }

    var needsAskedCheck: Bool {
        !isChecking && currentStatus == nil && !mayCheckWithoutAsking(path)
    }

    func recheck() {
        let path = self.path
        guard mayCheckWithoutAsking(path) else { return } // A path just typed never runs in the background.
        start(path)
    }

    func recheckAsked() {
        start(path)
    }

    /// The path being edited changed: what belongs to another path goes, its check stops, nothing new starts.
    func pathDidChange() {
        let path = self.path
        if isChecking ? checkingPath == path : checkedPath == path { return }
        reset()
    }

    /// Stops this model's own check, if one runs (another card or service, Skip, discard); a finished result stays.
    func cancelCheck() {
        if isChecking { reset() }
    }

    /// Drops the result and stops this model's own check (section switch, window closing).
    func reset() {
        generation &+= 1
        task?.cancel()
        task = nil
        checkingPath = nil
        if isChecking { isChecking = false }
        if status != nil { status = nil }
        if checkedPath != nil { checkedPath = nil }
    }

    private func start(_ path: String) {
        reset() // The previous answer isn't shown, or counted, while the new one is awaited.
        let ticket = generation
        checkingPath = path
        isChecking = true
        task = Task { @MainActor [weak self] in
            // Stopped, superseded or another path before it began: nothing is looked up or run.
            guard !Task.isCancelled, self?.generation == ticket, self?.path == path, let check = self?.check else {
                self?.settle(ticket, path: path, with: nil)
                return
            }
            let result = await check(path)
            self?.settle(ticket, path: path, with: Task.isCancelled ? nil : result)
        }
    }

    /// Ends the check `ticket` started while it is still this model's own: never left shown as running, and a
    /// result kept only while the path being edited is still the one it was started for (read live: another
    /// window's change may not have reached `pathDidChange` yet).
    private func settle(_ ticket: UInt64, path: String, with result: ClaudeStatus?) {
        guard generation == ticket else { return } // A newer check, or a reset, owns the state.
        let samePath = self.path == path
        task = nil
        checkingPath = nil
        isChecking = false
        guard let result, samePath else { return }
        status = result
        checkedPath = path
    }

    /// The version as shown: digits and dots with an optional short suffix, never other text from `--version`.
    static func displayVersion(_ status: ClaudeStatus) -> String? {
        guard let version = status.version, version.count <= 32,
              version.range(of: #"^\d+(\.\d+){0,3}([-+][0-9A-Za-z.]{1,16})?$"#, options: .regularExpression) != nil
        else { return nil }
        return version
    }

    /// The sign-in as shown: a known kind only, never a method name the CLI reported.
    static func signInSummary(_ status: ClaudeStatus) -> String {
        let method = (status.authMethod ?? "").lowercased()
        if method.contains("claude.ai") || method.contains("claudeai") || method.contains("oauth")
            || method.contains("subscription") {
            return L10n.tr("claude.signin.claude_ai")
        }
        if method.contains("api") { return L10n.tr("claude.signin.api_key") }
        if method.contains("console") { return L10n.tr("claude.signin.console") }
        return L10n.tr("settings.claude.signed_in")
    }
}

// MARK: - Views

/// A command in monospace with a copy button.
struct UICommandSnippet: View {
    let command: String
    var lineLimit: Int? = 1
    var copyLabel: String? = nil
    var copyText: @MainActor (String) -> Void = SettingsCommandClipboard.writeToPasteboard
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 6) {
            Text(command)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit == nil)
            let button = Button {
                copyText(command)
                copied = true
                resetTask?.cancel()
                resetTask = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(copied ? l10n.tr("ui.copied") : (copyLabel ?? l10n.format("ui.copy_named", command)))
            if let copyLabel {
                button.inWindowHint(copied ? l10n.tr("ui.copied") : copyLabel)
            } else {
                button.help(copied ? l10n.tr("ui.copied") : l10n.tr("ui.copy_command"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}

/// A permission's state with Grant / Open System Settings actions.
struct UIPermissionRow: View {
    let title: String
    let detail: String
    let state: PermissionState
    let isRequesting: Bool
    var neutralStatusText: String? = nil
    let onGrant: () -> Void
    let onOpenSettings: () -> Void
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            UIStateIcon(state: state, neutralLabel: neutralStatusText)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if state == .granted {
                Text(l10n.tr("permission.status.granted")).font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    Button(l10n.tr("permission.action.open_settings"), action: onOpenSettings)
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    Button(action: onGrant) {
                        if isRequesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(l10n.tr("permission.action.grant"))
                        }
                    }
                    .disabled(isRequesting)
                }
            }
        }
    }
}

/// Granted (green check), denied (red), or pending (hollow circle).
struct UIStateIcon: View {
    let state: PermissionState
    var neutralLabel: String? = nil
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        Group {
            if neutralLabel != nil && state != .granted {
                Image(systemName: "arrow.clockwise.circle").foregroundStyle(.secondary)
            } else {
                switch state {
                case .granted:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .denied:
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                case .notDetermined:
                    Image(systemName: "circle").foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 15))
        .frame(width: 18)
        .accessibilityLabel(neutralLabel ?? l10n.tr(state == .granted ? "permission.status.granted" : state == .denied ? "permission.status.denied" : "permission.status.not_determined"))
    }
}

extension PermissionState {
    /// The combined state of several permissions (granted only when all are).
    static func uiCombined(_ states: [PermissionState]) -> PermissionState {
        if states.allSatisfy({ $0 == .granted }) { return .granted }
        if states.contains(.denied) { return .denied }
        return .notDetermined
    }
}
