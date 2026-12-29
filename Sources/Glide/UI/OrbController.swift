import AppKit
import Combine
import QuartzCore
import SwiftUI
import GlideCore

/// The floating orb: a second face of the command bar. It shows what the bar's model says, opens the bar, stops through
/// the bar's own Stop and shows an answer that comes while the bar is away. It starts, approves and hears nothing itself.
@MainActor
final class OrbController: NSObject {
    private let bar: CommandPanelController
    private let settings: AppSettings
    private let studioMode: GlideStudioMode
    private let standby: StandbyUIState
    private let defaults: UserDefaults?
    private let screens: @MainActor () -> [OrbScreen]
    /// What the main shortcut does.
    private let toggleBar: @MainActor () -> Void
    private let openAppearance: @MainActor () -> Void
    private let openSkills: @MainActor () -> Void
    private let offscreen: Bool

    let stage = OrbStageModel()
    let bubble = OrbBubbleModel()
    private let orbSurface: OrbSurface
    private let bubbleSurface: OrbSurface
    private let bubbleHost: OrbHostingView<OrbBubbleCard>
    private let orbHost: OrbHostingView<OrbStage>
    private let cardHost = OrbHostingView(rootView: AnyView(EmptyView()))
    private let cardSurface: OrbSurface
    /// The pairs of model and level used lately; for the whole life of the app.
    private let recents: RecentModelPairs

