import AppKit
import GlideCore
import SwiftUI

/// Pure frame placement for the floating Permission Card in Cocoa global screen coordinates.
/// Places the card beside the System Settings window (right, then left) when room allows;
/// otherwise falls back to a visible screen corner (preferring the corner with least overlap).
enum PermissionCardPlacement {
    static let gap: CGFloat = 14
    static let screenMargin: CGFloat = 16

    enum Side: Equatable {
        case besideRight
        case besideLeft
        case corner
    }

    struct Result: Equatable {
        var frame: CGRect
        var side: Side
    }

    static func frame(
        cardSize: CGSize,
        settingsWindowFrame: CGRect?,
        screens: [CGRect],
        preferredVisible: CGRect
    ) -> Result {
        let visible = targetScreen(for: settingsWindowFrame, in: screens, fallback: preferredVisible)
        let clampedSize = CGSize(
            width: min(cardSize.width, max(120, visible.width - 2 * screenMargin)),
            height: min(cardSize.height, max(120, visible.height - 2 * screenMargin))
        )

        if let settings = settingsWindowFrame, !settings.isNull, settings.width > 0, settings.height > 0 {
            let alignedY = clampY(settings.maxY - clampedSize.height, height: clampedSize.height, in: visible)
            let rightX = settings.maxX + gap
            if rightX + clampedSize.width <= visible.maxX - screenMargin {
                return Result(
                    frame: CGRect(x: rightX, y: alignedY, width: clampedSize.width, height: clampedSize.height),
                    side: .besideRight
                )
            }
            let leftX = settings.minX - gap - clampedSize.width
            if leftX >= visible.minX + screenMargin {
                return Result(
                    frame: CGRect(x: leftX, y: alignedY, width: clampedSize.width, height: clampedSize.height),
                    side: .besideLeft
                )
            }
            // No room on either side: choose the screen corner with the least overlap against System Settings.
            let corners = cornerFrames(size: clampedSize, in: visible)
            let best = corners.min { overlapArea($0, settings) < overlapArea($1, settings) } ?? corners[0]
            return Result(frame: best, side: .corner)
        }

        // System Settings position unknown: top-right corner of the preferred screen.
        let topRight = CGRect(
            x: visible.maxX - screenMargin - clampedSize.width,
            y: visible.maxY - screenMargin - clampedSize.height,
            width: clampedSize.width,
            height: clampedSize.height
        )
        return Result(frame: topRight, side: .corner)
    }

    private static func targetScreen(for settings: CGRect?, in screens: [CGRect], fallback: CGRect) -> CGRect {
        guard let settings, !settings.isNull, !screens.isEmpty else { return fallback }
        let center = CGPoint(x: settings.midX, y: settings.midY)
        if let containing = screens.first(where: { $0.contains(center) }) { return containing }
        return screens.max { overlapArea($0, settings) < overlapArea($1, settings) } ?? fallback
    }

    private static func clampY(_ y: CGFloat, height: CGFloat, in visible: CGRect) -> CGFloat {
        let low = visible.minY + screenMargin
        let high = max(low, visible.maxY - screenMargin - height)
        return min(max(y, low), high)
    }

    private static func cornerFrames(size: CGSize, in visible: CGRect) -> [CGRect] {
        let rightX = visible.maxX - screenMargin - size.width
        let leftX = visible.minX + screenMargin
        let topY = visible.maxY - screenMargin - size.height
        let bottomY = visible.minY + screenMargin
        return [
            CGRect(x: rightX, y: topY, width: size.width, height: size.height),
            CGRect(x: rightX, y: bottomY, width: size.width, height: size.height),
            CGRect(x: leftX, y: topY, width: size.width, height: size.height),
            CGRect(x: leftX, y: bottomY, width: size.width, height: size.height),
        ]
    }

    private static func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        return intersection.width * intersection.height
    }
}

/// Where the Permission Card was launched from (affects standalone reopen copy/action and close button label).
enum PermissionCardContext: Equatable, Sendable {
    case onboarding
    case standalone
}

