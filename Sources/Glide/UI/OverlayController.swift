import AppKit
import Combine
import QuartzCore
import SwiftUI
import GlideCore

/// The transparent, click-through drawing layer above every app: annotations, the agent's
/// cursor badge, click ripples and the "working" edge glow.
///
/// One borderless window per display. Each window hosts a container layer whose coordinate
/// space *is* Quartz global (its bounds origin is the screen's Quartz origin inside a flipped layer),
/// so every drawing is built directly in the contract's coordinates and simply appears on
/// whichever displays it touches. Windows are ordered out whenever nothing is shown, and no
/// animation runs while idle.
@MainActor
final class OverlayController: OverlayPresenting {
    private var overlays: [OverlayScreenLayers] = []
    private var windowsShown = false

    private var annotationOrder: [UUID] = []
    private var annotations: [UUID: ResolvedAnnotation] = [:]
    /// Instantiated layer trees, one per overlay window that shows the annotation.
    private var annotationLayers: [UUID: [CALayer]] = [:]
    /// Current layout of each annotation (Quartz), for hit testing the real pointer.
    private var plans: [UUID: OverlayAnnotationPlan] = [:]

    /// Dismisses all visible annotations when the user moves the real pointer.
    /// When false, restores the per-drawing hover × chip (hidden in Presentation Mode).
    var dismissOnMouseMove: Bool = true {
        didSet {
            guard dismissOnMouseMove != oldValue else { return }
            if dismissOnMouseMove {
                hideChip(animated: isStudioActive ? false : nil)
                dismissAnchor = plans.isEmpty ? nil : currentMouseLocation
            } else {
                dismissAnchor = nil
            }
            updatePointerMonitors()
        }
    }

    /// The remove button that appears on the drawing under the user's pointer.
    /// Created the first time it is needed.
    private var dismissChip: OverlayDismissChip?
    // nonisolated(unsafe) only so `deinit` can remove the monitors and cancel tasks; all other access is on the main actor.
    nonisolated(unsafe) private var pointerMonitors: [Any] = []
    /// The annotation the pointer is resting on (the chip shows for it after a short dwell).
    private var hoverCandidate: UUID?
    nonisolated(unsafe) private var chipShowTask: Task<Void, Never>?
    nonisolated(unsafe) private var chipHideTask: Task<Void, Never>?
    /// The chip stays away until then (the agent's pointer is moving).
    private var chipSuppressedUntil: TimeInterval = 0
    /// Cocoa screen position where annotations appeared or where the agent last moved the pointer.
    private var dismissAnchor: NSPoint?
    private var expiry: Task<Void, Never>?
    private var agentPointerSubscription: AnyCancellable?

    private static let chipShowDwell: TimeInterval = 0.12
    private static let chipHideDelay: TimeInterval = 0.25
    private static let dismissMovementThreshold: CGFloat = 6

    private var cursorShown = false
    nonisolated(unsafe) private var cursorHideTask: Task<Void, Never>?
    private var working = false
    /// Fade-outs and ripples still on screen; windows stay up until they finish.
    private var transientCount = 0

    private var screenChangeSubscription: AnyCancellable?
    private let studioMode: GlideStudioMode
    private let offscreen: Bool
    private var isStudioActive: Bool
    private var studioSubscription: AnyCancellable?
    private var lookSubscription: AnyCancellable?

    private static let cursorAutoHideDelay: TimeInterval = 3
    private static let fadeOutDuration: CFTimeInterval = 0.19

    convenience init() {
        self.init(studioMode: .shared)
    }

