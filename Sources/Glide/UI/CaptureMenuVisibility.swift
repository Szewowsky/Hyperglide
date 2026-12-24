import AppKit
import CoreFoundation

/// Keeps system menus, sheets and alerts as visible in recordings as the window they belong to. macOS opens each of them as a
/// window of its own, which doesn't inherit the request to be left out.
///
/// It touches only two kinds of windows: those at the menu level while a menu is open, and those attached to another window
/// as its sheet. No other window is ever changed and none is remembered, so what the bar, the orb, the bubble and the Shelf
/// ask for themselves always stands.
///
/// Such a window may appear only after macOS announced it, and is first drawn at the end of a turn of the run loop. So while
/// one is open, an observer looks at every step of the loop, before anything is drawn: measured, it is on screen for 0 ms
/// without the request. With nothing open there is no observer.
@MainActor
final class CaptureMenuVisibility {
    static let shared = CaptureMenuVisibility()

    private struct WeakWindow { weak var window: NSWindow? }

    private struct OpenMenu {
        weak var menu: NSMenu?
        /// The windows it may have come from: the one of the current event and the one with the keyboard.
        let sources: [WeakWindow]
        let forced: NSWindow.SharingType?
        /// True when the menu opened from a hidden window (or with an unknown source while a hidden window was on screen):
        /// stays hidden until it closes, even if its source window is later revealed.
        let openedHidden: Bool
    }

    // Tests put their own windows here.
    var windows: @MainActor () -> [NSWindow] = { NSApp?.windows ?? [] }
    var eventWindow: @MainActor () -> NSWindow? = { NSApp?.currentEvent?.window }
    var keyWindow: @MainActor () -> NSWindow? = { NSApp?.keyWindow }
    var sheetParent: @MainActor (NSWindow) -> NSWindow? = { $0.sheetParent }
    var isOnScreen: @MainActor (NSWindow) -> Bool = { $0.isVisible }

    private var openMenus: [OpenMenu] = []
    /// The windows with an open sheet, one entry for each.
    private var openSheets: [WeakWindow] = []
    private var tokens: [NSObjectProtocol] = []
    private var observer: CFRunLoopObserver?
    /// Menus that don't follow a window: the orb's is always hidden, the menu bar icon's always visible.
    private let forcedMenus = NSMapTable<NSMenu, NSNumber>.weakToStrongObjects()

    var isWatchingForTesting: Bool { observer != nil }