@MainActor
final class PermissionCardModel: ObservableObject {
    @Published var kind: PermissionKind = .screenRecording
    @Published var osVersion: PermissionOSVersion = .current
    @Published var context: PermissionCardContext = .onboarding
    @Published var appBundleURL: URL?
    @Published var bundleInstallState: PermissionBundleInstallState = .installed
    @Published var isConfirmed = false
    @Published var droppedOutside = false
    @Published var relaunchError: String?

    var onClose: () -> Void = {}
    var onRelaunch: () -> Void = {}
    var onHeightChange: (CGFloat) -> Void = { _ in }
}

/// Single shared floating helper panel that sits beside System Settings (or in a screen corner) on System
/// Settings' Space without stealing keyboard focus, requests omission from screen recordings (`sharingType = .none`),
/// polls at most once per second only while visible (zero timers when closed), and closes automatically when
/// System Settings quits, its window stays absent for 15 seconds (e.g. another Space or minimized), the Mac sleeps,
/// macOS confirms permission, or after 10 minutes at the latest.
@MainActor
final class PermissionCardController {
    nonisolated static let width: CGFloat = 282
    nonisolated static let defaultPollInterval: TimeInterval = 1.0
    nonisolated static let defaultMaxLifetime: TimeInterval = 10 * 60
    nonisolated static let defaultMissingWindowGrace: TimeInterval = 15.0

    let model = PermissionCardModel()
    private let permissions: PermissionsProviding
    private let surface: OrbSurface
    private let offscreen: Bool
    private let screensProvider: @MainActor () -> [CGRect]
    private let preferredVisibleProvider: @MainActor () -> CGRect
    private let confirmDismissDelay: TimeInterval
    let pollInterval: TimeInterval
    private let maxLifetime: TimeInterval
    private let startupGrace: TimeInterval
    private let missingWindowGrace: TimeInterval
    private let now: @MainActor () -> Date
    private let workspaceNotificationCenter: NotificationCenter

    private var pollTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var height: CGFloat = 340
    private var currentPlacement: PermissionCardPlacement.Result?
    private var openedAt: Date?
    private var hasSeenSettingsWindow = false
    private var hasSeenSettingsRunning = false
    private var missingWindowSince: Date?
    private var closeObservers: [UUID: (_ kind: PermissionKind, _ context: PermissionCardContext, _ granted: Bool) -> Void] = [:]

    /// Legacy single close callback (kept alongside multi-observer support for tests).
    var onClose: ((_ kind: PermissionKind, _ granted: Bool) -> Void)?

    var isOpen: Bool { surface.isShown }
    var panelForTesting: OrbPanel { surface.panel }
    var placementForTesting: PermissionCardPlacement.Result? { currentPlacement }
    var hasActiveTimersForTesting: Bool { pollTask != nil || dismissTask != nil }

    init(
        permissions: PermissionsProviding,
        offscreen: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        confirmDismissDelay: TimeInterval = 1.3,
        pollInterval: TimeInterval = PermissionCardController.defaultPollInterval,
        maxLifetime: TimeInterval = PermissionCardController.defaultMaxLifetime,
        startupGrace: TimeInterval = 5.0,
        missingWindowGrace: TimeInterval = PermissionCardController.defaultMissingWindowGrace,
        now: @escaping @MainActor () -> Date = { Date() },
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        screens: (@MainActor () -> [CGRect])? = nil,
        preferredVisible: (@MainActor () -> CGRect)? = nil
    ) {
        self.permissions = permissions
        self.offscreen = offscreen
        self.confirmDismissDelay = confirmDismissDelay
        self.pollInterval = pollInterval
        self.maxLifetime = maxLifetime
        self.startupGrace = startupGrace
        self.missingWindowGrace = missingWindowGrace
        self.now = now
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.screensProvider = screens ?? { NSScreen.screens.map(\.visibleFrame) }
        self.preferredVisibleProvider = preferredVisible ?? {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }

        let host = OrbHostingView(rootView: PermissionCardView(model: model).followsLook())
        host.sizingOptions = []
        surface = OrbSurface(
            content: host,
            size: CGSize(width: Self.width, height: 340),
            offscreen: offscreen,
            hasShadow: true
        )
        let panel = surface.panel
        // Never steals keyboard focus from System Settings; always asks macOS to omit from recordings.
        // Stays on System Settings' Space rather than following the user across all Spaces.
        panel.takesKeyboard = false
        panel.sharingType = .none
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.setAccessibilitySubrole(.dialog)

        model.onClose = { [weak self] in self?.close() }
        model.onHeightChange = { [weak self] measured in self?.fit(measured) }
    }