    init(studioMode: GlideStudioMode, offscreen: Bool = false) {
        self.offscreen = offscreen
        self.studioMode = studioMode
        self.isStudioActive = studioMode.isActive
        rebuildWindows()
        screenChangeSubscription = NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.rebuildWindows() }
            }
        agentPointerSubscription = NotificationCenter.default
            .publisher(for: UIAgentPointer.willMoveNotification)
            .sink { [weak self] note in
                let duration = UIAgentPointer.move(from: note)?.duration ?? 0
                MainActor.assumeIsolated { self?.agentPointerWillMove(duration: duration) }
            }
        studioSubscription = studioMode.isActivePublisher
            .dropFirst()
            .sink { [weak self] active in
                self?.applyStudioMode(active: active)
            }
        // Marks already on screen keep their look; the layers built once take the new one.
        lookSubscription = AppearanceStore.shared.$style
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    withoutImplicitAnimations { self?.overlays.forEach { $0.applyLook() } }
                }
            }
    }

    deinit {
        pointerMonitors.forEach(NSEvent.removeMonitor)
        chipShowTask?.cancel()
        chipHideTask?.cancel()
        cursorHideTask?.cancel()
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var shouldShowGlow: Bool { working && !isStudioActive }
    private var currentMouseLocation: NSPoint { mouseLocationForTesting?() ?? NSEvent.mouseLocation }

    var mouseLocationForTesting: (() -> NSPoint)?
    var overlaySharingTypesForTesting: [NSWindow.SharingType] { overlays.map(\.window.sharingType) }
    var hasVisibleGlowForTesting: Bool { overlays.contains(where: \.isGlowVisible) }
    var hasActivePointerMonitorsForTesting: Bool { !pointerMonitors.isEmpty }
    var pointerMonitorCountForTesting: Int { pointerMonitors.count }
    var isDismissChipShownForTesting: Bool { dismissChip?.isShown ?? false }
    var isWindowsShownForTesting: Bool { windowsShown }
    var cursorColorsForTesting: [CGColor?] { overlays.map { ($0.cursor.sublayers?.first as? CAShapeLayer)?.fillColor } }
    var cursorNameFramesForTesting: [CGRect] { overlays.map { $0.cursorName.frame.offsetBy(dx: $0.cursor.position.x, dy: $0.cursor.position.y) } }
    var annotationCountForTesting: Int { annotationOrder.count }
    var plansForTesting: [OverlayAnnotationPlan] { annotationOrder.compactMap { plans[$0] } }
    var annotationLayerCountForTesting: Int { annotationLayers.values.reduce(0) { $0 + $1.count } }
    func currentPlanForTesting(_ id: UUID) -> OverlayAnnotationPlan? { plans[id] }
    func rebuildWindowsForTesting() { rebuildWindows() }
    func handlePointerEventForTesting(_ event: NSEvent) { handlePointerEvent(event) }

    // MARK: - Annotations

    @discardableResult
    func showAnnotation(_ incoming: ResolvedAnnotation) -> UUID {
        let replaced = annotationOrder.last { annotations[$0]?.marksSameTarget(as: incoming) == true }
        let id = replaced ?? UUID()
        var annotation = incoming
        if let prior = annotations[id], !prior.usesFallbackLabel, prior.label != nil,
           incoming.usesFallbackLabel || incoming.label == nil {
            annotation.label = prior.label
            annotation.usesFallbackLabel = false
        }
        let steps = stepIDs
        let order = annotation.isStep && replaced == nil ? steps + [id] : steps
        guard let plan = makePlan(for: annotation, id: id, order: order) else { return id }
        if replaced != nil {
            hideChip(animated: false)
            annotationLayers.removeValue(forKey: id)?.forEach { $0.removeFromSuperlayer() }
        } else {
            annotationOrder.append(id)
        }
        annotations[id] = annotation
        plans[id] = plan
        if dismissOnMouseMove {
            dismissAnchor = currentMouseLocation
        }
        updateWindowVisibility()
        if order.count == 2 && steps.count == 1 {
            replanAndRebuildAnnotationLayers(animating: id)
        } else {
            attachLayers(for: id, plan: plan, animated: replaced == nil)
        }
        if cursorShown { placeCursorName(over: reduceMotion ? 0 : 0.16, keepsPlace: true) }
        updatePointerMonitors()
        return id
    }

    private var stepIDs: [UUID] {
        annotationOrder.filter { annotations[$0]?.isStep == true }
    }

    private func makePlan(for annotation: ResolvedAnnotation, id: UUID, order: [UUID]) -> OverlayAnnotationPlan? {
        let occupied = annotationOrder.compactMap { $0 == id ? nil : plans[$0]?.bounds }
        let step = order.count > 1 ? order.firstIndex(of: id).map { $0 + 1 } : nil
        return OverlayDrawing.plan(for: annotation, presentationMode: isStudioActive, avoiding: occupied, step: step)
    }

    func removeAnnotation(_ id: UUID) {
        guard annotations.removeValue(forKey: id) != nil else { return }
        annotationOrder.removeAll { $0 == id }
        plans.removeValue(forKey: id)
        if plans.isEmpty { dismissAnchor = nil }
        hideChip()
        updatePointerMonitors()
        fadeOutAndRemove(annotationLayers.removeValue(forKey: id) ?? [])
        replanAndRebuildAnnotationLayers()
    }

    func setExpiry(enabled: Bool, after delay: Duration = .seconds(8)) {
        expiry?.cancel()
        expiry = nil
        guard enabled, !plans.isEmpty else { return }
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clearAnnotations()
        }
    }

    func clearAnnotations() {
        setExpiry(enabled: false)
        let layers = annotationOrder.flatMap { annotationLayers[$0] ?? [] }
        annotationOrder.removeAll()
        annotations.removeAll()
        annotationLayers.removeAll()
        plans.removeAll()
        dismissAnchor = nil
        hideChip()
        updatePointerMonitors()
        fadeOutAndRemove(layers)
    }

    // MARK: - Pointer monitoring & dismissal

    /// Watches the real pointer while annotations are visible — either to dismiss all drawings on
    /// manual movement (including in presentation mode) or to show the hover remove button outside
    /// presentation mode.
    private func updatePointerMonitors() {
        let needsMonitors = !offscreen && !plans.isEmpty && (dismissOnMouseMove || !isStudioActive)
        guard needsMonitors else {
            pointerMonitors.forEach(NSEvent.removeMonitor)
            pointerMonitors.removeAll()
            return
        }
        guard pointerMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard Self.isPointerMoveEvent(event) else { return }
            let synthetic = OverlayDismissChip.isSynthetic(event)
            let location = event.locationInWindow
            MainActor.assumeIsolated { self?.handlePointerMove(at: location, synthetic: synthetic) }
        }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            self?.handlePointerEvent(event)
            return event
        }) {
            pointerMonitors.append(local)
        }
    }

    nonisolated private static func isPointerMoveEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private func handlePointerEvent(_ event: NSEvent) {
        guard Self.isPointerMoveEvent(event) else { return }
        let location = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        handlePointerMove(at: location, synthetic: OverlayDismissChip.isSynthetic(event))
    }

    private func handlePointerMove(at location: NSPoint, synthetic: Bool) {
        guard !plans.isEmpty else { return }
        if synthetic {
            if dismissOnMouseMove {
                // Re-anchor to the agent's latest pointer position so the very first real move
                // afterward is evaluated immediately from that position rather than lost or mismeasured.
                dismissAnchor = location
            }
            return
        }

        if dismissOnMouseMove {
            guard let anchor = dismissAnchor else {
                dismissAnchor = location
                return
            }
            guard hypot(location.x - anchor.x, location.y - anchor.y) > Self.dismissMovementThreshold else { return }
            clearAnnotations()
            return
        }

        updateDismissChipForHover(at: location)
    }

    private func updateDismissChipForHover(at mouse: NSPoint) {
        guard !isStudioActive, !dismissOnMouseMove else {
            hideChip(animated: false)
            return
        }
        guard ProcessInfo.processInfo.systemUptime >= chipSuppressedUntil else { return }
        if let chip = dismissChip, chip.isShown, chip.frame.contains(mouse) {
            cancelChipHide()
            return
        }
        let point = ScreenGeometry.quartzPoint(fromCocoa: mouse)
        // Topmost (most recent) first.
        let hit = annotationOrder.reversed().first { id in plans[id].map { OverlayDrawing.hitTest($0, point) } ?? false }
        guard let hit else {
            hoverCandidate = nil
            chipShowTask?.cancel()
            chipShowTask = nil
            scheduleChipHide()
            return
        }
        cancelChipHide()
        if let chip = dismissChip, chip.isShown, chip.annotationID == hit { return }
        guard hoverCandidate != hit else { return }
        hoverCandidate = hit
        chipShowTask?.cancel()
        chipShowTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.chipShowDwell)) } catch { return }
            guard let self, !self.isStudioActive, !self.dismissOnMouseMove, self.hoverCandidate == hit,
                  let plan = self.plans[hit],
                  ProcessInfo.processInfo.systemUptime >= self.chipSuppressedUntil else { return }
            self.chipShowTask = nil
            let visible = OverlayDrawing.visibleFrame(near: CGPoint(x: plan.bounds.minX, y: plan.bounds.minY))
            let center = ScreenGeometry.cocoaPoint(fromQuartz: OverlayDrawing.dismissAnchor(for: plan, visibleFrame: visible))
            let chip = self.dismissChip ?? OverlayDismissChip { [weak self] id in self?.removeAnnotation(id) }
            self.dismissChip = chip
            chip.show(for: hit, centeredAt: center, animated: !self.reduceMotion)
        }
    }

    private func scheduleChipHide() {
        guard dismissChip?.isShown == true, chipHideTask == nil else { return }
        chipHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(Self.chipHideDelay)) } catch { return }
            guard let self else { return }
            self.chipHideTask = nil
            // Still on the button (it gets no global events of its own): keep it.
            if self.dismissChip?.frame.contains(self.currentMouseLocation) == true { return }
            self.hideChip()
        }
    }

    private func cancelChipHide() {
        chipHideTask?.cancel()
        chipHideTask = nil
    }

    private func hideChip(animated: Bool? = nil) {
        chipShowTask?.cancel()
        chipShowTask = nil
        cancelChipHide()
        hoverCandidate = nil
        dismissChip?.hide(animated: animated ?? !reduceMotion)
    }

    /// The agent's pointer is about to move (and maybe click): the remove button stays out of its way.
    private func agentPointerWillMove(duration: TimeInterval) {
        chipSuppressedUntil = ProcessInfo.processInfo.systemUptime + max(0, duration) + 0.6
        hideChip()
    }

    private func attachLayers(for id: UUID, plan: OverlayAnnotationPlan, animated: Bool) {
        var layers: [CALayer] = []
        withoutImplicitAnimations {
            for overlay in overlays where overlay.quartzFrame.intersects(plan.bounds) {
                let layer = OverlayDrawing.makeLayer(for: plan, scale: overlay.scale, animated: animated,
                                                     presentationMode: isStudioActive)
                overlay.addDrawing(layer)
                layers.append(layer)
            }
        }
        annotationLayers[id] = layers
    }

    private func replanAndRebuildAnnotationLayers(animating new: UUID? = nil) {
        guard !annotationOrder.isEmpty else { return }
        plans.removeAll()
        let order = stepIDs
        withoutImplicitAnimations {
            for id in annotationOrder {
                annotationLayers.removeValue(forKey: id)?.forEach { $0.removeFromSuperlayer() }
                guard let annotation = annotations[id],
                      let plan = makePlan(for: annotation, id: id, order: order) else { continue }
                plans[id] = plan
                attachLayers(for: id, plan: plan, animated: id == new)
            }
        }
    }

    // MARK: - Agent cursor

    func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {
        // Before the real pointer moves (and clicks): lets the command panel step out of the way.
        UIAgentPointer.postWillMove(to: point, duration: duration)
        let glide = reduceMotion ? 0 : max(0, duration)
        let wasShown = cursorShown
        cursorShown = true
        updateWindowVisibility()

        withoutImplicitAnimations {
            for overlay in overlays {
                let badge = overlay.cursor
                guard wasShown else {
                    // Appearing (possibly mid fade-out): jump to the point and fade in.
                    badge.removeAllAnimations()
                    badge.position = point
                    badge.opacity = 1
                    badge.isHidden = false
                    OverlayDrawing.fadeIn(badge, duration: 0.12, delay: 0, now: CACurrentMediaTime())
                    continue
                }
                let from = badge.presentation()?.position ?? badge.position
                badge.position = point
                guard glide > 0 else {
                    badge.removeAnimation(forKey: "move")
                    continue
                }
                let move = CABasicAnimation(keyPath: "position")
                move.fromValue = NSValue(point: from)
                move.toValue = NSValue(point: point)
                move.duration = glide
                move.timingFunction = CAMediaTimingFunction(name: .easeOut)
                badge.add(move, forKey: "move")
            }
        }
        placeCursorName(over: wasShown ? glide : 0)
        scheduleCursorAutoHide(after: glide + Self.cursorAutoHideDelay)
    }

    /// Puts the agent's name where it covers nothing once the pointer has arrived. Decided once for a move, never on its way.
    private func placeCursorName(over duration: TimeInterval, keepsPlace: Bool = false) {
        guard let first = overlays.first else { return }
        let tip = first.cursor.position
        let screen = overlays.first { $0.quartzFrame.contains(tip) } ?? first
        let place = OverlayDrawing.cursorNamePlace(at: tip, size: first.cursorName.bounds.size, among: Array(plans.values),
                                                   in: screen.quartzFrame, current: keepsPlace ? first.cursorName.frame.origin : nil)
        withoutImplicitAnimations {
            for overlay in overlays { overlay.moveCursorName(to: place, over: duration) }
        }
    }

    func showClickRipple(at point: CGPoint) {
        let targets = overlays.filter { $0.quartzFrame.insetBy(dx: -30, dy: -30).contains(point) }
        guard !targets.isEmpty else { return }
        transientCount += 1
        updateWindowVisibility()

        let duration: CFTimeInterval = 0.35
        let fromScale: CGFloat = reduceMotion ? 1 : 0.3
        let rings = withoutImplicitAnimations {
            targets.map { overlay -> CALayer in
                let ring = Self.makeRipple(at: point, scale: overlay.scale, fromScale: fromScale, duration: duration)
                overlay.addDrawing(ring)
                return ring
            }
        }

        afterDelay(duration) { [weak self] in
            withoutImplicitAnimations { rings.forEach { $0.removeFromSuperlayer() } }
            guard let self else { return }
            self.transientCount -= 1
            self.updateWindowVisibility()
        }
    }

    /// An accent ring that expands from `fromScale` to full size while fading out.
    private static func makeRipple(at point: CGPoint, scale: CGFloat, fromScale: CGFloat, duration: CFTimeInterval) -> CALayer {
        let radius: CGFloat = 22
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        ring.position = point
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
        let ink = OverlayInk(look: AppearanceStore.current, onLight: OverlayInk.isOnLight)
        ring.fillColor = ink.line.withAlphaComponent(0.16).cgColor
        ring.strokeColor = ink.line.cgColor
        ring.lineWidth = CGFloat(AppearanceStore.current.weight.width)
        ring.shadowColor = ink.shadow.cgColor
        ring.shadowOpacity = ink.shadowOpacity * 0.6
        ring.shadowRadius = 2.2
        ring.shadowOffset = .zero
        ring.contentsScale = scale
        ring.opacity = 0

        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = fromScale
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "ripple")
        return ring
    }

    func hideAgentCursor() {
        cursorHideTask?.cancel()
        cursorHideTask = nil
        cursorShown = false
        withoutImplicitAnimations {
            for overlay in overlays {
                overlay.cursor.removeAllAnimations()
                overlay.cursor.isHidden = true
            }
        }
        updateWindowVisibility()
    }

    private func scheduleCursorAutoHide(after delay: TimeInterval) {
        cursorHideTask?.cancel()
        cursorHideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.fadeOutCursor()
        }
    }

    private func fadeOutCursor() {
        guard cursorShown else { return }
        cursorShown = false
        transientCount += 1
        withoutImplicitAnimations {
            for overlay in overlays {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = overlay.cursor.presentation()?.opacity ?? 1
                fade.toValue = 0
                fade.duration = 0.2
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                overlay.cursor.opacity = 0
                overlay.cursor.add(fade, forKey: "fadeOut")
            }
        }
        afterDelay(0.2) { [weak self] in
            guard let self else { return }
            self.transientCount -= 1
            // The cursor may have been shown again while fading.
            if !self.cursorShown {
                withoutImplicitAnimations { self.overlays.forEach { $0.cursor.isHidden = true } }
            }
            self.updateWindowVisibility()
        }
    }

    // MARK: - Working glow & Presentation mode

    func setWorking(_ isWorking: Bool) {
        guard isWorking != working else { return }
        working = isWorking
        syncWorkingGlow(animated: true)
    }

    private func applyStudioMode(active: Bool) {
        guard active != isStudioActive else { return }
        isStudioActive = active
        let sharingType: NSWindow.SharingType = active ? .readOnly : .none
        for overlay in overlays {
            overlay.window.sharingType = sharingType
        }
        if active {
            hideChip(animated: false)
        }
        replanAndRebuildAnnotationLayers()
        if plans.isEmpty { dismissAnchor = nil }
        updatePointerMonitors()
        syncWorkingGlow(animated: !active)
        updateWindowVisibility()
    }

    private func syncWorkingGlow(animated: Bool) {
        if shouldShowGlow {
            updateWindowVisibility()
            let breathe = !reduceMotion
            withoutImplicitAnimations {
                for overlay in overlays { overlay.setGlow(visible: true, breathing: breathe) }
            }
            return
        }

        let anyGlowVisible = overlays.contains(where: \.isGlowVisible)
        guard animated, anyGlowVisible else {
            overlays.forEach { $0.stopGlowAnimations() }
            updateWindowVisibility()
            return
        }

        withoutImplicitAnimations {
            for overlay in overlays { overlay.setGlow(visible: false, breathing: false) }
        }
        transientCount += 1
        afterDelay(OverlayScreenLayers.glowFadeDuration) { [weak self] in
            guard let self else { return }
            self.transientCount -= 1
            if !self.shouldShowGlow {
                self.overlays.forEach { $0.stopGlowAnimations() }
            }
            self.updateWindowVisibility()
        }
    }

    // MARK: - Windows

    /// Recreates one overlay window per display, re-laying out every current annotation.
    private func rebuildWindows() {
        for overlay in overlays {
            overlay.window.orderOut(nil)
            overlay.window.close()
        }
        let sharingType: NSWindow.SharingType = isStudioActive ? .readOnly : .none
        overlays = NSScreen.screens.map { OverlayScreenLayers(screen: $0, sharingType: sharingType) }
        windowsShown = false
        annotationLayers.removeAll()
        plans.removeAll()
        hideChip(animated: false)

        // Re-plan against the new screen layout (placement depends on visible frames).
        replanAndRebuildAnnotationLayers()
        if plans.isEmpty { dismissAnchor = nil }
        updatePointerMonitors()
        if shouldShowGlow {
            let breathe = !reduceMotion
            withoutImplicitAnimations {
                overlays.forEach { $0.setGlow(visible: true, breathing: breathe) }
            }
        }
        // The cursor re-appears on the next move; a stale position on a changed layout is misleading.
        cursorShown = false
        cursorHideTask?.cancel()
        cursorHideTask = nil
        updateWindowVisibility()
    }

    private var hasContent: Bool {
        !annotationOrder.isEmpty || cursorShown || shouldShowGlow || transientCount > 0
    }

    private func updateWindowVisibility() {
        let needed = hasContent
        guard !offscreen, needed != windowsShown else { return }
        windowsShown = needed
        for overlay in overlays {
            if needed { overlay.window.orderFrontRegardless() } else { overlay.window.orderOut(nil) }
        }
    }

    private func fadeOutAndRemove(_ layers: [CALayer]) {
        guard !layers.isEmpty else {
            updateWindowVisibility()
            return
        }
        transientCount += 1
        withoutImplicitAnimations {
            for layer in layers {
                OverlayDrawing.fadeOut(layer, duration: Self.fadeOutDuration)
            }
        }
        afterDelay(Self.fadeOutDuration) { [weak self] in
            withoutImplicitAnimations { layers.forEach { $0.removeFromSuperlayer() } }
            guard let self else { return }
            self.transientCount -= 1
            self.updateWindowVisibility()
        }
    }

    /// Runs `body` on the main actor after `seconds` (used to finish fades/ripples).
    private func afterDelay(_ seconds: CFTimeInterval, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            body()
        }
    }
}

