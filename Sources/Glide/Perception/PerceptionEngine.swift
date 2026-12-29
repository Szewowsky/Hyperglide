import AppKit
import ApplicationServices
import GlideCore

/// Builds `<screen>` observations of the app the user is working in — an Accessibility element
/// list with ids `#1…N`, optionally a JPEG of its display, plus cursor and app context — and
/// resolves those ids for the action executor.
///
/// All AX IPC runs on a dedicated background queue; screenshots come from a warm
/// ScreenCaptureKit stream (or a one-shot capture) and are encoded off the main thread.
/// Never prompts for permissions: missing permissions just degrade the observation.
@MainActor
final class PerceptionEngine: Perceiving, ElementResolving {
    private(set) var currentCanvas: Canvas = .unknown
    private(set) var lastObservation: ScreenObservation?

    /// Element budget for the whole observation, measured from the start of `observe`.
    private static let traversalBudgetNanos: UInt64 = 180_000_000
    /// Upper bound for a single AX request, so a hung app can't stall perception.
    private static let messagingTimeoutSeconds: Float = 0.25

    private let settings: AppSettings
    private let axWorker = PerceptionAXWorker()
    let capture: PerceptionScreenCapture
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let hasAccessibilityPermission: @MainActor () -> Bool
    private let hasScreenRecordingPermission: @MainActor () -> Bool
    private let osVersionProvider: @MainActor () -> PermissionOSVersion

    /// The most recently activated app that isn't Glide (the target while Glide is frontmost).
    private var lastExternalApp: NSRunningApplication?
    private var resolvedElements: [Int: ResolvedElement] = [:]
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var isStarted = false
    private var messagingTimeoutConfigured = false
    /// Observations may overlap; only the most recently started one is published.
    private var issuedObservations = 0
    private var publishedObservation = 0
    /// Keeps element ids stable from look to look (matched by AX object, else role, label and place).
    private var idTracker = ElementIDTracker<PerceptionAXIdentity>()

    /// Crop the canvas (and so the screenshot) to the front window when that leaves out a good part of
    /// the display (`WindowCrop`). `defaults write <bundle id> cropScreenshotsToWindow -bool NO` turns it off.
    private var cropsToWindow: Bool {
        UserDefaults.standard.object(forKey: "cropScreenshotsToWindow") as? Bool ?? true
    }

    init(settings: AppSettings,
         capture: PerceptionScreenCapture? = nil,
         permissions: PermissionsProviding? = nil) {
        self.settings = settings
        self.capture = capture ?? PerceptionScreenCapture(rules: ScreenshotRules(settings: settings))
        if let permissions {
            self.hasAccessibilityPermission = { permissions.accessStatus(.accessibility).isGranted }
            self.hasScreenRecordingPermission = { permissions.accessStatus(.screenRecording).isGranted }
            self.osVersionProvider = { permissions.osVersion }
        } else {
            self.hasAccessibilityPermission = { AXIsProcessTrusted() }
            self.hasScreenRecordingPermission = { CGPreflightScreenCaptureAccess() }
            self.osVersionProvider = { .current }
        }
    }

    private var reading: PerceptionCancelFlag?
    var taskPlace: TaskPlace? {
        didSet {
            oldValue?.invalidate = nil
            taskPlace?.invalidate = { [weak self] in self?.discardTaskView() }
            discardTaskView()
        }
    }

    var taskPicture: TaskPicture {
        guard let taskPlace, let rules = capture.rules else { return .off }
        return rules.picture(app: taskPlace.app, pid: taskPlace.pid, inFront: taskPlace.inFront,
                             enabled: settings.screenshotPolicy != .never && hasScreenRecordingPermission())
    }

    /// For the card of the task.
    lazy var taskFrames = TaskFrames(self, settings: settings)