    deinit {
        pollTask?.cancel()
        dismissTask?.cancel()
        for observer in workspaceObservers {
            workspaceNotificationCenter.removeObserver(observer)
        }
    }

    @discardableResult
    func addCloseObserver(
        _ observer: @escaping (_ kind: PermissionKind, _ context: PermissionCardContext, _ granted: Bool) -> Void
    ) -> UUID {
        let id = UUID()
        closeObservers[id] = observer
        return id
    }

    func removeCloseObserver(_ id: UUID) {
        closeObservers.removeValue(forKey: id)
    }

    /// Shows the single shared card for `kind`. Never opens System Settings on its own; callers open
    /// System Settings explicitly. Never opens when Accessibility is already in `.grantedUnknownScope`
    /// (macOS 27.3+), because `AXIsProcessTrusted()` cannot confirm per-app approval.
    func show(kind: PermissionKind, context: PermissionCardContext, onRelaunch: (() -> Void)? = nil) {
        let initialStatus = permissions.accessStatus(kind)
        if kind == .accessibility && initialStatus == .grantedUnknownScope {
            if isOpen { close() }
            return
        }
        if isOpen {
            let previousKind = model.kind
            let previousContext = model.context
            let previousGranted = permissions.accessStatus(previousKind).isGranted
            if previousKind != kind || previousContext != context {
                notifyClosed(kind: previousKind, context: previousContext, granted: previousGranted)
            }
        }
        dismissTask?.cancel()
        dismissTask = nil
        model.kind = kind
        model.context = context
        model.osVersion = permissions.osVersion
        model.appBundleURL = permissions.appBundleURL()
        model.bundleInstallState = permissions.appBundleInstallState()
        model.droppedOutside = false
        model.relaunchError = nil
        model.isConfirmed = !model.bundleInstallState.needsMoveToApplications && initialStatus.isGranted
        model.onRelaunch = onRelaunch ?? {}

        openedAt = now()
        hasSeenSettingsWindow = false
        hasSeenSettingsRunning = permissions.isSystemSettingsRunning()
        missingWindowSince = nil

        surface.panel.takesKeyboard = false
        surface.panel.sharingType = .none
        surface.panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        surface.panel.setAccessibilityTitle(L10n.tr("permission.card.title"))
        surface.panel.contentView?.layoutSubtreeIfNeeded()
        place(initial: true)
        surface.show(fade: reduceMotion ? 0 : 0.16)
        startWorkspaceObservers()
        if !model.bundleInstallState.needsMoveToApplications {
            startPolling()
            if model.isConfirmed {
                scheduleConfirmedClose()
            }
        }
    }

    func close() {
        stopTimersAndObservers()
        guard isOpen else { return }
        let kind = model.kind
        let context = model.context
        let granted = permissions.accessStatus(kind).isGranted
        openedAt = nil
        hasSeenSettingsWindow = false
        hasSeenSettingsRunning = false
        missingWindowSince = nil
        surface.hide(fade: reduceMotion ? 0 : 0.12)
        notifyClosed(kind: kind, context: context, granted: granted)
    }

