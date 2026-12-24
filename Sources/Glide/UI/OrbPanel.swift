import AppKit
import SwiftUI

/// The window of the orb, its bubble or its card: always on top, never active, never in a recording. Only the card may
/// take the keyboard.
final class OrbPanel: NSPanel {
    var takesKeyboard = false
    /// Decides when its clicks go to the app below.
    weak var surface: OrbSurface?
    /// Sees every event of the user first; true when it is dealt with.
    var onEvent: ((NSEvent) -> Bool)?
    /// Sees it again after SwiftUI did.
    var afterEvent: ((NSEvent) -> Void)?

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
        // The presenter's own: never captured, whatever the presentation settings are.
        sharingType = .none
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        worksWhenModal = true
        isMovableByWindowBackground = false
    }

    override var canBecomeKey: Bool { takesKeyboard }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// The agent's own clicks and drags never press anything here.
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        if onEvent?(event) == true { return }
        super.sendEvent(event)
        afterEvent?(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if UISyntheticInputFilter.isSynthetic(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Buttons work on the first click: Hyperglide is rarely the active app.
final class OrbHostingView<Content: View>: NSHostingView<Content> {
    /// The part that counts as hovered, in this view's flipped coordinates.
    var hoverRect: CGRect = .zero { didSet { if hoverRect != oldValue { updateTrackingAreas() } } }
    var onHover: ((Bool) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        hoverArea = nil
        guard !hoverRect.isEmpty else { return }
        let area = NSTrackingArea(rect: hoverRect, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === hoverArea { onHover?(true) }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === hoverArea { onHover?(false) }
    }
}

@MainActor
protocol OrbHosting: AnyObject { var sizingOptions: NSHostingSizingOptions { get set } }
extension OrbHostingView: OrbHosting {}

/// A fixed-size transparent window. The window server lets clicks on its empty pixels through by itself, but only as
/// long as `ignoresMouseEvents` was never set: once it was, even back to false, the whole frame takes clicks. So after
/// the agent's click went through, the content moves to a fresh window.
@MainActor
final class OrbSurface {
    private(set) var panel: OrbPanel
    private let content: NSView
    /// Tests and snapshots: nothing appears on the desktop.
    private let offscreen: Bool
    private(set) var isLettingThrough = false
    private(set) var isShown = false
    private var letThroughTask: Task<Void, Never>?
    private var generation = 0
    /// The agent's actions under way over this window.
    private var holds = 0

    init(content: NSView, size: CGSize, offscreen: Bool, hasShadow: Bool = false) {
        self.content = content
        self.offscreen = offscreen
        panel = OrbPanel(frame: NSRect(origin: .zero, size: size))
        panel.hasShadow = hasShadow
        content.frame = NSRect(origin: .zero, size: size)
        content.autoresizingMask = [.width, .height]
        panel.contentView = content
        panel.surface = self
    }

    var hasPendingWork: Bool { letThroughTask != nil }

    func setFrame(_ frame: NSRect) {
        if panel.frame.size == frame.size {
            if panel.frame.origin != frame.origin { panel.setFrameOrigin(frame.origin) }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    func show(fade: TimeInterval) {
        guard !isShown else { return }
        isShown = true
        generation += 1
        guard !offscreen else { return }
        if !panel.isVisible { panel.alphaValue = fade > 0 ? 0 : 1 }
        panel.orderFrontRegardless()
        setAlpha(1, over: fade)
    }

    func hide(fade: TimeInterval, then gone: @escaping @MainActor () -> Void = {}) {
        guard isShown else { return }
        isShown = false
        panel.takesKeyboard = false
        if !offscreen, panel.isKeyWindow {
            // The keyboard goes back to the user's app now, not after the fade.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        // An action of the agent under way keeps its way through, also if the window comes back meanwhile.
        if holds == 0 { endLettingThrough() }
        generation += 1
        guard !offscreen else { return gone() }
        guard fade > 0 else {
            panel.orderOut(nil)
            gone()
            return
        }
        let current = generation
        setAlpha(0, over: fade) { [weak self] in
            guard let self, self.generation == current else { return }
            self.panel.orderOut(nil)
            gone()
        }
    }

    private func setAlpha(_ alpha: CGFloat, over duration: TimeInterval, then done: @escaping @MainActor () -> Void = {}) {
        let panel = panel
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = alpha
        } completionHandler: { MainActor.assumeIsolated { done() } }
    }

    /// The agent is about to click here: its click belongs to the app below.
    func letThrough(for seconds: TimeInterval) {
        guard isShown else { return }
        isLettingThrough = true
        panel.ignoresMouseEvents = true
        letThroughTask?.cancel()
        letThroughTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self else { return }
            self.letThroughTask = nil
            if self.holds == 0 { self.endLettingThrough() }
        }
    }

    /// For one whole action of the agent, however long it takes. `release` ends it.
    func hold() {
        holds += 1
        isLettingThrough = true
        panel.ignoresMouseEvents = true
    }

    func release() {
        holds = max(0, holds - 1)
        if holds == 0, letThroughTask == nil { endLettingThrough() }
    }

    func endLettingThrough() {
        letThroughTask?.cancel()
        letThroughTask = nil
        guard isLettingThrough else { return }
        isLettingThrough = false
        let old = panel, wasVisible = old.isVisible
        let fresh = OrbPanel(frame: old.frame)
        fresh.sharingType = old.sharingType
        fresh.level = old.level
        fresh.collectionBehavior = old.collectionBehavior
        fresh.hasShadow = old.hasShadow
        fresh.appearance = old.appearance
        fresh.takesKeyboard = old.takesKeyboard
        fresh.setAccessibilitySubrole(old.accessibilitySubrole())
        fresh.setAccessibilityTitle(old.accessibilityTitle())
        fresh.surface = self
        fresh.onEvent = old.onEvent
        fresh.afterEvent = old.afterEvent
        old.onEvent = nil
        old.afterEvent = nil
        old.contentView = nil
        fresh.contentView = content
        panel = fresh
        guard !offscreen, wasVisible, isShown else {
            old.orderOut(nil)
            return
        }
        fresh.orderFrontRegardless()
        old.orderOut(nil)
    }
}
