import AppKit
import GlideCore
import SwiftUI

/// Single-instance shortcut recorder for `ShortcutCenter`: owns at most one local event monitor and
/// stops recording (restoring global shortcuts) on window focus loss, close, Esc, or row changes.
@MainActor
final class UIShortcutRecorder {
    struct MonitorHooks {
        var add: (@escaping (NSEvent) -> NSEvent?) -> Any?
        var remove: (Any) -> Void

        static let live = MonitorHooks(
            add: { handler in
                NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged], handler: handler)
            },
            remove: { NSEvent.removeMonitor($0) }
        )
    }

    private weak var center: ShortcutCenter?
    private let monitorHooks: MonitorHooks
    private let notificationCenter: NotificationCenter
    // nonisolated(unsafe) only so `deinit` can remove the monitor and observers; all other access is on the main actor.
    nonisolated(unsafe) private var monitor: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?

    init(center: ShortcutCenter,
         monitorHooks: MonitorHooks = .live,
         notificationCenter: NotificationCenter = .default) {
        self.center = center
        self.monitorHooks = monitorHooks
        self.notificationCenter = notificationCenter
    }

    deinit {
        if let monitor { monitorHooks.remove(monitor) }
        for observer in observers { notificationCenter.removeObserver(observer) }
    }

    var isMonitoring: Bool { monitor != nil }

    func toggle(role: ShortcutRole, window: NSWindow? = nil) {
        guard let center else { return }
        if center.recordingRole == role {
            stop()
        } else {
            start(role: role, window: window)
        }
    }

    func start(role: ShortcutRole, window: NSWindow? = nil) {
        guard let center else { return }
        center.beginRecording(for: role)
        let targetWindow = window ?? NSApp?.keyWindow
        installObserversIfNeeded(for: targetWindow)
        installMonitorIfNeeded()
    }

    func stop() {
        tearDown()
        center?.endRecording()
    }

    func stop(ifRecording role: ShortcutRole) {
        guard center?.recordingRole == role else { return }
        stop()
    }

    func apply(_ combo: HotKeyCombo?, for role: ShortcutRole) {
        tearDown()
        center?.change(role, to: combo)
    }

    func tearDown() {
        if let monitor {
            monitorHooks.remove(monitor)
            self.monitor = nil
        }
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        observedWindow = nil
    }

    /// Returns true to swallow the key (it must not type into Settings or close the window).
    func handle(isKeyDown: Bool, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard let center, let role = center.recordingRole else {
            tearDown()
            return false
        }
        guard isKeyDown else {
            center.setHeldModifiers(HotKeyModifiers(eventFlags: flags))
            return false
        }
        let combo = HotKeyCombo(keyCode: keyCode, eventFlags: flags)
        if combo.modifiers.isEmpty && combo.keyCode == HotKeyKeys.escape {
            stop()
        } else if combo.modifiers.isEmpty && (combo.keyCode == 51 || combo.keyCode == 117) && role.canBeCleared {
            apply(nil, for: role)
        } else {
            apply(combo, for: role)
        }
        return true
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        guard let installed = monitorHooks.add({ [weak self] event in
            let type = event.type
            guard type == .keyDown || type == .flagsChanged else { return event }
            let isKeyDown = type == .keyDown
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let swallow = MainActor.assumeIsolated {
                self?.handle(isKeyDown: isKeyDown, keyCode: keyCode, flags: flags) ?? false
            }
            return swallow ? nil : event
        }) else {
            stop()
            return
        }
        monitor = installed
    }

    private func installObserversIfNeeded(for targetWindow: NSWindow?) {
        if !observers.isEmpty, observedWindow === targetWindow {
            return
        }
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        observedWindow = targetWindow

        let stopOnMain: @Sendable (Notification) -> Void = { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.stop() }
            } else {
                Task { @MainActor [weak self] in self?.stop() }
            }
        }

        let windowNames: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
        ]
        for name in windowNames {
            observers.append(notificationCenter.addObserver(
                forName: name,
                object: targetWindow,
                queue: nil,
                using: stopOnMain
            ))
        }
        observers.append(notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: nil,
            using: stopOnMain
        ))
    }
}

/// One shortcut in Settings: a button that records the next key combination, a menu of quick picks and,
/// for shortcuts that can be off, a way to switch it off. Changes go through `ShortcutCenter`, so a taken
/// or duplicate combination is refused and the old one keeps working; the reason shows under the row.
struct UIShortcutRecorderRow: View {
    let title: String
    let role: ShortcutRole
    @ObservedObject var center: ShortcutCenter
    @ObservedObject var settings: AppSettings

    @State private var windowRef = WindowReference()
    @ObservedObject private var l10n = AppLocalization.shared

    private var isRecording: Bool { center.recordingRole == role }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                HStack(spacing: 8) {
                    Button(action: { center.recorder.toggle(role: role, window: windowRef.window) }) {
                        Text(buttonTitle)
                            .monospacedDigit()
                            .frame(minWidth: 110)
                    }
                    .help(l10n.tr(isRecording ? "settings.shortcuts.recorder.help_recording" : "settings.shortcuts.recorder.help_idle"))
                    Menu {
                        ForEach(role.suggestions) { combo in
                            Button(combo.displayName) { center.recorder.apply(combo, for: role) }
                                .disabled(combo == center.combo(for: role))
                        }
                        if role.canBeCleared {
                            Divider()
                            Button(l10n.tr("settings.shortcuts.recorder.off")) { center.recorder.apply(nil, for: role) }
                                .disabled(center.combo(for: role) == nil)
                        }
                    } label: {
                        Text(l10n.tr("settings.shortcuts.recorder.presets"))
                    }
                    .fixedSize()
                }
            }
            if let problem = center.problems[role] {
                SettingsFieldError(problem)
            }
        }
        .background(WindowFinder(reference: windowRef))
        .onDisappear { center.recorder.stop(ifRecording: role) }
    }

    private var buttonTitle: String {
        if isRecording {
            return center.heldModifiers.isEmpty ? l10n.tr("settings.shortcuts.recorder.type") : center.heldModifiers.symbols + "…"
        }
        return center.combo(for: role)?.displayName ?? l10n.tr("settings.shortcuts.recorder.off")
    }
}

private final class WindowReference {
    weak var window: NSWindow?
}

private struct WindowFinder: NSViewRepresentable {
    let reference: WindowReference

    func makeNSView(context: Context) -> NSView {
        let view = WindowReportingView()
        view.isHidden = true
        view.reference = reference
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? WindowReportingView else { return }
        view.reference = reference
        reference.window = view.window
    }

    private final class WindowReportingView: NSView {
        weak var reference: WindowReference?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.window = window
        }
    }
}