    /// Refreshes macOS permission state, System Settings lifetime, and window placement (for 1 s polls and tests).
    func refreshNow() {
        guard isOpen else { return }
        let currentTime = now()
        if let openedAt, currentTime.timeIntervalSince(openedAt) >= maxLifetime {
            close()
            return
        }

        let running = permissions.isSystemSettingsRunning()
        if running {
            hasSeenSettingsRunning = true
        } else if hasSeenSettingsRunning || (openedAt.map { currentTime.timeIntervalSince($0) >= startupGrace } ?? false) {
            close()
            return
        }

        model.osVersion = permissions.osVersion
        model.bundleInstallState = permissions.appBundleInstallState()
        let settingsFrame = permissions.settingsWindowFrame()
        if let settingsFrame {
            hasSeenSettingsWindow = true
            missingWindowSince = nil
            applyPlacement(settingsWindowFrame: settingsFrame)
        } else if hasSeenSettingsWindow {
            // While System Settings is still running (e.g. another Space or minimized), wait up to 15 s
            // for the window to return before closing. Process termination closes immediately above.
            if let since = missingWindowSince {
                if currentTime.timeIntervalSince(since) >= missingWindowGrace {
                    close()
                    return
                }
            } else {
                missingWindowSince = currentTime
            }
        } else if currentPlacement == nil {
            applyPlacement(settingsWindowFrame: nil)
        }

        guard !model.bundleInstallState.needsMoveToApplications else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        if !model.isConfirmed && permissions.accessStatus(model.kind).isGranted {
            model.isConfirmed = true
            scheduleConfirmedClose()
        }
    }

    /// Renders the card offscreen to a PNG file for visual evidence without showing it on the desktop.
    func debugSnapshot(to url: URL) -> String {
        surface.panel.contentView?.layoutSubtreeIfNeeded()
        return surface.panel.uiDebugSnapshot(to: url)
    }

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func notifyClosed(kind: PermissionKind, context: PermissionCardContext, granted: Bool) {
        onClose?(kind, granted)
        for observer in closeObservers.values {
            observer(kind, context, granted)
        }
    }

    private func stopTimersAndObservers() {
        pollTask?.cancel()
        pollTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        for observer in workspaceObservers {
            workspaceNotificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func startWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }
        let terminateObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let terminatedID = app?.bundleIdentifier ?? (notification.userInfo?["bundleIdentifier"] as? String)
            guard terminatedID == SystemSettingsWindowLocator.bundleID else { return }
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        let sleepObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        workspaceObservers = [terminateObserver, sleepObserver]
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = nil
        guard pollInterval > 0 else { return }
        let interval = pollInterval
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                self?.refreshNow()
            }
        }
    }

    private func scheduleConfirmedClose() {
        dismissTask?.cancel()
        if confirmDismissDelay <= 0 {
            close()
            return
        }
        let delay = confirmDismissDelay
        dismissTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.close()
        }
    }

    private func fit(_ measured: CGFloat) {
        let clamped = max(140, ceil(measured))
        guard abs(clamped - height) > 0.5 else { return }
        height = clamped
        guard isOpen else { return }
        place(initial: false)
    }

    private func place(initial: Bool) {
        let settingsFrame = permissions.settingsWindowFrame()
        if settingsFrame != nil {
            hasSeenSettingsWindow = true
            missingWindowSince = nil
            applyPlacement(settingsWindowFrame: settingsFrame)
        } else if initial || !hasSeenSettingsWindow || currentPlacement == nil {
            applyPlacement(settingsWindowFrame: nil)
        } else if let existing = currentPlacement {
            // Re-fit height in place without jumping screens when Settings window was momentarily absent.
            let resized = CGRect(
                x: existing.frame.origin.x,
                y: existing.frame.maxY - height,
                width: existing.frame.width,
                height: height
            )
            currentPlacement = PermissionCardPlacement.Result(frame: resized, side: existing.side)
            surface.setFrame(resized)
            surface.panel.invalidateShadow()
        }
    }

    private func applyPlacement(settingsWindowFrame: CGRect?) {
        let placement = PermissionCardPlacement.frame(
            cardSize: CGSize(width: Self.width, height: height),
            settingsWindowFrame: settingsWindowFrame,
            screens: screensProvider(),
            preferredVisible: preferredVisibleProvider()
        )
        currentPlacement = placement
        surface.setFrame(placement.frame)
        surface.panel.invalidateShadow()
    }
}