/// Runs layer mutations with Core Animation's implicit actions disabled.
@MainActor
@discardableResult
private func withoutImplicitAnimations<T>(_ body: () -> T) -> T {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    return body()
}

// MARK: - Per-screen window

/// A click-through, screenshot-excluded window covering one display, plus its layers.
@MainActor
private final class OverlayScreenLayers {
    static let glowFadeDuration: CFTimeInterval = 0.25

    let window: NSWindow
    /// The screen's frame in Quartz global points.
    let quartzFrame: CGRect
    let scale: CGFloat
    /// Sublayer coordinates in this container are Quartz global.
    private let annotationContainer = CALayer()
    /// The agent cursor badge; its position is the pointer tip in Quartz global points.
    let cursor = CALayer()
    private(set) var cursorName = CALayer()
    /// Fades the glow in and out.
    private let glow = CALayer()
    /// Carries the slow breathing animation inside `glow`.
    private let glowBreath = CALayer()

    init(screen: NSScreen, sharingType: NSWindow.SharingType = .none) {
        quartzFrame = ScreenGeometry.quartzFrame(of: screen)
        scale = screen.backingScaleFactor
        let size = screen.frame.size

        let window = OverlayWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.sharingType = sharingType
        window.animationBehavior = .none
        window.setFrame(screen.frame, display: false)
        self.window = window

        // Layer-hosting view. The hosted root stays unflipped (whatever AppKit does with it); our own
        // flipped child gives top-left / y-down local coordinates like Quartz.
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        let host = NSView(frame: CGRect(origin: .zero, size: size))
        host.layer = root
        host.wantsLayer = true
        window.contentView = host

        withoutImplicitAnimations {
            let flipped = CALayer()
            flipped.isGeometryFlipped = true
            flipped.frame = root.bounds
            root.addSublayer(flipped)

            glow.frame = flipped.bounds
            glow.opacity = 0
            glow.isHidden = true
            glowBreath.frame = flipped.bounds
            // Avoid a full-screen offscreen pass while the four thin edge gradients breathe.
            glowBreath.allowsGroupOpacity = false
            glow.addSublayer(glowBreath)
            flipped.addSublayer(glow)

            // Bounds origin = the screen's Quartz origin, so sublayers use global coordinates directly.
            annotationContainer.bounds = CGRect(origin: quartzFrame.origin, size: size)
            annotationContainer.position = CGPoint(x: size.width / 2, y: size.height / 2)
            flipped.addSublayer(annotationContainer)

            cursor.bounds = .zero
            cursor.isHidden = true
            applyLook()
            annotationContainer.addSublayer(cursor)
        }
    }