    // Seams for tests.
    var mouseLocation: @MainActor () -> NSPoint = { NSEvent.mouseLocation }
    var announce: @MainActor (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    /// Presses in every window: of other apps and of Hyperglide's own.
    var watchPresses: (@escaping (NSEvent) -> Void) -> [Any] = { handle in
        [NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: handle),
         NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
             handle(event)
             return event
         }].compactMap { $0 }
    }
    var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var reduceMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var subscriptions: Set<AnyCancellable> = []
    private var levelSubscription: AnyCancellable?
    private var isStarted = false
    private var refreshScheduled = false
    private(set) var status = OrbStatus(state: .idle, text: nil, symbol: "", canStop: false)

    private var places: OrbPlaces
    private var screen: OrbScreen?
    private(set) var center: CGPoint = .zero

    static let doneTime: TimeInterval = 1.3
    static let stoppedTime: TimeInterval = 3.8

    init(bar: CommandPanelController, settings: AppSettings, defaults: UserDefaults? = .standard, offscreen: Bool = false,
         screens: @escaping @MainActor () -> [OrbScreen] = OrbScreen.connected,
         recents: RecentModelPairs? = nil,
         studioMode: GlideStudioMode? = nil,
         standby: StandbyUIState? = nil,
         toggleBar: @escaping @MainActor () -> Void,
         openAppearance: @escaping @MainActor () -> Void,
         openSkills: @escaping @MainActor () -> Void = {}) {
        self.bar = bar
        self.settings = settings
        let resolvedStudio = studioMode ?? .shared
        self.studioMode = resolvedStudio
        self.standby = standby ?? StandbyUIState()
        self.defaults = defaults
        self.offscreen = offscreen
        self.screens = screens
        self.toggleBar = toggleBar
        self.openAppearance = openAppearance
        self.openSkills = openSkills
        places = .load(from: defaults)
        stage.style = settings.appearance
        bubble.style = settings.appearance
        self.recents = recents ?? RecentModelPairs(defaults: defaults)
        orbHost = OrbHostingView(rootView: OrbStage(model: stage))
        cardSurface = OrbSurface(content: cardHost, size: Self.cardWindowSize, offscreen: offscreen)
        orbSurface = OrbSurface(content: orbHost,
                                size: OrbStage.windowSize(stage.body), offscreen: offscreen)
        bubbleHost = OrbHostingView(rootView: OrbBubbleCard(model: bubble))
        bubbleSurface = OrbSurface(content: bubbleHost, size: Self.bubbleWindowSize, offscreen: offscreen, hasShadow: true)
        super.init()
        for host in [bubbleHost, orbHost, cardHost] as [any OrbHosting] { host.sizingOptions = [] }
        cardSurface.panel.onEvent = { [weak self] event in self?.cardEvent(event) ?? false }
        orbSurface.panel.appearance = nil
        orbHost.onHover = { [weak self] inside in self?.orbHovered(inside) }
        orbSurface.panel.onEvent = { [weak self] event in self?.orbEvent(event) ?? false }
        bubbleSurface.panel.onEvent = { [weak self] event in self?.bubblePressed(event); return false }
        bubbleSurface.panel.afterEvent = { [weak self] event in self?.bubbleReleased(event) }
        wireViews()
        applyOrbCaptureVisibility(allowed: resolvedStudio.showOrbInCapture)
        applyBubbleCaptureVisibility(allowed: resolvedStudio.showBubbleInCapture)
        resolvedStudio.$showOrbInCapture
            .removeDuplicates()
            .sink { [weak self] allowed in
                self?.applyOrbCaptureVisibility(allowed: allowed)
            }
            .store(in: &subscriptions)
        resolvedStudio.$showBubbleInCapture
            .removeDuplicates()
            .sink { [weak self] allowed in
                self?.applyBubbleCaptureVisibility(allowed: allowed)
            }
            .store(in: &subscriptions)
    }

    private func applyOrbCaptureVisibility(allowed: Bool) {
        let target: NSWindow.SharingType = allowed ? .readOnly : .none
        if orbSurface.panel.sharingType != target {
            orbSurface.panel.sharingType = target
        }
    }

    private func applyBubbleCaptureVisibility(allowed: Bool) {
        let target: NSWindow.SharingType = allowed ? .readOnly : .none
        if bubbleSurface.panel.sharingType != target {
            bubbleSurface.panel.sharingType = target
        }
    }

    private func wireViews() {
        stage.onPress = { [weak self] in self?.press() }
        stage.onStop = { [weak self] in self?.stop() }
        stage.onTurnOffAccess = { [weak self] in self?.remote?.turnOff() }
        stage.onGoHome = { [weak self] in self?.goHome() }
        stage.onOpenCard = { [weak self] in self?.toggleCard() }
        bubble.onClose = { [weak self] in self?.closeBubble() }
        bubble.onPin = { [weak self] in self?.togglePin() }
        bubble.onExpand = { [weak self] in
            guard let self else { return }
            self.bubble.isExpanded = true
            self.startReading()
        }
        bubble.onCopy = { [weak self] in
            guard let self else { return }
            SettingsCommandClipboard.writeToPasteboard(self.bubble.text)
        }
        bubble.onOpenBar = { [weak self] in self?.press() }
        bubble.onHeight = { [weak self] height in self?.bubbleHeightChanged(height) }
        bubbleHost.onHover = { [weak self] inside in self?.bubbleHovered(inside) }
    }

    // MARK: On and off

    /// The orb is on the screen (or covered by the bar for now).
    private(set) var isOn = false

    /// From now on the orb follows the setting. Called once setup is finished; until then nothing is watched.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        // An answer from before belongs to the bar.
        passed = bar.model.latestReply.map { Passed(id: $0.id, text: $0.text) }
        bar.orbFrame = { [weak self] in
            guard let self, self.isOn else { return nil }
            // The row under the orb goes away once the bar has its own.
            return self.bar.model.showsAccess ? self.orbFrame : self.orbFrame.union(self.accessFrame ?? .null)
        }
        bar.showsReplyElsewhere = { [weak self] in self?.isOn ?? false }
        bar.onBarChanged = { [weak self] in self?.barChanged() }
        bar.onConversationCleared = { [weak self] in self?.forgetAnswer() }
        barWasVisible = bar.isVisible
        settings.$appearance.sink { [weak self] style in MainActor.assumeIsolated { self?.apply(style) } }.store(in: &subscriptions)
        bar.model.objectWillChange.sink { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }.store(in: &subscriptions)
        standby.objectWillChange.sink { [weak self] in MainActor.assumeIsolated { self?.scheduleRefresh() } }.store(in: &subscriptions)
        AppLocalization.shared.$revision.dropFirst().sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleRefresh() } }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.screensChanged() } }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UIAgentPointer.willMoveNotification)
            .sink { [weak self] note in
                guard let move = UIAgentPointer.move(from: note) else { return }
                MainActor.assumeIsolated { self?.agentPointerWillMove(to: move.point, duration: move.duration) }
            }.store(in: &subscriptions)
        refresh()
    }

    private func apply(_ style: AppearanceStyle) {
        let resized = OrbBody(style) != stage.body
        if stage.style != style { stage.style = style }
        if bubble.style != style { bubble.style = style }
        if style.showsOrb != isOn {
            isOn = style.showsOrb
            if isOn {
                takePlace()
                // Turned on in the middle of a conversation: what was already said stays in the bar.
                if bar.model.isWritingReply == false { passed = bar.model.latestReply.map { Passed(id: $0.id, text: $0.text) } }
            } else {
                stopMoving()
                isDragging = false
                closeCard()
                hideBubble(animated: true)
            }
            bar.orbMoved()
        } else if resized, isOn {
            takePlace()
            bar.orbMoved()
        }
        refresh()
    }

    // MARK: Following the bar

    /// Once per turn of the run loop, after the model has its new values.
    private func scheduleRefresh() {
        guard isOn, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.refreshScheduled else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        refreshScheduled = false
        stage.reduceMotion = reduceMotion()
        bubble.reduceMotion = stage.reduceMotion
        guard isOn else {
            forgetEnding()
            follow(level: false)
            if stage.state != .idle { stage.state = .idle }
            if stage.label != nil { stage.label = nil }
            if stage.showsStop { stage.showsStop = false }
            updateAccess()
            orbSurface.hide(fade: 0.14)
            return
        }
        // The agent types into whichever window has the keyboard: never this one.
        if isCardOpen, bar.isVisible || (cardSurface.panel.takesKeyboard && OrbModelCard.isLocked(bar.model)) { closeCard() }
        let previous = status
        status = OrbStatus.resolve(inputs())
        follow(level: status.state.isListening)
        if stage.state != status.state { stage.state = status.state }
        if stage.showsStop != status.canStop { stage.showsStop = status.canStop }
        updateOpener()
        updateAccess()
        updateBubble()
        updateLabel()
        updateVisibility()
        if !status.state.isSameKind(as: previous.state) { announceState() }
    }

    private var transientNotice: String?
    private var transientNoticeTask: Task<Void, Never>?

    /// Shows a short transient notice in the orb's pill (e.g. standby toggled or "Too long, say it shorter")
    /// when the bar is hidden, clearing itself automatically. Never shows conversation content.
    func showTransientNotice(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transientNoticeTask?.cancel()
        transientNotice = trimmed
        refresh()
        transientNoticeTask = Task { @MainActor [weak self] in
            guard let sleep = self?.sleep else { return }
            do { try await sleep(Self.stoppedTime) } catch { return }
            guard let self, self.transientNotice == trimmed else { return }
            self.transientNotice = nil
            self.transientNoticeTask = nil
            self.refresh()
        }
    }

    private func inputs() -> OrbStatus.Inputs {
        let model = bar.model
        return .init(phase: model.phase, listening: model.isListening, level: Double(bar.meter.level),
                     transcribing: model.settlingTranscript != nil, asksConsent: model.confirmation != nil,
                     asksAboutVoice: model.appleSpeechRequestID != nil || model.standbyConsentCard != nil,
                     standby: standby.orbDisplay, transientNotice: transientNotice,
                     asksHandover: model.handoverOffer != nil,
                     clip: model.clipStatus?.stage,
                     writingReply: model.isWritingReply, ending: currentEnding(), remoteTask: model.remoteTask, activity: model.displayActivity,
                     escapeArmed: model.escapeArmed)
    }

    /// The loudness reaches the orb only while it listens.
    private func follow(level: Bool) {
        guard level != (levelSubscription != nil) else { return }
        levelSubscription = !level ? nil : bar.meter.$level.dropFirst().removeDuplicates().sink { [weak self] level in
            MainActor.assumeIsolated {
                guard let self, self.stage.state.isListening else { return }
                self.stage.state = .listening(level: min(max(Double(level), 0), 1))
            }
        }
    }

    private func updateLabel() {
        guard let text = status.text, !bar.isVisible, !isBubbleShown, !isCardOpen else {
            if stage.label != nil { stage.label = nil }
            return
        }
        // Past the row with remote access, or on the other side of the orb when there is no room for both.
        var taken = orbFrame
        if let accessFrame { taken = CGRect(x: taken.minX, y: min(taken.minY, accessFrame.minY), width: taken.width, height: taken.union(accessFrame).height) }
        let place = screen.map {
            OrbPlacement.label(orb: taken, width: OrbStage.labelWidth(text), height: OrbStage.labelHeight, visible: $0.visible)
        }
        var label = OrbStageModel.Label(text: text, symbol: status.symbol, shift: place?.shift ?? 0, above: place?.above ?? false)
        if let access = stage.access, access.above == label.above { label.beyond = OrbAccessRow.height + OrbStage.labelGap }
        if stage.label != label { stage.label = label }
    }

    // MARK: Remote access

    private weak var remote: RemoteAccess?
    /// While the row is there.
    private var accessPresses: [Any] = []

    /// From now on the orb shows it while it is on.
    func follow(_ remote: RemoteAccess) {
        self.remote = remote
        remote.$status.sink { [weak self] _ in MainActor.assumeIsolated { self?.scheduleRefresh() } }.store(in: &subscriptions)
    }

    /// In one place at a time: the open bar has a row of its own. Here its place depends only on where the orb stands, so the button never
    /// moves for anything else.
    private func updateAccess() {
        let next = isOn && !(bar.isVisible && bar.model.showsAccess) ? remote?.status.map { status in
            let place = screen.map {
                OrbPlacement.label(orb: orbFrame, width: OrbAccessRow.width(minutes: status.minutesLeft), height: OrbAccessRow.height, visible: $0.visible)
            }
            return OrbStageModel.Access(minutes: status.minutesLeft, shift: place?.shift ?? 0, above: place?.above ?? false)
        } : nil
        guard stage.access != next else { return }
        let isNews = (stage.access == nil) != (next == nil)
        stage.access = next
        if isNews {
            accessPresses.forEach(NSEvent.removeMonitor)
            accessPresses = next == nil ? [] : watchPresses { [weak self] event in MainActor.assumeIsolated { self?.pressedElsewhere(event) } }
        }
        guard isNews, isOn else { return }
        // The window grows or shrinks around the orb, and what stands beside it makes room.
        closeCard()
        setCenter(center)
        bar.orbMoved()
        placeBubble(again: true)
    }

    /// While the agent's pointer goes through the window, the user's press on “Turn off” goes to the window below. It counts all the same,
    /// by the event itself: the pointer may be elsewhere by now.
    private func pressedElsewhere(_ event: NSEvent) {
        guard orbSurface.isLettingThrough, event.window !== orbSurface.panel, !UISyntheticInputFilter.isSynthetic(event), let row = accessFrame else { return }
        let place = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        // As wide as the button is drawn in `OrbAccessRow`.
        let text = (L10n.tr("remote.turn_off") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
        let width = ceil(text) + 18 + 5
        guard CGRect(x: row.maxX - width, y: row.minY, width: width, height: row.height).contains(place) else { return }
        remote?.turnOff()
    }

    /// The row on the screen.
    var accessFrame: CGRect? {
        guard let access = stage.access else { return nil }
        let width = OrbAccessRow.width(minutes: access.minutes), height = OrbAccessRow.height
        let y = access.above ? orbFrame.maxY + OrbStage.labelGap : orbFrame.minY - OrbStage.labelGap - height
        return CGRect(x: center.x + access.shift - width / 2, y: y, width: width, height: height)
    }

    /// The label on the screen.
    var labelFrame: CGRect? {
        guard let label = stage.label else { return nil }
        let width = OrbStage.labelWidth(label.text), height = OrbStage.labelHeight, gap = OrbStage.labelGap + label.beyond
        let y = label.above ? orbFrame.maxY + gap : orbFrame.minY - gap - height
        return CGRect(x: center.x + label.shift - width / 2, y: y, width: width, height: height)
    }

    /// A bar standing over the orb covers it whole: the orb steps aside and comes back when the bar goes.
    private func updateVisibility() {
        let covered = !isDragging && (bar.barFrame?.intersects(orbFrame) ?? false)
        if covered {
            orbSurface.hide(fade: 0.12)
        } else {
            orbSurface.show(fade: 0.16)
        }
    }

    private func barChanged() {
        if !bar.isVisible, barWasVisible, ending?.kind == .failed { endingIsOver = true } // The bar has shown the error.
        barWasVisible = bar.isVisible
        if isOn { refresh() }
    }
    private var barWasVisible = false

    // MARK: How the last work ended

    private struct EndingMark: Equatable {
        var kind: OrbStatus.Ending
        var message: UUID?
    }
    private var ending: EndingMark?
    private var endingIsOver = false
    private var endingTask: Task<Void, Never>?

    private func currentEnding() -> OrbStatus.Ending? {
        let model = bar.model
        var mark: EndingMark?
        if !model.phase.isBusy, !model.isListening {
            if let error = model.newestError {
                if !model.errorDismissed { mark = EndingMark(kind: .failed, message: error.id) }
            } else if let outcome = model.outcome {
                mark = EndingMark(kind: outcome == .stopped ? .stopped : .done, message: model.messages.last?.id)
            }
        }
        if mark != ending {
            forgetEnding()
            ending = mark
            if let mark, mark.kind != .failed {
                let time = mark.kind == .done ? Self.doneTime : Self.stoppedTime
                endingTask = Task { @MainActor [weak self] in
                    guard let sleep = self?.sleep else { return }
                    do { try await sleep(time) } catch { return }
                    guard let self, self.ending == mark else { return }
                    self.endingTask = nil
                    self.endingIsOver = true
                    self.refresh()
                }
            }
        }
        return endingIsOver ? nil : mark?.kind
    }

    private func forgetEnding() {
        endingTask?.cancel()
        endingTask = nil
        ending = nil
        endingIsOver = false
    }

    // MARK: Actions

    /// A click: exactly what the main shortcut does.
    func press() { toggleBar() }

    /// The one Stop of the app, the same as in the bar.
    func stop() { bar.stopFromOutside() }

    func goHome() {
        guard isOn, let screen else { return }
        places.last = screen.id
        places.places[screen.id] = nil
        places.save(to: defaults)
        move(to: OrbPlacement.home(stage.body, on: screen))
    }

    func hide() { settings.appearance.showsOrb = false }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        CaptureMenuVisibility.shared.alwaysHide(menu)
        let model = StatusMenuItem(title: L10n.tr("orb.menu.model")) { [weak self] in self?.openCard() }
        model.isEnabled = canOpenCard
        menu.addItem(model)
        menu.addItem(StatusMenuItem(title: L10n.tr("orb.menu.show_bar")) { [weak self] in self?.showBar() })
        menu.addItem(StatusMenuItem(title: L10n.tr("orb.menu.skills")) { [weak self] in self?.openSkills() })
        if let status = standby.menuStatusLine {
            let statusItem = NSMenuItem(title: status.title, action: nil, keyEquivalent: "")
            statusItem.isEnabled = false
            statusItem.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)
            menu.addItem(statusItem)
        }
        menu.addItem(StatusMenuItem(title: standby.menuToggleTitle) { [weak self] in
            guard let self else { return }
            self.standby.requestToggle(!self.standby.isEnabled)
        })
        let home = StatusMenuItem(title: L10n.tr("orb.menu.home")) { [weak self] in self?.goHome() }
        home.isEnabled = !isAtHome
        menu.addItem(home)
        menu.addItem(.separator())
        menu.addItem(StatusMenuItem(title: L10n.tr("orb.menu.look")) { [weak self] in self?.openAppearance() })
        menu.addItem(StatusMenuItem(title: L10n.tr("orb.menu.hide")) { [weak self] in self?.hide() })
        return menu
    }

    /// Shows the bar, never hides it.
    private func showBar() {
        if bar.isVisible { bar.focusInput() } else { toggleBar() }
    }

    private var isAtHome: Bool {
        guard let screen else { return true }
        let home = OrbPlacement.home(stage.body, on: screen)
        return hypot(center.x - home.x, center.y - home.y) < 1
    }

    // MARK: Place

    var orbFrame: CGRect {
        stage.body.frame(at: center)
    }

    /// Stands where it was left on the display it was left on; when that one is gone, on the main one.
    private func takePlace() {
        stopMoving()
        let connected = screens()
        guard let target = places.screen(in: connected) else { return }
        screen = target
        setCenter(places.center(on: target, stage.body))
    }

    private func screensChanged() {
        guard isOn else { return }
        isDragging = false
        closeCard()
        takePlace()
        bar.orbMoved()
        placeBubble(again: true)
        refresh()
    }

    private func setCenter(_ point: CGPoint) {
        center = point
        updateAccess()
        let size = OrbStage.windowSize(stage.body, hasAccess: stage.access != nil)
        orbSurface.setFrame(NSRect(x: (point.x - size.width / 2).rounded(), y: (point.y - size.height / 2).rounded(),
                                   width: size.width, height: size.height))
        let body = stage.body
        orbHost.hoverRect = CGRect(x: size.width / 2 - body.reach, y: (size.height - body.size) / 2,
                                   width: body.reach + body.side + 4, height: body.size)
        updateLabel()
        placeBubble()
    }

    private var springs: (x: OrbSpring, y: OrbSpring)?
    private var displayLink: CADisplayLink?
    private var lastFrame: CFTimeInterval?

    private func move(to target: CGPoint, velocity: CGVector = .zero) {
        guard !reduceMotion(), !offscreen, orbSurface.isShown, let view = orbSurface.panel.contentView else {
            stopMoving()
            setCenter(target)
            settled()
            return
        }
        springs = (OrbSpring(value: center.x, velocity: velocity.dx, target: target.x),
                   OrbSpring(value: center.y, velocity: velocity.dy, target: target.y))
        lastFrame = nil
        guard displayLink == nil else { return }
        let link = view.displayLink(target: self, selector: #selector(stepMove))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func stepMove(_ link: CADisplayLink) {
        guard var moving = springs else { return stopMoving() }
        let time = lastFrame.map { link.timestamp - $0 } ?? link.duration
        lastFrame = link.timestamp
        moving.x.step(time)
        moving.y.step(time)
        springs = moving
        guard moving.x.isSettled, moving.y.isSettled else {
            setCenter(CGPoint(x: moving.x.value, y: moving.y.value))
            return
        }
        stopMoving()
        setCenter(CGPoint(x: moving.x.target, y: moving.y.target))
        settled()
    }

    private func stopMoving() {
        displayLink?.invalidate()
        displayLink = nil
        springs = nil
        lastFrame = nil
    }

    private func settled() {
        bar.orbMoved()
        placeBubble(again: true)
        refresh()
    }

    // MARK: Click and drag

    private struct Press {
        var mouse: CGPoint
        var center: CGPoint
        /// The last few points of the drag, for its speed at the end.
        var trail: [(time: TimeInterval, point: CGPoint)]
    }
    private var pressed: Press?
    private(set) var isDragging = false

    /// The ball, or as wide as the open clasp gets: only drawn pixels bring a press here at all.
    private func isOnOrb(_ point: CGPoint) -> Bool {
        let body = stage.body, x = max(0, abs(point.x - center.x) - (body.reach - body.size / 2))
        return hypot(x, point.y - center.y) <= body.size / 2 + 1
    }

    /// Only the orb itself; Stop is an ordinary button.
    private func orbEvent(_ event: NSEvent) -> Bool {
        let mouse = mouseLocation()
        if event.type == .leftMouseDown || event.type == .rightMouseDown, !openerFrame.contains(mouse) { closeCard() }
        switch event.type {
        case .rightMouseDown where isOnOrb(mouse), .leftMouseDown where isOnOrb(mouse) && event.modifierFlags.contains(.control):
            if !offscreen, let view = orbSurface.panel.contentView {
                NSMenu.popUpContextMenu(makeMenu(), with: event, for: view)
            }
            return true
        case .leftMouseDown where isOnOrb(mouse):
            stopMoving()
            stage.isPressed = true
            pressed = Press(mouse: mouse, center: center, trail: [(event.timestamp, mouse)])
            return true
        case .leftMouseDragged:
            guard var press = pressed else { return false }
            if !isDragging, hypot(mouse.x - press.mouse.x, mouse.y - press.mouse.y) < 4 { return true }
            if !isDragging {
                isDragging = true
                updateOpener()
                stage.isPressed = false
            }
            press.trail.append((event.timestamp, mouse))
            if press.trail.count > 5 { press.trail.removeFirst() }
            pressed = press
            stretch(for: Self.speed(of: press))
            let wanted = CGPoint(x: press.center.x + mouse.x - press.mouse.x, y: press.center.y + mouse.y - press.mouse.y)
            if let under = OrbPlacement.screen(at: mouse, in: screens()) {
                screen = under
                setCenter(OrbPlacement.clamp(wanted, stage.body, on: under))
            }
            return true
        case .leftMouseUp:
            guard let press = pressed else { return false }
            pressed = nil
            stage.isPressed = false
            if isDragging { drop(press) } else { clicked(event.clickCount) }
            return true
        default:
            return false
        }
    }

    private static func speed(of press: Press) -> CGVector {
        guard let first = press.trail.first, let last = press.trail.last else { return .zero }
        let time = max(0.016, last.time - first.time)
        return CGVector(dx: (last.point.x - first.point.x) / time, dy: (last.point.y - first.point.y) / time)
    }

    private var relaxing: Task<Void, Never>?

    /// The ball gives with the hand and is round again as soon as the hand rests.
    private func stretch(for speed: CGVector) {
        guard !stage.reduceMotion, !offscreen else { return }
        stage.stretch = OrbStage.stretch(for: speed)
        relaxing?.cancel()
        relaxing = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            self?.relax()
        }
    }

    private func relax() {
        relaxing?.cancel()
        relaxing = nil
        if stage.stretch != .zero { stage.stretch = .zero }
    }

    private func drop(_ press: Press) {
        isDragging = false
        updateOpener()
        relax()
        guard let screen else { return }
        let speed = Self.speed(of: press)
        // It glides a little further the way it was thrown.
        let target = places.put(CGPoint(x: center.x + speed.dx * 0.09, y: center.y + speed.dy * 0.09), on: screen, stage.body)
        places.save(to: defaults)
        move(to: target, velocity: speed)
    }

    private func clicked(_ count: Int) {
        guard count == 2 else {
            if count == 1 { press() }
            return
        }
        // The first click already acted. Away from home a double click means "go home", so that one is taken back; at
        // home there is nowhere to go and the bar stays as the first click left it.
        guard !isAtHome else { return }
        press()
        goHome()
    }

    // MARK: The agent's pointer

    /// Like the bar: the screenshots and the element list leave these windows out, so what is under them is fair game.
    private func agentPointerWillMove(to point: CGPoint, duration: TimeInterval) {
        // The user's own drag of the orb goes on; the agent waits for the user's mouse anyway.
        guard isOn, pressed == nil else { return }
        hoverSuppressedUntil = ProcessInfo.processInfo.systemUptime + max(0, duration) + CommandBarTiming.hoverSuppression
        let point = ScreenGeometry.cocoaPoint(fromQuartz: point)
        let hold = max(0, duration) + CommandPanelController.clickThroughSlack
        if visibleOrbParts.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(point) }) { orbSurface.letThrough(for: hold) }
        if isCardOpen, cardSurface.panel.frame.contains(point) { cardSurface.letThrough(for: hold) }
        if isBubbleShown, bubbleFrame.insetBy(dx: -8, dy: -8).contains(point) { bubbleSurface.letThrough(for: hold) }
    }

    private var openerFrame: CGRect {
        guard stage.showsOpener else { return .null }
        let side = OrbPlacement.openerDiameter + 2 * OrbPlacement.stopGap
        return CGRect(x: center.x + stage.body.reach, y: center.y - side / 2, width: side, height: side)
    }

    private var visibleOrbParts: [CGRect] {
        var parts = [orbFrame.insetBy(dx: orbFrame.width / 2 - stage.body.reach, dy: 0), openerFrame]
        if stage.showsStop {
            let side = OrbPlacement.stopDiameter
            parts.append(CGRect(x: center.x - stage.body.side, y: center.y - side / 2, width: side, height: side))
        }
        return parts + [labelFrame, accessFrame].compactMap { $0 }
    }
    private var hoverSuppressedUntil: TimeInterval = 0

    // MARK: The model card

    private(set) var isCardOpen = false
    private var clickMonitors: [Any] = []
    private var cardObserver: AnyCancellable?
    private var isOrbHovered = false
    private var cardOpenings = 0
    private var replyBeforeCard: Passed?

    /// The bar goes when the card opens. Not while that would decline a waiting question or end listening.
    private var canOpenCard: Bool {
        !bar.hasPendingConfirmation && !bar.model.isListening && bar.model.clipStatus?.isCapturing != true
    }

    private static var cardWindowSize: CGSize {
        // The tallest card (a chip row, the levels and the longest list) with room to spare; empty pixels take no clicks.
        CGSize(width: OrbModelCard.width + 2 * OrbModelCard.shadowMargin, height: 640 + 2 * OrbModelCard.shadowMargin)
    }

    private func orbHovered(_ inside: Bool) {
        guard !inside || ProcessInfo.processInfo.systemUptime >= hoverSuppressedUntil else { return }
        isOrbHovered = inside
        updateOpener()
    }

    private func updateOpener() {
        let shows = isOn && (isCardOpen || (isOrbHovered && canOpenCard)) && !isDragging
        if stage.showsOpener != shows { stage.showsOpener = shows }
    }

    func toggleCard() { if isCardOpen { closeCard() } else { openCard() } }

    func openCard() {
        guard isOn, !isCardOpen, canOpenCard, let screen else { return }
        if bar.isVisible {
            bar.hide()
            // The row comes back under the orb before the card takes its place.
            updateAccess()
        }
        isCardOpen = true
        replyBeforeCard = bar.model.latestReply.map { Passed(id: $0.id, text: $0.text) }
        cardOpenings += 1
        let card = OrbModelCard(model: bar.model, recents: recents, onClose: { [weak self] in self?.closeCard() })
            .followsLook()
        let height = NSHostingView(rootView: card).fittingSize.height
        // Another model may bring its levels while the card is open.
        let place = OrbPlacement.bubble(at: center, body: stage.body, width: OrbModelCard.width, reserve: min(height + 90, screen.visible.height - 2 * OrbPlacement.edge),
                                        visible: screen.visible, access: accessFrame)
        let margin = OrbModelCard.shadowMargin, size = Self.cardWindowSize
        cardSurface.setFrame(NSRect(x: place.topLeft.x - margin, y: place.topLeft.y + margin - size.height, width: size.width, height: size.height))
        // A new identity each time: the card opens and reads the pairs anew.
        cardHost.rootView = AnyView(card.id(cardOpenings).padding(margin).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).inWindowHintHost())
        // Model card always stays hidden from capture, regardless of orb or bubble capture toggles.
        cardSurface.panel.sharingType = .none
        let takesKeyboard = !OrbModelCard.isLocked(bar.model)
        cardSurface.panel.takesKeyboard = takesKeyboard
        cardSurface.show(fade: 0)
        if !offscreen {
            if takesKeyboard { cardSurface.panel.makeKey() }
            watchClicksElsewhere()
        }
        updateOpener()
        refresh()
    }

    func closeCard() {
        guard isCardOpen else { return }
        isCardOpen = false
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
        cardObserver = nil
        cardSurface.hide(fade: 0.12) { [weak self] in self?.cardHost.rootView = AnyView(EmptyView()) }
        updateOpener()
        scheduleRefresh()
    }

    /// Only while the card is open.
    private func watchClicksElsewhere() {
        let presses: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let others = NSEvent.addGlobalMonitorForEvents(matching: presses) { [weak self] event in
            MainActor.assumeIsolated {
                if !UISyntheticInputFilter.isSynthetic(event) { self?.closeCard() }
            }
        }
        // The orb's window decides on its own presses, so its opener can close the card.
        let own = NSEvent.addLocalMonitorForEvents(matching: presses) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window !== self.cardSurface.panel, event.window !== self.orbSurface.panel else { return }
                self.closeCard()
            }
            return event
        }
        clickMonitors = [others, own].compactMap { $0 }
        cardObserver = NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: cardSurface.panel)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.closeCard() } }
    }

    private func cardEvent(_ event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 53 {
            closeCard()
            return true
        }
        return false
    }

    /// A request is about to be sent with the model and the level in use.
    func willSubmit() { recents.note(model: bar.model.modelID, effort: bar.model.effort) }

    // MARK: The bubble

    /// The part of the conversation the user has already seen in the bar or closed.
    private struct Passed: Equatable {
        var id: UUID
        var text: String
        /// Closed while it was being written: the rest of it stays closed too.
        var untilWritten = false
    }
    private var passed: Passed?
    private(set) var isBubbleShown = false
    private var bubbleReply: UUID?
    private var bubblePlace: OrbPlacement.Bubble?
    private var bubbleGeneration = 0
    private var readingTask: Task<Void, Never>?
    private var readingEnds: TimeInterval?
    private var isBubbleHovered = false
    private var announcedReply: (id: UUID, text: String)?

    private static var bubbleWindowSize: CGSize {
        CGSize(width: OrbBubbleCard.widest + 2 * OrbBubbleCard.margin, height: OrbBubbleCard.tallest + 2 * OrbBubbleCard.margin)
    }

    /// Long enough to read it: 6 s and 40 ms for each character, at most a minute.
    static func readingTime(_ text: String) -> TimeInterval { min(60, 6 + 0.04 * Double(text.count)) }

    /// An answer is in one place: in the bar while the bar is on the screen, else here.
    private func updateBubble() {
        let model = bar.model, reply = model.latestReply, writing = model.isWritingReply
        if model.remoteTask != nil {
            if isBubbleShown { hideBubble(animated: true, keepsPin: true) }
            return
        }
        if isCardOpen {
            if let reply, Passed(id: reply.id, text: reply.text) != replyBeforeCard {
                // Nothing would show an answer that comes now: the card makes room for it.
                closeCard()
                return
            }
            // It comes back when the card closes.
            hideBubble(animated: true, keepsPin: true)
            return
        }
        guard !bar.isVisible else {
            if let reply { passed = Passed(id: reply.id, text: reply.text) }
            if isBubbleShown { hideBubble(animated: true, keepsPin: true) }
            return
        }
        guard let reply else {
            // A new request: the old answer goes, unless the user pinned it.
            if isBubbleShown, !bubble.isPinned { hideBubble(animated: true) }
            if !isBubbleShown, bubble.isPinned, !bubble.text.isEmpty { openBubble() }
            updateBubbleStatus(writing: false)
            return
        }
        if var seen = passed, seen.id == reply.id {
            if seen.untilWritten {
                seen.text = reply.text
                seen.untilWritten = writing
                passed = seen
            }
            // After the bar goes only a pinned answer comes back.
            guard reply.text.count > seen.text.count || isBubbleShown || bubble.isPinned else { return }
        }
        let isNew = bubbleReply != reply.id, textChanged = isNew || bubble.text != reply.text
        if isNew {
            bubbleReply = reply.id
            bubble.isExpanded = false
        }
        if textChanged {
            // Measuring all the text again with every word would only find what a reply being written gets anyway.
            let fit = writing ? nil : OrbBubbleCard.fit(reply.text), stays = isBubbleShown && !isNew
            let width = fit?.width ?? OrbBubbleCard.widest
            // The left edge stays: a shown card may only get wider, and never folds into one line.
            bubble.width = stays ? max(bubble.width, width) : width
            bubble.isOneLine = fit?.oneLine == true && !stays
            bubble.text = reply.text
        }
        let finished = bubble.isWriting && !writing
        if bubble.isWriting != writing { bubble.isWriting = writing }
        if !isBubbleShown { openBubble() } else if isNew { placeBubble(again: true) }
        updateBubbleStatus(writing: writing)
        if writing {
            stopReading()
        } else if textChanged || finished || (readingTask == nil && readingEnds == nil) {
            startReading()
            announceReply(reply.id, reply.text)
        }
    }

    private func updateBubbleStatus(writing: Bool) {
        let goesOn = bar.model.phase.isBusy || writing
        let next = goesOn ? status.text.map { OrbStageModel.Label(text: $0, symbol: status.symbol) } : nil
        if bubble.status != next { bubble.status = next }
        if next != nil, bubble.isOneLine { bubble.isOneLine = false }
    }

    private func openBubble() {
        isBubbleShown = true
        bubbleGeneration += 1
        if !bubble.isPinned { bubble.isExpanded = false }
        placeBubble(again: true)
        bubbleHost.layoutSubtreeIfNeeded()
        bubbleSurface.show(fade: 0)
        let generation = bubbleGeneration
        withAnimation(bubble.reduceMotion ? .linear(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.78)) {
            bubble.isOpen = true
        } completion: { [weak self] in
            // The window's shadow has the shape the card had when it was last asked for.
            guard let self, self.bubbleGeneration == generation else { return }
            self.bubbleSurface.panel.invalidateShadow()
        }
    }

    private func hideBubble(animated: Bool, keepsPin: Bool = false) {
        stopReading()
        isBubbleHovered = false
        if !keepsPin { bubble.isPinned = false }
        guard isBubbleShown else { return }
        isBubbleShown = false
        bubbleGeneration += 1
        guard animated, !offscreen else {
            bubble.isOpen = false
            bubbleSurface.hide(fade: 0)
            return
        }
        withAnimation(.easeIn(duration: 0.14)) { bubble.isOpen = false }
        bubbleSurface.hide(fade: 0.14)
    }

    /// Follows the orb. `again` also picks the side again; while the orb only moves, the bubble keeps its side.
    private func placeBubble(again: Bool = false) {
        guard isBubbleShown, let screen else { return }
        var place = OrbPlacement.bubble(at: center, body: stage.body, width: bubble.width, visible: screen.visible, access: accessFrame)
        if !again, let old = bubblePlace, old.side != place.side { place = old }
        bubblePlace = place
        if bubble.side != place.side { bubble.side = place.side }
        if bubble.maxHeight != place.maxHeight { bubble.maxHeight = place.maxHeight }
        let birth = min(max((center.x - place.topLeft.x) / bubble.width, 0), 1)
        if bubble.birthX != birth { bubble.birthX = birth }
        let size = Self.bubbleWindowSize, margin = OrbBubbleCard.margin
        bubbleSurface.setFrame(NSRect(x: place.topLeft.x - margin, y: place.topLeft.y + margin - size.height,
                                      width: size.width, height: size.height))
    }

    private var bubbleHeight: CGFloat = 0

    private func bubbleHeightChanged(_ height: CGFloat) {
        guard height != bubbleHeight else { return }
        bubbleHeight = height
        bubbleHost.hoverRect = CGRect(x: OrbBubbleCard.margin, y: OrbBubbleCard.margin, width: bubble.width, height: height)
        if isBubbleShown, bubble.isOpen { bubbleSurface.panel.invalidateShadow() }
    }

    /// The conversation is gone, perhaps with the account behind it: a pinned answer goes, too.
    private func forgetAnswer() {
        hideBubble(animated: false)
        bubble.text = ""
        bubbleReply = nil
        passed = nil
        replyBeforeCard = nil
        announcedReply = nil
    }

    private func closeBubble() {
        if let id = bubbleReply { passed = Passed(id: id, text: bubble.text, untilWritten: bar.model.isWritingReply) }
        hideBubble(animated: true)
        updateLabel()
    }

    private func togglePin() {
        bubble.isPinned.toggle()
        if bubble.isPinned { stopReading() } else if !bubble.isWriting { startReading() }
    }

    /// The card on the screen.
    var bubbleFrame: CGRect {
        let window = bubbleSurface.panel.frame, margin = OrbBubbleCard.margin
        return CGRect(x: window.minX + margin, y: window.maxY - margin - bubbleHeight, width: bubble.width, height: bubbleHeight)
    }

    /// Without the buttons under the text.
    private var bubbleTextFrame: CGRect {
        let card = bubbleFrame, footer = OrbBubbleCard.footerHeight
        if bubble.isOneLine {
            return CGRect(x: card.minX, y: card.minY, width: max(0, card.width - OrbBubbleCard.buttonsWidth - 8), height: card.height)
        }
        return CGRect(x: card.minX, y: card.minY + footer, width: card.width, height: max(0, card.height - footer))
    }
    private var bubblePress: CGPoint?

    private func bubblePressed(_ event: NSEvent) {
        guard event.type == .leftMouseDown else { return }
        let mouse = mouseLocation()
        bubblePress = bubbleTextFrame.contains(mouse) && !event.modifierFlags.contains(.control) ? mouse : nil
    }

    /// A click on the text opens the bar; a drag selects. The text may follow the mouse in its own loop and eat the
    /// release, so the press is looked at again when it returns.
    private func bubbleReleased(_ event: NSEvent) {
        let isUp = event.type == .leftMouseUp || (event.type == .leftMouseDown && NSEvent.pressedMouseButtons & 1 == 0)
        guard isUp, let press = bubblePress else { return }
        bubblePress = nil
        let mouse = mouseLocation()
        if hypot(mouse.x - press.x, mouse.y - press.y) < 3 { bubble.onOpenBar() }
    }

    // MARK: Reading time

    private func startReading() {
        stopReading()
        guard !bubble.isPinned, !bubble.isWriting, !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let time = Self.readingTime(bubble.text)
        guard !isBubbleHovered else {
            readingEnds = ProcessInfo.processInfo.systemUptime + time
            return
        }
        read(for: time)
    }

    private func read(for time: TimeInterval) {
        readingEnds = ProcessInfo.processInfo.systemUptime + time
        readingTask = Task { @MainActor [weak self] in
            guard let sleep = self?.sleep else { return }
            do { try await sleep(time) } catch { return }
            guard let self else { return }
            self.readingTask = nil
            self.closeBubble()
        }
    }

    private func stopReading() {
        readingTask?.cancel()
        readingTask = nil
        readingEnds = nil
    }

    func bubbleHovered(_ inside: Bool) {
        guard isBubbleShown, !inside || ProcessInfo.processInfo.systemUptime >= hoverSuppressedUntil else { return }
        guard inside != isBubbleHovered else { return }
        isBubbleHovered = inside
        if inside {
            readingTask?.cancel()
            readingTask = nil
        } else if !bubble.isPinned, !bubble.isWriting, !NSWorkspace.shared.isVoiceOverEnabled {
            // What was left, but never gone right under a pointer that just moved away.
            read(for: max(2.5, (readingEnds ?? 0) - ProcessInfo.processInfo.systemUptime))
        }
    }

    // MARK: VoiceOver

    /// The bar speaks for itself while it is on the screen.
    private func announceState() {
        guard isStarted, !bar.isVisible, let text = status.text, status.state != .answering, status.state != .done else { return }
        announce(text)
    }

    /// Once, when the answer is whole; of a longer one only what is new.
    private func announceReply(_ id: UUID, _ text: String) {
        var new = text
        if let old = announcedReply, old.id == id {
            guard old.text != text else { return }
            if text.hasPrefix(old.text) { new = String(text.dropFirst(old.text.count)).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        announcedReply = (id, text)
        announce(new)
    }

    // MARK: Tests

    var orbPanelForTesting: OrbPanel { orbSurface.panel }
    var bubblePanelForTesting: OrbPanel { bubbleSurface.panel }
    var cardPanelForTesting: OrbPanel { cardSurface.panel }
    var isOrbOnScreen: Bool { orbSurface.isShown }
    var isLettingThrough: Bool { orbSurface.isLettingThrough || bubbleSurface.isLettingThrough }
    /// Everything that would wake the app up by itself.
    var pendingWorkForTesting: [String] {
        [("ending", endingTask != nil), ("reading", readingTask != nil), ("move", displayLink != nil), ("level", levelSubscription != nil),
         ("click-through", orbSurface.hasPendingWork || bubbleSurface.hasPendingWork), ("refresh", refreshScheduled), ("clicks", !clickMonitors.isEmpty)]
            .filter(\.1).map(\.0)
    }
}