// MARK: - View

struct PermissionCardView: View {
    @ObservedObject var model: PermissionCardModel
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.look) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 18, style: .continuous) }

    var body: some View {
        Group {
            if model.isConfirmed {
                confirmedBody
            } else {
                waitingBody
            }
        }
        .frame(width: PermissionCardController.width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            shape.fill(SettingsTheme.canvas)
                .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75))
        )
        .clipShape(shape)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { model.onHeightChange($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.tr(model.isConfirmed ? "permission.card.confirmed.title" : "permission.card.title"))
    }

    private var waitingBody: some View {
        let allowsDrag = model.osVersion.supportsAppDragToPermissionList && !model.bundleInstallState.needsMoveToApplications
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                OrbView(style: look, state: .idle, size: 32)
                    .accessibilityHidden(true)
                Text(l10n.tr("permission.card.title"))
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.bottom, 2)

            if model.bundleInstallState.needsMoveToApplications {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.tr("permission.card.move_to_apps.title"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.uiNotice)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(l10n.tr(model.bundleInstallState == .readOnlyVolume
                        ? "permission.card.move_to_apps.dmg"
                        : "permission.card.move_to_apps.translocated"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsCardBackground())
            } else {
                // Card 1: Not on the list?
                VStack(alignment: .leading, spacing: 8) {
                    if allowsDrag {
                        dragTrack
                    } else {
                        plusOnlyBadge
                    }

                    Text(l10n.tr("permission.card.not_on_list.title"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)

                    if allowsDrag {
                        Text(l10n.tr(model.droppedOutside ? "permission.card.drag.dropped_outside" : "permission.card.drag.detail"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(model.droppedOutside ? Color.uiNotice : SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(l10n.tr("permission.card.plus.equal_option"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(l10n.tr("permission.card.plus.only_detail"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(l10n.tr("permission.card.keyboard_hint"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsCardBackground())

                // Card 2: Already there?
                VStack(alignment: .leading, spacing: 8) {
                    miniSwitchRow
                    Text(l10n.tr("permission.card.already_there.title"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsTheme.ink)
                    Text(l10n.tr("permission.card.already_there.detail"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsCardBackground())
            }

            if let extraNote {
                VStack(alignment: .leading, spacing: 8) {
                    Text(extraNote)
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if model.kind == .screenRecording && model.context == .standalone {
                        Button(l10n.tr("onboarding.screen.relaunch")) {
                            model.onRelaunch()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let relaunchError = model.relaunchError {
                        Text(relaunchError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.uiNotice)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 2)
            }

            Rectangle()
                .fill(SettingsTheme.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                if !model.bundleInstallState.needsMoveToApplications {
                    if reduceMotion {
                        Image(systemName: "clock")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                            .accessibilityHidden(true)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                    }
                    Text(l10n.tr("permission.card.waiting"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SettingsTheme.ink)
                }
                Spacer(minLength: 4)
                Button(l10n.tr(model.context == .onboarding ? "permission.card.back" : "permission.card.close")) {
                    model.onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
    }

    private var confirmedBody: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                OrbView(style: look, state: .idle, size: 48)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.green)
                    .background(Circle().fill(SettingsTheme.canvas).padding(2))
                    .offset(x: 4, y: 2)
            }
            .accessibilityHidden(true)

            Text(l10n.tr("permission.card.confirmed.title"))
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(SettingsTheme.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text(l10n.tr(model.context == .onboarding ? "permission.card.confirmed.back_to_setup" : "permission.card.confirmed.back_to_work"))
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 18)
        .padding(.vertical, 22)
    }

    private var extraNote: String? {
        guard !model.bundleInstallState.needsMoveToApplications else { return nil }
        if model.kind == .screenRecording {
            return l10n.tr(model.context == .onboarding
                ? "permission.card.screen_reopen_note"
                : "permission.screen.relaunch_hint")
        }
        if model.kind == .accessibility && model.osVersion.hasPerAppAccessibilityScope {
            return l10n.tr("permission.card.clicking_27_3_note")
        }
        return nil
    }

    private var dragTrack: some View {
        HStack(spacing: 12) {
            DraggableAppIconView(
                appBundleURL: model.appBundleURL,
                accessibilityLabel: l10n.tr("permission.card.drag.icon_a11y"),
                onDroppedOutside: { model.droppedOutside = true },
                onDragStarted: { model.droppedOutside = false }
            )
            .frame(width: 56, height: 56)

            Image(systemName: "arrow.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.uiSoft)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(Color.white.opacity(0.24)).frame(width: 68, height: 4)
                Capsule().fill(Color.white.opacity(0.16)).frame(width: 44, height: 4)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .foregroundStyle(Color.white.opacity(0.35))
            )
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsTheme.well))
    }

    private var plusOnlyBadge: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.10))
                    .frame(width: 38, height: 38)
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(SettingsTheme.ink)
            }
            VStack(alignment: .leading, spacing: 5) {
                Capsule().fill(Color.white.opacity(0.24)).frame(width: 96, height: 4)
                HStack(spacing: 6) {
                    OrbView(style: look, state: .idle, size: 16)
                    Text(Brand.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SettingsTheme.ink)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsTheme.well))
        .accessibilityHidden(true)
    }

    private var miniSwitchRow: some View {
        HStack(spacing: 9) {
            OrbView(style: look, state: .idle, size: 22)
            Text(Brand.name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SettingsTheme.ink)
            Spacer(minLength: 0)
            Capsule()
                .fill(Color.uiAccent)
                .frame(width: 32, height: 18)
                .overlay(alignment: .trailing) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 14, height: 14)
                        .padding(.trailing, 2)
                }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsTheme.well))
        .accessibilityHidden(true)
    }
}

// MARK: - Real .app file URL drag source (macOS 27.0-27.2)

/// Drags the real `.app` bundle file URL (`NSURL` pasteboard writer, never a bitmap image) onto macOS
/// Privacy & Security lists. Dropping the icon never counts as permission granted.
struct DraggableAppIconView: NSViewRepresentable {
    let appBundleURL: URL?
    let accessibilityLabel: String
    var onDroppedOutside: () -> Void = {}
    var onDragStarted: () -> Void = {}

    func makeNSView(context: Context) -> AppBundleDragSourceView {
        let view = AppBundleDragSourceView()
        view.appBundleURL = appBundleURL
        view.accessibilityLabelText = accessibilityLabel
        view.onDroppedOutside = onDroppedOutside
        view.onDragStarted = onDragStarted
        return view
    }

    func updateNSView(_ nsView: AppBundleDragSourceView, context: Context) {
        nsView.appBundleURL = appBundleURL
        nsView.accessibilityLabelText = accessibilityLabel
        nsView.onDroppedOutside = onDroppedOutside
        nsView.onDragStarted = onDragStarted
        nsView.needsDisplay = true
    }
}

final class AppBundleDragSourceView: NSView, NSDraggingSource {
    var appBundleURL: URL?
    var accessibilityLabelText: String = "" {
        didSet { setAccessibilityLabel(accessibilityLabelText) }
    }
    var onDroppedOutside: () -> Void = {}
    var onDragStarted: () -> Void = {}

    private var mouseDownPoint: NSPoint?
    private var isDragging = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Creates the `NSDraggingItem` carrying the real `.app` file URL (`NSURL`, `public.file-url`).
    static func makeDraggingItem(for url: URL, icon: NSImage, frame: NSRect) -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(frame, contents: icon)
        return item
    }

    private var iconImage: NSImage {
        if let appBundleURL, FileManager.default.fileExists(atPath: appBundleURL.path) {
            return NSWorkspace.shared.icon(forFile: appBundleURL.path)
        }
        if let appIcon = NSApp?.applicationIconImage {
            return appIcon
        }
        return NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage(size: NSSize(width: 56, height: 56))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 2, dy: 2)
        iconImage.draw(in: inset, from: .zero, operation: .sourceOver, fraction: isDragging ? 0.35 : 1.0)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragging, let down = mouseDownPoint, let url = appBundleURL else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - down.x, current.y - down.y) >= 4 else { return }
        isDragging = true
        needsDisplay = true
        onDragStarted()
        let item = Self.makeDraggingItem(for: url, icon: iconImage, frame: bounds)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDragging = false
        mouseDownPoint = nil
        needsDisplay = true
        if operation == [] {
            onDroppedOutside()
        }
    }
}

// MARK: - Missing Permission Coordinator

/// Coordinates missing macOS permission stops between the command bar, daily "Not now" snoozing,
/// System Settings, the single shared Permission Card, and Screen Recording relaunch with draft preservation.
/// Never opens Settings or the card automatically on a stop, and never resumes a stopped command.
@MainActor
final class MissingPermissionCoordinator {
    private let permissions: PermissionsProviding
    private let reminders: PermissionReminderPolicy
    private let panel: CommandPanelController
    private let card: PermissionCardController
    let screenRelaunchState: ScreenPermissionRelaunchState
    private let draftStore: PendingBarDraftStore?
    private let mayRelaunch: @MainActor () -> Bool
    private let onBeforeRelaunch: (@MainActor () -> Void)?
    private var cardCloseObserverID: UUID?
    private var barInitiatedScreenCard = false

    init(
        permissions: PermissionsProviding,
        reminders: PermissionReminderPolicy,
        panel: CommandPanelController,
        card: PermissionCardController,
        screenRelaunchState: ScreenPermissionRelaunchState? = nil,
        draftStore: PendingBarDraftStore? = nil,
        mayRelaunch: @escaping @MainActor () -> Bool = { true },
        onBeforeRelaunch: (@MainActor () -> Void)? = nil
    ) {
        self.permissions = permissions
        self.reminders = reminders
        self.panel = panel
        self.card = card
        self.screenRelaunchState = screenRelaunchState ?? ScreenPermissionRelaunchState()
        self.draftStore = draftStore
        self.mayRelaunch = mayRelaunch
        self.onBeforeRelaunch = onBeforeRelaunch

        panel.isPermissionGranted = { [weak permissions] kind in
            permissions?.accessStatus(kind).isGranted ?? false
        }

        cardCloseObserverID = card.addCloseObserver { [weak self] kind, context, granted in
            self?.handleCardClosed(kind: kind, context: context, granted: granted)
        }
    }

    deinit {
        if let id = cardCloseObserverID {
            let card = self.card
            Task { @MainActor in card.removeCloseObserver(id) }
        }
    }

    func handle(_ requirement: PermissionRequirement, instruction: String?) {
        if requirement == .screenRecording && permissions.accessStatus(.screenRecording).isGranted {
            screenRelaunchState.sync(granted: true)
        }
        let snoozed = reminders.isSnoozed(requirement)
        let screenOpened = requirement == .screenRecording
            && screenRelaunchState.openedSettingsWithoutGrant
            && !permissions.accessStatus(.screenRecording).isGranted
        let message = snoozed
            ? MissingPermissionCopy.quietMessage(for: requirement, screenSettingsOpened: screenOpened)
            : MissingPermissionCopy.message(for: requirement, screenSettingsOpened: screenOpened)
        let primaryAction: CommandBarPermissionNotice.PrimaryAction = {
            if case .accessibility(let appName) = requirement,
               let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .openSystemSettingsOnly
            }
            if screenOpened {
                return .relaunch
            }
            return .turnOnWithCard
        }()
        let secondaryAction: CommandBarPermissionNotice.PrimaryAction? = screenOpened ? .turnOnWithCard : nil
        let notice = CommandBarPermissionNotice(
            requirement: requirement,
            message: message,
            showsActions: !snoozed,
            primaryAction: primaryAction,
            secondaryAction: secondaryAction
        )
        panel.showPermissionNotice(notice, preserveInstruction: instruction)
    }

    func performPrimaryAction(for notice: CommandBarPermissionNotice) {
        performAction(notice.primaryAction, for: notice)
    }

    func performSecondaryAction(for notice: CommandBarPermissionNotice) {
        guard let secondaryAction = notice.secondaryAction else { return }
        performAction(secondaryAction, for: notice)
    }

    private func performAction(_ action: CommandBarPermissionNotice.PrimaryAction, for notice: CommandBarPermissionNotice) {
        switch action {
        case .openSystemSettingsOnly:
            // Per-app denial on macOS 27.3+: no Permission Card because AXIsProcessTrusted() proves nothing here.
            panel.clearPermissionNotice()
            permissions.openSystemSettings(.accessibility)
        case .relaunch:
            _ = relaunchAppPreservingBarDraft(reportInBar: true)
        case .turnOnWithCard:
            panel.clearPermissionNotice()
            if notice.kind == .screenRecording {
                barInitiatedScreenCard = true
            }
            openSettingsWithCard(notice.kind)
        }
    }

    func notNow(for requirement: PermissionRequirement) {
        reminders.snoozeUntilEndOfDay(requirement)
        panel.clearPermissionNotice()
    }

    func openSettingsWithCard(_ kind: PermissionKind) {
        // On macOS 27.3+ when Accessibility is already grantedUnknownScope, open System Settings directly
        // without showing the Permission Card (which cannot confirm per-app scope).
        if kind == .accessibility && permissions.accessStatus(.accessibility) == .grantedUnknownScope {
            permissions.openSystemSettings(.accessibility)
            return
        }
        if kind == .screenRecording {
            screenRelaunchState.markSettingsOpened(currentlyGranted: permissions.accessStatus(.screenRecording).isGranted)
        }
        permissions.openSystemSettings(kind)
        guard kind == .screenRecording || kind == .accessibility else { return }
        card.show(kind: kind, context: .standalone) { [weak self] in
            _ = self?.relaunchAppPreservingBarDraft(reportInCard: true)
        }
    }

    /// Saves the command bar draft (one-shot `0600` file, refusing secrets) and relaunches via `AppRelauncher`.
    /// On failure, deletes the one-shot file, stays running, and returns a localized error message. When the user would lose
    /// something and stays, nothing happens at all and there is no error.
    @discardableResult
    func relaunchAppPreservingBarDraft(reportInCard: Bool = false, reportInBar: Bool = false) -> String? {
        guard mayRelaunch() else { return nil }
        onBeforeRelaunch?()
        let draft = panel.model.input
        let savedDraft = draftStore?.save(draft) ?? false
        do {
            try permissions.relaunchApp()
            return nil
        } catch {
            if savedDraft {
                draftStore?.clear()
            }
            let message = (error as? LocalizedError)?.errorDescription ?? L10n.tr("permission.relaunch.failed")
            if reportInCard {
                card.model.relaunchError = message
            }
            if reportInBar {
                panel.showLocalFeedback(message, error: true)
            }
            return message
        }
    }

    private func handleCardClosed(kind: PermissionKind, context: PermissionCardContext, granted: Bool) {
        if granted {
            if kind == .screenRecording {
                screenRelaunchState.sync(granted: true)
                barInitiatedScreenCard = false
            }
            panel.clearPermissionNotice(ifMatching: kind)
            return
        }
        if kind == .screenRecording && context == .standalone && barInitiatedScreenCard {
            barInitiatedScreenCard = false
            screenRelaunchState.markSettingsOpened(currentlyGranted: false)
            handle(.screenRecording, instruction: nil)
        }
    }
}