    /// Builds the parts that stay for the life of the window in the look in use. The cursor keeps its place and any glow
    /// its breathing, which are animations of the layers around these.
    func applyLook() {
        glowBreath.sublayers?.forEach { $0.removeFromSuperlayer() }
        for edge in Self.edgeGradients(size: glowBreath.bounds.size) { glowBreath.addSublayer(edge) }
        cursor.sublayers?.forEach { $0.removeFromSuperlayer() }
        let place = cursorName.superlayer == nil ? OverlayDrawing.cursorNamePlace : cursorName.frame.origin
        cursorName = OverlayDrawing.buildCursorBadge(in: cursor, scale: scale, nameAt: place)
    }

    func moveCursorName(to place: CGPoint, over duration: TimeInterval) {
        let from = cursorName.presentation()?.position ?? cursorName.position
        let old = cursorName.frame.origin
        guard hypot(old.x - place.x, old.y - place.y) > 0.5 else { return }
        cursorName.frame.origin = place
        guard duration > 0 else { return cursorName.removeAnimation(forKey: "place") }
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: from)
        move.duration = duration
        move.timingFunction = CAMediaTimingFunction(name: .easeOut)
        cursorName.add(move, forKey: "place")
    }

    /// Adds a drawing (in Quartz global coordinates) beneath the cursor badge.
    func addDrawing(_ layer: CALayer) {
        annotationContainer.insertSublayer(layer, below: cursor)
    }

    func setGlow(visible: Bool, breathing: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = glow.presentation()?.opacity ?? glow.opacity
        fade.toValue = visible ? 1 : 0
        fade.duration = Self.glowFadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glow.opacity = visible ? 1 : 0
        glow.add(fade, forKey: "fade")
        guard visible else { return }
        glow.isHidden = false
        if breathing, glowBreath.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1
            breathe.toValue = 0.45
            breathe.duration = 1.8
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            glowBreath.add(breathe, forKey: "breathe")
        }
    }

    var isGlowVisible: Bool { !glow.isHidden && glow.opacity > 0 }

    /// Removes the infinite breathing animation once the glow has faded out (keeps idle CPU at zero).
    func stopGlowAnimations() {
        withoutImplicitAnimations {
            glowBreath.removeAllAnimations()
            glow.removeAllAnimations()
            glow.opacity = 0
            glow.isHidden = true
        }
    }

    /// Four thin edge gradients. Each straddles its edge with a symmetric clear → accent → clear
    /// ramp, so the visible half fades inward regardless of the gradient's unit-space orientation.
    private static func edgeGradients(size: CGSize) -> [CALayer] {
        let thickness: CGFloat = 14
        let colors = [NSColor.clear.cgColor, Brand.accent.withAlphaComponent(0.5).cgColor, NSColor.clear.cgColor]
        func gradient(_ frame: CGRect, vertical: Bool) -> CAGradientLayer {
            let layer = CAGradientLayer()
            layer.frame = frame
            layer.colors = colors
            layer.locations = [0, 0.5, 1]
            layer.startPoint = vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0, y: 0.5)
            layer.endPoint = vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 1, y: 0.5)
            return layer
        }
        return [
            gradient(CGRect(x: 0, y: -thickness, width: size.width, height: thickness * 2), vertical: true),
            gradient(CGRect(x: 0, y: size.height - thickness, width: size.width, height: thickness * 2), vertical: true),
            gradient(CGRect(x: -thickness, y: 0, width: thickness * 2, height: size.height), vertical: false),
            gradient(CGRect(x: size.width - thickness, y: 0, width: thickness * 2, height: size.height), vertical: false),
        ]
    }
}