    /// Once, at launch.
    func start() {
        guard tokens.isEmpty else { return }
        func on(_ name: Notification.Name, _ handle: @escaping @MainActor (Any?) -> Void) {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
                let object = note.object
                MainActor.assumeIsolated { handle(object) }
            })
        }
        on(NSMenu.didBeginTrackingNotification) { [weak self] in self?.menuOpened($0 as? NSMenu) }
        on(NSMenu.didEndTrackingNotification) { [weak self] in self?.menuClosed($0 as? NSMenu) }
        on(NSWindow.willBeginSheetNotification) { [weak self] in self?.sheetOpened(on: $0 as? NSWindow) }
        on(NSWindow.didEndSheetNotification) { [weak self] in self?.sheetClosed(on: $0 as? NSWindow) }
        // A window that closes together with its sheet doesn't announce the end of the sheet.
        on(NSWindow.willCloseNotification) { [weak self] in self?.windowClosed($0 as? NSWindow) }
    }

    func stop() {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens = []
        openMenus = []
        openSheets = []
        watchIfNeeded()
    }

    /// Also when the window it opens from is shown in recordings.
    func alwaysHide(_ menu: NSMenu) { force(.none, menu) }
    /// Only for a menu without anything of the user's.
    func alwaysShow(_ menu: NSMenu) { force(.readOnly, menu) }

    private func force(_ type: NSWindow.SharingType, _ menu: NSMenu) {
        forcedMenus.setObject(NSNumber(value: type.rawValue), forKey: menu)
    }

    func forcedSharingType(for menu: NSMenu?) -> NSWindow.SharingType? {
        menu.flatMap(forcedMenus.object(forKey:)).flatMap { NSWindow.SharingType(rawValue: $0.uintValue) }
    }

    // MARK: What is open

    func menuOpened(_ menu: NSMenu?) {
        let sources = [eventWindow(), keyWindow()].compactMap { $0 }
        let forced = forcedSharingType(for: menu)
        let openedHidden: Bool
        if let forced {
            openedHidden = forced == .none
        } else if !sources.isEmpty {
            openedHidden = sources.contains { $0.sharingType == .none }
        } else {
            openedHidden = windows().contains { $0.level != .popUpMenu && $0.sharingType == .none && isOnScreen($0) }
        }
        openMenus.append(OpenMenu(menu: menu,
                                  sources: sources.map(WeakWindow.init(window:)),
                                  forced: forced,
                                  openedHidden: openedHidden))
        watchIfNeeded()
        enforce()
    }

    func menuClosed(_ menu: NSMenu?) {
        if let index = openMenus.lastIndex(where: { $0.menu === menu }) ?? openMenus.indices.last { openMenus.remove(at: index) }
        watchIfNeeded()
    }

    func sheetOpened(on parent: NSWindow?) {
        guard let parent else { return }
        openSheets.append(WeakWindow(window: parent))
        watchIfNeeded()
        enforce()
    }

    func sheetClosed(on parent: NSWindow?) {
        if let index = openSheets.lastIndex(where: { $0.window === parent }) { openSheets.remove(at: index) }
        watchIfNeeded()
    }

    func windowClosed(_ window: NSWindow?) {
        guard !openSheets.isEmpty else { return }
        openSheets.removeAll { $0.window == nil || $0.window === window }
        watchIfNeeded()
    }

    // MARK: Keeping them aligned

    /// Menu windows are reused by macOS, so they are set both ways.
    func enforce() {
        guard !openMenus.isEmpty || !openSheets.isEmpty else { return }
        let all = windows()
        let hidesMenus = openMenus.contains { isHidden($0, among: all) }
        for window in all {
            if window.level == .popUpMenu {
                if !openMenus.isEmpty { set(window, hidden: hidesMenus) }
            } else if var root = sheetParent(window) {
                while let parent = sheetParent(root) { root = parent }
                set(window, hidden: root.sharingType == .none)
            }
        }
    }

    private func set(_ window: NSWindow, hidden: Bool) {
        let wanted: NSWindow.SharingType = hidden ? .none : .readOnly
        if window.sharingType != wanted { window.sharingType = wanted }
    }

    /// In doubt hidden: if it opened hidden, stays hidden until closed; if opened visible, hides when any source does.
    private func isHidden(_ menu: OpenMenu, among all: [NSWindow]) -> Bool {
        if let forced = menu.forced { return forced == .none }
        if menu.openedHidden { return true }
        let sources = menu.sources.compactMap(\.window)
        guard sources.isEmpty else { return sources.contains { $0.sharingType == .none } }
        return all.contains { $0.level != .popUpMenu && $0.sharingType == .none && isOnScreen($0) }
    }

    private func watchIfNeeded() {
        if openMenus.isEmpty, openSheets.isEmpty {
            observer.map(CFRunLoopObserverInvalidate)
            observer = nil
            return
        }
        guard observer == nil else { return }
        let steps: CFRunLoopActivity = [.entry, .beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting]
        // Far ahead of Core Animation, which draws in an observer of its own.
        observer = CFRunLoopObserverCreateWithHandler(nil, steps.rawValue, true, -1_000_000) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.enforce() }
        }
        for mode in [RunLoop.Mode.common, .eventTracking, .modalPanel] {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode(rawValue: mode.rawValue as CFString))
        }
    }
}