    private func discardTaskView() {
        reading?.cancel()
        taskFrames.drop()
        capture.rules?.invalidateTaskPicture()
        capture.stop()
        lastObservation = nil
        resolvedElements = [:]
        currentCanvas = .unknown
        idTracker = .init()
    }

    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true
        configureMessagingTimeout()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let activation = workspaceCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                     object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.applicationDidActivate(app) }
        }
        let termination = workspaceCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                      object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.applicationDidTerminate(app) }
        }
        let screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                             object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.capture.invalidateDisplays() }
        }
        observers = [(workspaceCenter, activation), (workspaceCenter, termination), (NotificationCenter.default, screens)]

        applicationDidActivate(NSWorkspace.shared.frontmostApplication)
    }

    func updateCapture(phase: AgentPhase, policy: ScreenshotPolicy) {
        capture.updateStreaming(phase: phase, policy: policy)
    }

    /// Applies to every AX request this process makes (set on the system-wide element).
    private func configureMessagingTimeout() {
        guard !messagingTimeoutConfigured else { return }
        messagingTimeoutConfigured = true
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.messagingTimeoutSeconds)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        for observer in observers {
            observer.center.removeObserver(observer.token)
        }
        observers.removeAll()
        capture.stop()
    }

    // MARK: - ElementResolving

    func resolve(elementID: Int) -> ResolvedElement? {
        resolvedElements[elementID]
    }

    // MARK: - Perceiving

    func observe(includeScreenshot: Bool) async -> ScreenObservation {
        await observe(screenshot: includeScreenshot ? .always : .never, wholeDisplay: false)
    }

    func observe(includeScreenshot: Bool, wholeDisplay: Bool) async -> ScreenObservation {
        await observe(screenshot: includeScreenshot ? .always : .never, wholeDisplay: wholeDisplay)
    }

    /// One pass: the tree is read once and a screenshot is captured only if `needsScreenshot` asks for it,
    /// for the display and canvas this pass worked out.
    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool) async -> ScreenObservation {
        await observe(screenshot: .ifNeeded(needsScreenshot), wholeDisplay: false)
    }

    func observe(screenshotIf needsScreenshot: @escaping @Sendable (ScreenObservation) -> Bool,
                 wholeDisplay: Bool) async -> ScreenObservation {
        await observe(screenshot: .ifNeeded(needsScreenshot), wholeDisplay: wholeDisplay)
    }

    /// - Parameter wholeDisplay: Never crop the canvas to the front window (a screenshot the model asked for).
    private func observe(screenshot: ScreenshotDecision, wholeDisplay: Bool) async -> ScreenObservation {
        let cancel = PerceptionCancelFlag()
        return await withTaskCancellationHandler {
            await buildObservation(screenshot: screenshot, wholeDisplay: wholeDisplay, cancel: cancel)
        } onCancel: {
            cancel.cancel()
        }
    }

    /// `ObservationFormatter` text of a fresh observation (for `--dump-screen`).
    func debugDump() async -> String {
        ObservationFormatter.format(await observe(includeScreenshot: false))
    }

    // MARK: - Observation

    private func buildObservation(screenshot decision: ScreenshotDecision, wholeDisplay: Bool,
                                  cancel: PerceptionCancelFlag) async -> ScreenObservation {
        func abandoned() -> ScreenObservation { ScreenObservation(appName: "", canvas: .unknown) }
        guard !cancel.isCancelled else { return abandoned() }
        let place = taskPlace
        let revision = place?.revision
        func current() -> Bool {
            !cancel.isCancelled && place === taskPlace && place?.inFront != false && revision == place?.revision
        }
        guard current() else { return abandoned() }
        reading = cancel
        defer { if reading === cancel { reading = nil } }
        let startNanos = DispatchTime.now().uptimeNanoseconds
        issuedObservations += 1
        let sequence = issuedObservations

        // TaskPlace has just checked the running copy, path, bundle identifier and front PID.
        let app = place == nil ? targetApplication() : nil
        let bundleID = place?.app.bundleID ?? app?.bundleIdentifier
        let pid = place?.pid ?? app.map(processID(of:)) ?? 0
        if let app { yieldActivationIfGlideIsActive(to: app) }
        let screens = NSScreen.screens
        let screenFrames = screens.map(ScreenGeometry.quartzFrame(of:))
        let cursor = CGEvent(source: nil)?.location ?? ScreenGeometry.quartzPoint(fromCocoa: NSEvent.mouseLocation)
        let accessibilityAvailable = hasAccessibilityPermission()
        let screenRecordingAvailable = hasScreenRecordingPermission()

        let osVersion = osVersionProvider()
        var appState: PerceptionAXAppState?
        if accessibilityAvailable, app != nil || place != nil {
            configureMessagingTimeout()
            let read = PerfTrace.begin(.perceptionAxRead)
            appState = await axWorker.readApp(
                pid: pid,
                bundleID: bundleID,
                detectWindowAPIDisabled: osVersion.hasPerAppAccessibilityScope,
                cancel: cancel, taskOnly: place != nil
            )
            PerfTrace.end(read)
            guard current() else { return abandoned() }
        }

        let display = displayTarget(windowFrame: appState?.windowFrame, cursor: cursor, screens: screens, frames: screenFrames)
        // The whole display, its long edge capped at the screenshot width; or just the front window at the same
        // scale, when the elements turn out to fit in it (decided after the walk).
        let displayCanvas = Canvas.fitting(display: display.frame, maxLongEdge: settings.screenshotWidth)
        let crops: Bool = place == nil && cropsToWindow && !wholeDisplay
        let windowCanvas = crops ? WindowCrop.canvas(window: appState?.windowFrame, display: displayCanvas) : nil
        let firstCanvas = windowCanvas ?? displayCanvas
        var canvas = firstCanvas

        let appName = place?.app.name ?? app.flatMap { $0.localizedName ?? $0.bundleIdentifier } ?? "Unknown"
        // A screenshot wanted up front is captured and encoded while the element tree is walked. One that
        // depends on the tree is decided after the walk (below), unless the tree is sure to be empty.
        let treeWillBeEmpty = appState.map { !$0.responsive || $0.apiDisabled } ?? true
        let captureAlongside = decision.captureAlongsideWalk(
            treeWillBeEmpty: treeWillBeEmpty, recordingAllowed: screenRecordingAvailable,
            emptyScreen: ScreenObservation(appName: appName, bundleID: bundleID, canvas: canvas,
                                           accessibilityAvailable: accessibilityAvailable,
                                           screenRecordingAvailable: screenRecordingAvailable))
        async let screenshot = screenshotJPEG(place: place, wanted: captureAlongside, pid: pid, bundleID: bundleID, displayID: display.id, display: displayCanvas,
                                              canvas: firstCanvas, notBefore: startNanos)
        var result = PerceptionAXResult()
        if let appState, !appState.apiDisabled {
            if appState.responsive {
                let walk = PerfTrace.begin(.perceptionAxWalk)
                result = await axWorker.traverse(appState, display: display.frame, screens: screenFrames,
                                                 deadline: startNanos + Self.traversalBudgetNanos, cancel: cancel)
                PerfTrace.end(walk)
            } else {
                result.truncated = true
            }
        }
        var jpeg = await screenshot
        guard current() else { return abandoned() }

        let infos = result.elements.map(\.info)
        let chosen = WindowCrop.choose(display: displayCanvas, window: windowCanvas, elements: infos)
        if chosen != canvas {
            // Something listed lies outside the window (a menu or popover over its edge): the whole display.
            canvas = chosen
            if jpeg != nil {
                jpeg = await screenshotJPEG(place: place, wanted: true, pid: pid, bundleID: bundleID, displayID: display.id, display: displayCanvas, canvas: canvas,
                                            notBefore: startNanos)
                guard current() else { return abandoned() }
            }
        }

        let deniedAppName = Self.resolvePerAppAccessibilityDenial(
            accessibilityAvailable: accessibilityAvailable,
            apiDisabled: appState?.apiDisabled == true,
            osVersion: osVersion,
            appName: appName,
            appBundleExists: { (place?.copy.bundle ?? app?.bundleURL).map { FileManager.default.fileExists(atPath: $0.path) } ?? true }
        )

        var observation = ScreenObservation(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: appState?.windowTitle,
            canvas: canvas,
            elements: infos,
            cursor: cursor,
            screenshotJPEG: jpeg,
            runningApps: place == nil ? runningAppNames(target: app) : [appName],
            truncated: result.truncated,
            accessibilityAvailable: accessibilityAvailable,
            screenRecordingAvailable: screenRecordingAvailable,
            accessibilityDeniedForApp: deniedAppName,
            captureMilliseconds: 0,
            timestamp: Date()
        )
        if !captureAlongside, decision.captureAfterWalk(observation, cancelled: cancel.isCancelled) {
            // Any frame since this pass started matches the tree; the warm stream usually has one already,
            // so this costs about one encode.
            observation.screenshotJPEG = await screenshotJPEG(place: place, wanted: true, pid: pid, bundleID: bundleID, displayID: display.id, display: displayCanvas,
                                                              canvas: canvas, notBefore: startNanos)
            guard current() else { return abandoned() }
        }
        observation.captureMilliseconds = Int((DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000)

        // Ids are matched against the tracker as it is now, after the last suspension point, so an overlapping
        // look that published meanwhile is built on and never overwritten by one derived from an older state.
        let identities = result.elements.map { PerceptionAXIdentity(element: $0.element) }
        let stable = idTracker.assigning(infos, identities: identities, pid: pid)
        observation.elements = stable.elements

        if sequence > publishedObservation {
            publishedObservation = sequence
            lastObservation = observation
            lastObservation?.screenshotJPEG = nil // Only whoever asked for it keeps a picture.
            currentCanvas = canvas
            idTracker = stable.tracker
            var resolved: [Int: ResolvedElement] = [:]
            resolved.reserveCapacity(result.elements.count)
            for (info, element) in zip(stable.elements, result.elements) {
                let owner = place == nil ? pid : ActuationAX.pid(of: element.element) ?? 0
                resolved[info.id] = ResolvedElement(info: info, axElement: element.element, pid: owner)
            }
            resolvedElements = resolved
        }
        return observation
    }

    /// A screenshot for `canvas`: the display canvas's picture, cut down to the window for a cropped canvas. None while the
    /// app in front is one pictures don't show: the model would see, and click, what is behind it.
    private func screenshotJPEG(place: TaskPlace?, wanted: Bool, pid: pid_t, bundleID: String?, displayID: CGDirectDisplayID?, display: Canvas, canvas: Canvas,
                                notBefore: UInt64) async -> Data? {
        guard wanted, !Task.isCancelled, settings.screenshotPolicy != .never, let displayID else { return nil }
        guard place === taskPlace else { return nil }
        let picture = place == nil ? nil : taskPicture
        if place == nil, capture.rules?.scope.shows(processID: pid, bundleID: bundleID) == false { return nil }
        let shot = PerfTrace.begin(.perceptionScreenshot)
        defer { PerfTrace.end(shot) }
        let crop = canvas.region == .frontWindow ? WindowCrop.cropRect(of: canvas, in: display) : nil
        let data = await capture.jpeg(displayID: displayID, canvas: display, crop: crop, notBefore: notBefore, taskPicture: picture,
                                      isStillAllowed: { picture == nil || picture == taskPicture })
        if let picture, picture != taskPicture { return nil }
        return settings.screenshotPolicy == .never ? nil : data
    }

    /// The process of `app`, found by its front window when macOS reports -1 (`FrontApp`), as the executor sees it.
    private func processID(of app: NSRunningApplication) -> pid_t {
        guard app.processIdentifier <= 0, let front = FrontApp.current(), front.object?.isEqual(app) == true else { return app.processIdentifier }
        return front.pid
    }

    /// The frontmost app unless it is Glide itself; then the last other app that was active.
    private func targetApplication() -> NSRunningApplication? {
        let workspace = NSWorkspace.shared
        if let front = workspace.frontmostApplication, front.processIdentifier != ownPID, !front.isTerminated {
            return front
        }
        if let last = lastExternalApp, !last.isTerminated {
            return last
        }
        return workspace.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
    }

    /// Glide can stay the active app after onboarding or Settings (`NSApp.activate()`), and then
    /// the observation describes another app (see `targetApplication`) while `key` and `type` would
    /// land in Glide. Hand activation to the observed app so the keyboard goes where the model
    /// looks. Asynchronous: it settles long before the model's first command can arrive.
    private func yieldActivationIfGlideIsActive(to app: NSRunningApplication) {
        guard app.processIdentifier != ownPID, !app.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID else { return }
        if app.isHidden { app.unhide() }
        NSApplication.shared.yieldActivation(to: app)
        app.activate()
    }

    /// The display holding the center of the focused window (else the one it overlaps most),
    /// else the display under the mouse, else the main display.
    private func displayTarget(windowFrame: CGRect?, cursor: CGPoint, screens: [NSScreen],
                               frames: [CGRect]) -> (frame: CGRect, id: CGDirectDisplayID?) {
        guard !frames.isEmpty else { return (Canvas.unknown.displayFrame, nil) }
        var index: Int?
        if let window = windowFrame, window.width > 0, window.height > 0 {
            let center = CGPoint(x: window.midX, y: window.midY)
            index = frames.firstIndex { $0.contains(center) }
            if index == nil {
                var bestArea: CGFloat = 0
                for (candidate, frame) in frames.enumerated() {
                    let overlap = frame.intersection(window)
                    guard !overlap.isNull else { continue }
                    let area = overlap.width * overlap.height
                    if area > bestArea {
                        bestArea = area
                        index = candidate
                    }
                }
            }
        }
        if index == nil {
            index = frames.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(cursor) }
        }
        if index == nil, let main = NSScreen.main {
            index = screens.firstIndex { $0 == main }
        }
        let chosen = index ?? 0
        return (frames[chosen], ScreenGeometry.displayID(of: screens[chosen]))
    }

    /// Regular apps' names (excluding Glide), the target app first.
    private func runningAppNames(target: NSRunningApplication?) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        func add(_ app: NSRunningApplication) {
            guard let name = app.localizedName, !name.isEmpty, seen.insert(name).inserted else { return }
            names.append(name)
        }
        if let target, target.processIdentifier != ownPID {
            add(target)
        }
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.processIdentifier != ownPID && !app.isTerminated {
            add(app)
        }
        return names
    }

    // MARK: - Events

    private func applicationDidActivate(_ app: NSRunningApplication?) {
        if let taskPlace {
            _ = taskPlace.inFront
            return
        }
        guard let app, app.processIdentifier != ownPID else { return }
        lastExternalApp = app
        // Switch on Chromium/Electron web accessibility now, so the tree is built by the first observe.
        if AXIsProcessTrusted() {
            axWorker.prepare(pid: app.processIdentifier, bundleID: app.bundleIdentifier)
        }
    }

    private func applicationDidTerminate(_ app: NSRunningApplication?) {
        guard let app else { return }
        axWorker.forget(pid: app.processIdentifier)
        if lastExternalApp?.processIdentifier == app.processIdentifier {
            lastExternalApp = nil
        }
    }

    /// Pure decision for per-app Accessibility denial (`AXError.apiDisabled` on macOS 27.3+ only).
    /// Never calls `appBundleExists` on macOS 27.0-27.2 or when `apiDisabled` is false.
    nonisolated static func resolvePerAppAccessibilityDenial(
        accessibilityAvailable: Bool,
        apiDisabled: Bool,
        osVersion: PermissionOSVersion,
        appName: String,
        appBundleExists: () -> Bool
    ) -> String? {
        guard accessibilityAvailable,
              apiDisabled,
              osVersion.hasPerAppAccessibilityScope else {
            return nil
        }
        guard ActuationAX.isAppControlDeniedError(
            .apiDisabled,
            osVersion: osVersion,
            appBundleExists: appBundleExists()
        ) else {
            return nil
        }
        return appName
    }
}

/// An AX element as a dictionary key: the same accessibility object (CFEqual), for keeping ids stable.
struct PerceptionAXIdentity: Hashable {
    let element: AXUIElement

    static func == (lhs: PerceptionAXIdentity, rhs: PerceptionAXIdentity) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}