/// Never constrained to the visible area (it must cover the menu bar and Dock), never key.
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// MARK: - Remove button

/// A small X over the drawing the user's pointer rests on; clicking it removes that drawing. The overlay
/// windows themselves stay click-through: only this 22 pt panel takes clicks, and never the agent's.
@MainActor
private final class OverlayDismissChip {
    private static let size: CGFloat = 22
    private let panel: OverlayDismissPanel
    private let onRemove: (UUID) -> Void
    private(set) var annotationID: UUID?
    private(set) var isShown = false
    private var generation = 0

    init(onRemove: @escaping (UUID) -> Void) {
        self.onRemove = onRemove
        panel = OverlayDismissPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.sharingType = .none
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        let host = OverlayDismissHostingView(rootView: OverlayDismissButton { [weak self] in self?.remove() })
        host.frame = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    var frame: NSRect { panel.frame }

    /// Events Glide posted itself (the agent's pointer).
    nonisolated static func isSynthetic(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticInput.eventTag
    }

    func show(for id: UUID, centeredAt center: NSPoint, animated: Bool) {
        annotationID = id
        generation += 1
        let origin = NSPoint(x: (center.x - Self.size / 2).rounded(), y: (center.y - Self.size / 2).rounded())
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: Self.size, height: Self.size)), display: true)
        if !isShown { panel.alphaValue = animated ? 0 : 1 }
        isShown = true
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.12 : 0
            panel.animator().alphaValue = 1
        }
    }

    func hide(animated: Bool) {
        guard isShown else { return }
        isShown = false
        annotationID = nil
        generation += 1
        guard animated else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        let current = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == current else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    private func remove() {
        guard let id = annotationID else { return }
        hide(animated: true)
        onRemove(id)
    }
}

private final class OverlayDismissPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The agent's clicks never remove the user's drawings.
    override func sendEvent(_ event: NSEvent) {
        if UISyntheticInputFilter.isSynthetic(event) { return }
        super.sendEvent(event)
    }
}

/// Clicks land on the first try (Glide is rarely the active app).
private final class OverlayDismissHostingView: NSHostingView<OverlayDismissButton> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct OverlayDismissButton: View {
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var l10n = AppLocalization.shared

    private var fill: Color { colorScheme == .dark ? Color(white: 0.14).opacity(0.95) : Color.white }
    private var rim: Color { colorScheme == .dark ? Color.white.opacity(0.2) : Color.black.opacity(0.15) }

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(width: 18, height: 18)
                .background(Circle().fill(fill))
                .overlay(Circle().strokeBorder(rim, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: 22, height: 22)
        // 22x22 chip cannot hold an in-window tooltip; no system help window on a hidden panel.
        .accessibilityLabel(l10n.tr("overlay.remove_drawing"))
    }
}
