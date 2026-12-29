import AppKit
import CoreVideo
import GlideCore
import GlideTestSupport
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import Glide

/// “No screenshots”, from the switch in Settings to what the model gets. The system is made up: a picture is the list of the apps
/// that would be in it. Nothing is captured.
@MainActor
final class NoScreenshotsTests: XCTestCase {
    private struct App {
        let process: Int32, id: String
        var isRegular = true
    }

    private static let messages = "com.apple.MobileSMS", canvas = PictureWithoutSwitchTests.canvas
    private let defaults = InMemoryDefaults()
    private var settings: AppSettings!
    private var backend: PictureTestBackend!
    private var asked = 0
    private var apps: [App] = [App(process: 10, id: "com.apple.Notes"), App(process: 20, id: messages), App(process: 30, id: "com.apple.dock"),
                               App(process: 31, id: "app.hyperglide.mac"), App(process: 32, id: "com.apple.notificationcenterui", isRegular: false)]
    private var rules: ScreenshotRules!
    private var capture: PerceptionScreenCapture!

    override func setUp() async throws {
        usePolishInterface()
        settings = makeSettings()
        backend = PictureTestBackend()
        backend.answer = { [unowned self] key in
            // What the live backend does with a decision.
            if key.scope == .everythingButHyperglide { return Data(apps.filter { $0.id != "app.hyperglide.mac" }.map(\.id).joined(separator: " ").utf8) }
            return key.scope.picked(from: apps, processID: \.process, bundleID: \.id).map { Data($0.map(\.id).joined(separator: " ").utf8) }
        }
        rules = ScreenshotRules(settings: settings) { [unowned self] in
            asked += 1
            return apps.map { RunningApp(processID: $0.process, bundleID: $0.id, isRegular: $0.isRegular) }
        }
        capture = PerceptionScreenCapture(backend: backend, rules: rules, keepWarmDuringIdle: { false })
    }

    override func tearDown() async throws {
        AccessibleTexts.enable(false)
    }

    private func makeSettings() -> AppSettings {
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        AppLocalization.shared.setSelection(.polish)
        return settings
    }

    private func turn(_ isOn: Bool, _ id: String = messages) { settings.appsWithoutScreenshots.set(isOn, id, name: id) }

    private func picture(display: CGDirectDisplayID = 7) async -> String? {
        await capture.jpeg(displayID: display, canvas: Self.canvas, notBefore: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    private func startStream() async {
        capture.updateStreaming(phase: .thinking, policy: .auto)
        _ = await picture()
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
    }

    // MARK: Without a switch

    func testWithRulesAndNoSwitchTheRequestsAreTheSame() async {
        let backend = PictureTestBackend()
        let capture = PerceptionScreenCapture(backend: backend, rules: rules, keepWarmDuringIdle: { false })
        let log = await PictureWithoutSwitchTests.requests(capture, backend)
        XCTAssertEqual(log, PictureWithoutSwitchTests.expected)
        XCTAssertTrue(backend.keys.allSatisfy { $0.scope == .everythingButHyperglide && $0.area == nil })
        XCTAssertEqual(asked, 0, "the running apps aren't even read")
        // Neither does an app that starts end the stream.
        capture.updateStreaming(phase: .thinking, policy: .auto)
        _ = await capture.jpeg(displayID: 7, canvas: Self.canvas, notBefore: 0)
        rules.changes.send()
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
    }

    // MARK: What is in the picture

    func testTheProtectedAppIsInNoPicture() async {
        turn(true)
        // In front, behind and on another display the filter is the same.
        for display in [CGDirectDisplayID(7), 8] {
            let picture = await picture(display: display)
            XCTAssertEqual(picture, "com.apple.Notes")
        }
        await startStream()
        // It starts, also as another copy, while pictures are taken.
        apps.removeAll { $0.id == Self.messages }
        _ = await picture()
        apps += [App(process: 40, id: Self.messages), App(process: 41, id: "com.apple.mobilesms"), App(process: 50, id: "com.apple.mail")]
        let after = await picture()
        XCTAssertEqual(after, "com.apple.Notes com.apple.mail")
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
        for key in backend.keys {
            XCTAssertFalse(key.scope.shows(processID: 20, bundleID: Self.messages) || key.scope.shows(processID: 40, bundleID: Self.messages))
            XCTAssertNotEqual(key.scope, .everythingButHyperglide)
        }
    }

    func testAStreamFollowsTheRunningApps() async {
        turn(true)
        await startStream()
        backend.log = []
        // Nothing changed: the same stream.
        rules.changes.send()
        capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
        _ = await picture()
        XCTAssertEqual(backend.log, [])
        // An app starts, another one quits: each time macOS says so and the stream ends at once.
        for (name, change) in [(NSWorkspace.didLaunchApplicationNotification, { self.apps.append(App(process: 50, id: "com.apple.mail")) }),
                               (NSWorkspace.didTerminateApplicationNotification, { self.apps.removeAll { $0.process == 50 } })] {
            change()
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
            for _ in 0..<500 where capture.isStreamActive { try? await Task.sleep(for: .milliseconds(2)) }
            XCTAssertFalse(capture.isStreamActive, name.rawValue)
            _ = await picture()
            await capture.waitForLifecycle()
            XCTAssertTrue(capture.isStreamActive)
            XCTAssertEqual(backend.keys.last?.scope.shows(processID: 50, bundleID: "com.apple.mail"), apps.contains { $0.process == 50 })
        }
        // Without a word from macOS, for example when an app gets its Dock icon later: the next picture notices.
        apps[4].isRegular = true
        let last = await picture()
        XCTAssertEqual(last, "com.apple.Notes com.apple.notificationcenterui")
    }

    func testNoAppsNoAnswerAndNoStreamAreNoPicture() async {
        turn(true)
        // Only Hyperglide and the protected app run.
        let all = apps
        apps.removeAll { $0.id == "com.apple.Notes" }
        capture.updateStreaming(phase: .thinking, policy: .always)
        for _ in 0..<2 {
            let picture = await picture()
            XCTAssertNil(picture)
        }
        XCTAssertEqual(backend.log, [], "macOS isn't even asked")
        // macOS gives no list or no picture, and no stream starts. Again, too.
        apps = all
        backend.answer = { _ in nil }
        backend.startsStreams = false
        for _ in 0..<3 {
            let picture = await picture()
            XCTAssertNil(picture)
            await capture.waitForLifecycle()
        }
        XCTAssertGreaterThan(backend.keys.count, 3)
        for key in backend.keys { XCTAssertEqual(key.scope, .only([.init(processID: 10, bundleID: "com.apple.Notes")])) }
        // The last app without the switch quits while a stream runs.
        backend.startsStreams = true
        turn(true, "pl.inna")
        await startStreamOnly()
        apps.removeAll { $0.id == "com.apple.Notes" }
        let picture = await picture()
        XCTAssertNil(picture)
        await capture.waitForLifecycle()
        XCTAssertFalse(capture.isStreamActive)
    }

    private func startStreamOnly() async {
        _ = await picture()
        await capture.waitForLifecycle()
        XCTAssertTrue(capture.isStreamActive)
    }

    func testAPictureOfListedAppsCoversTheWholeDisplay() async throws {
        turn(true)
        await startStream()
        XCTAssertEqual(backend.keys.count, 2)
        for (key, streaming) in zip(backend.keys, [false, true]) {
            let made = PerceptionScreenCapture.configuration(for: key, streaming: streaming)
            XCTAssertEqual(made.sourceRect, CGRect(x: 0, y: 0, width: 2560, height: 1600), "in points, from the display's own corner")
            XCTAssertEqual([made.width, made.height], [1280, 800], "as without a switch")
        }
        // Another resolution with the same picture size: the old area would put every click off.
        let resized = Canvas(displayFrame: CGRect(x: 1440, y: -300, width: 1280, height: 800), size: Self.canvas.size)
        _ = await capture.jpeg(displayID: 7, canvas: resized, notBefore: 0)
        await capture.waitForLifecycle()
        XCTAssertEqual(backend.keys.last?.area, CGSize(width: 1280, height: 800))
    }

    // MARK: A switch changes

    /// Each moment on its own: turned on for the first app, for another one, and off again.
    private let changes: [(name: String, before: [String], change: (AppSettings) -> Void)] = [
        ("first", [], { $0.appsWithoutScreenshots.set(true, NoScreenshotsTests.messages, name: "") }),
        ("another", ["pl.inna"], { $0.appsWithoutScreenshots.set(true, NoScreenshotsTests.messages, name: "") }),
        ("one that doesn't run", [messages], { $0.appsWithoutScreenshots.set(true, "pl.nie.dziala", name: "") }),
        ("off", [messages], { $0.appsWithoutScreenshots.set(false, NoScreenshotsTests.messages, name: "") }),
    ]

    private func fresh(_ before: [String]) async throws {
        try await setUp()
        for id in ["pl.inna", Self.messages] { turn(before.contains(id), id) }
    }

    func testAChangeDropsTheReadyFrame() async throws {
        for (name, before, change) in changes {
            try await fresh(before)
            await startStream()
            capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
            backend.log = []
            change(settings)
            capture.recordTestFrame(PictureTestBackend.frame(1280, 800)) // A late one of the old stream.
            let picture = await picture()
            XCTAssertEqual(picture?.contains(Self.messages), name == "off", name)
            await capture.waitForLifecycle()
            XCTAssertEqual(backend.log, ["once 7 1280x800 whole", "stop", "start 7 1280x800"], name)
        }
    }

    func testAChangeEndsTheWaitForAFrame() async throws {
        for (name, before, change) in changes {
            try await fresh(before)
            await startStream()
            backend.log = []
            let now = DispatchTime.now().uptimeNanoseconds
            let waiting = Task { await capture.jpeg(displayID: 7, canvas: Self.canvas, notBefore: now + 2_000_000_000) }
            try await Task.sleep(for: .milliseconds(40))
            change(settings)
            let picture = await waiting.value
            XCTAssertNil(picture, name)
            XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - now, 1_500_000_000, "at once")
            XCTAssertFalse(backend.log.contains { $0.hasPrefix("once") }, "and nothing is taken instead under the old rules")
        }
    }

    func testAChangeDropsAPictureOnItsWay() async throws {
        for (name, before, change) in changes {
            try await fresh(before)
            backend.holds = "once"
            let taking = Task { await self.picture() }
            for _ in 0..<500 where !backend.isHolding { try await Task.sleep(for: .milliseconds(2)) }
            change(settings)
            backend.release()
            let picture = await taking.value
            XCTAssertNil(picture, name)
        }
    }

    /// Stops right after the encoding of a frame began.
    private final class HeldEncoder: PerceptionJPEGEncoder, @unchecked Sendable {
        let began = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        override func jpeg(from pixelBuffer: CVPixelBuffer, size: CGSize, crop: CGRect? = nil) -> Data? {
            began.signal()
            goOn.wait()
            return super.jpeg(from: pixelBuffer, size: size, crop: crop)
        }
    }

    func testAChangeDropsAFrameBeingEncoded() async throws {
        for (name, before, change) in changes + [("nothing", [], { _ in })] {
            try await fresh(before)
            let encoder = HeldEncoder()
            capture = PerceptionScreenCapture(backend: backend, rules: rules, encoder: encoder, keepWarmDuringIdle: { false })
            await startStream()
            capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
            backend.log = []
            let encoding = Task { await capture.jpeg(displayID: 7, canvas: Self.canvas, notBefore: 0) }
            let began = await Task.detached { encoder.began.wait(timeout: .now() + 5) }.value
            XCTAssertEqual(began, .success, name)
            change(settings)
            encoder.goOn.signal()
            let picture = await encoding.value
            XCTAssertEqual(picture == nil, name != "nothing", name)
            XCTAssertFalse(backend.log.contains { $0.hasPrefix("once") }, "\(name): the frame itself, and nothing taken instead")
        }
    }

    func testAChangeWhileAStreamStarts() async throws {
        for (name, before, change) in changes {
            try await fresh(before)
            capture.updateStreaming(phase: .thinking, policy: .auto)
            backend.holds = "start"
            _ = await picture()
            for _ in 0..<500 where !backend.isHolding { try await Task.sleep(for: .milliseconds(2)) }
            change(settings)
            capture.recordTestFrame(PictureTestBackend.frame(1280, 800))
            backend.release()
            await capture.waitForLifecycle()
            XCTAssertFalse(capture.isStreamActive, name)
            XCTAssertEqual(backend.log.last, "stop", name)
            backend.log = []
            let picture = await picture()
            XCTAssertEqual(picture?.contains(Self.messages), name == "off", name)
            XCTAssertEqual(backend.log.first, "once 7 1280x800 whole", "no frame of the old stream")
        }
    }

    func testTheVersionGrowsOnlyWithTheList() {
        XCTAssertEqual(rules.version, 0)
        turn(true)
        turn(true)
        XCTAssertEqual(rules.version, 1)
        rules.changes.send()
        settings.screenshotWidth = 1024
        XCTAssertEqual(rules.version, 1)
        turn(false)
        XCTAssertEqual(rules.version, 2)
    }

    // MARK: From the switch to the model

    private final class Session: ClaudeSessioning {
        var eventHandler: ((ClaudeEvent) -> Void)?
        var terminationHandler: ((String?) -> Void)?
        var isRunning = false
        var sent: [(text: String, image: Data?)] = []
        func start() throws { isRunning = true }
        func send(text: String, imageJPEG: Data?, priority: MessagePriority?) throws { sent.append((text, imageJPEG)) }
        func interrupt() {}
        func restart(config: ClaudeLaunchConfig?) throws { isRunning = true }
        func shutdown() { isRunning = false }
        func reply(_ text: String) {
            for event in [ClaudeEvent.messageStart, .textDelta(text), .messageStop, .result(TurnResult(isError: false, subtype: "success"))] { eventHandler?(event) }
        }
    }

    private final class Panel: AgentUI {
        var said: [String] = []
        func agentPhaseChanged(_ phase: AgentPhase) {}
        func agentActivity(_ text: String?) {}
        func agentSaid(_ text: String) { said.append(text) }
        func agentError(_ text: String) {}
        func agentConfirm(_ question: String) async -> Bool { false }
        func agentMetrics(_ metrics: TurnMetrics) {}
        func agentTaskStarted(_ instruction: String) {}
    }

    private final class Overlay: OverlayPresenting {
        func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID { UUID() }
        func removeAnnotation(_ id: UUID) {}
        func clearAnnotations() {}
        func moveAgentCursor(to point: CGPoint, duration: TimeInterval) {}
        func showClickRipple(at point: CGPoint) {}
        func hideAgentCursor() {}
        func setWorking(_ working: Bool) {}
    }

    /// Screen Recording only: without Accessibility no app is read.
    private final class Permissions: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { kind == .screenRecording ? .granted : .denied }
        func request(_ kind: PermissionKind) async -> PermissionState { state(kind) }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    func testTheWholeWayInATaskOfTheUsersAndOfAnAgent() async throws {
        let engine = PerceptionEngine(settings: settings, capture: capture, permissions: Permissions())
        // Whatever is in front on this Mac stands for the app; only its identifier is used.
        let seen = await engine.observe(includeScreenshot: true)
        let id = try XCTUnwrap(seen.bundleID)
        apps = [App(process: seen.pid, id: id), App(process: 10, id: "pl.inna.zwykla")]
        settings.instantCommands = false
        for isAgents in [false, true] {
            for isOn in [false, true] {
                turn(isOn, id)
                let session = Session(), panel = Panel()
                let executor = ActionExecutor(resolver: engine, overlay: Overlay(), settings: settings, prewarmLauncher: false)
                executor.taskGates = TaskGates(place: { _ in nil }, command: { _ in nil }, risk: { _ in nil })
                let agent = AgentController(session: session, perception: engine, executor: executor, ui: panel,
                                            settings: { AgentSettings(model: "sonnet", screenshotPolicy: .always, settleDelayMs: 0) })
                rules.connect(to: agent)
                if isAgents {
                    XCTAssertTrue(agent.startAgentTask("zadanie", app: TaskApp(bundleID: id, name: "Aplikacja")))
                } else {
                    agent.submit("zadanie", source: .typed)
                }
                func sent(_ count: Int) async {
                    for _ in 0..<1500 where session.sent.count < count && agent.phase.isBusy { try? await Task.sleep(for: .milliseconds(2)) }
                    XCTAssertEqual(session.sent.count, count, "agent's \(isAgents), on \(isOn)")
                }
                await sent(1)
                session.reply("look screenshot\n")
                await sent(2)
                session.reply("look screenshot\n")
                if isOn {
                    for _ in 0..<1500 where agent.phase.isBusy { try? await Task.sleep(for: .milliseconds(2)) }
                    XCTAssertFalse(agent.phase.isBusy)
                    XCTAssertEqual(session.sent.count, 2)
                    XCTAssertTrue(session.sent.allSatisfy { $0.image == nil })
                    XCTAssertEqual(agent.agentTask?.status.reason, isAgents ? .screenUnreadable : nil)
                    XCTAssertEqual(panel.said, isAgents ? [] : [L10n.format("agent.screenshots.kept_out", seen.appName)])
                    if isAgents { XCTAssertTrue(session.sent.first?.text.hasPrefix("<task_rules app=\"Aplikacja\" images=\"no\"/>") == true) }
                } else {
                    await sent(3)
                    XCTAssertTrue(session.sent.allSatisfy { $0.image != nil })
                    agent.stop()
                }
                XCTAssertNil(engine.lastObservation?.screenshotJPEG)
            }
        }
    }

    /// The model would see, and click, what is behind it.
    func testAnAppThatIsNotListedInFrontIsNoPictureOfTheOthers() async throws {
        let engine = PerceptionEngine(settings: settings, capture: capture, permissions: Permissions())
        let before = await engine.observe(includeScreenshot: true)
        XCTAssertNotNil(before.screenshotJPEG)
        turn(true) // Another app has the switch, and the one in front isn't an ordinary app.
        backend.log = []
        let after = await engine.observe(includeScreenshot: true)
        XCTAssertNil(after.screenshotJPEG)
        XCTAssertEqual(after.appName, before.appName)
        XCTAssertEqual(backend.log, [])
        apps.append(App(process: before.pid, id: try XCTUnwrap(before.bundleID)))
        let listed = await engine.observe(includeScreenshot: true)
        XCTAssertNotNil(listed.screenshotJPEG)
    }

    // MARK: Saving

    func testTheChoiceOutlivesARestart() {
        XCTAssertNil(defaults.object(forKey: "appsWithoutScreenshots"), "nothing is written without a choice")
        XCTAssertEqual(settings.appsWithoutScreenshots, AppsWithoutScreenshots(), "settings of an earlier version")
        settings.appsWithoutScreenshots.set(true, Self.messages, name: "Wiadomości")
        XCTAssertEqual(makeSettings().appsWithoutScreenshots.names, ["com.apple.mobilesms": "Wiadomości"])
        // It is off this Mac: the choice and its name stay.
        XCTAssertEqual(NoScreenshotsModel.rows(makeSettings().appsWithoutScreenshots, []), [.init(id: "com.apple.mobilesms", name: "Wiadomości", url: nil)])
        settings.appsWithoutScreenshots.set(false, Self.messages, name: "")
        XCTAssertEqual((defaults.object(forKey: "appsWithoutScreenshots") as? [String: String])?.isEmpty, true, "never removed (`ControlledSettings`)")
        XCTAssertEqual(makeSettings().appsWithoutScreenshots, AppsWithoutScreenshots())
    }

    func testADamagedChoiceStopsPicturesUntilTheUserConfirmsIt() async {
        for damaged in [AppSettings.strictPrivacy["appsWithoutScreenshots"] ?? "missing", ["com.apple.MobileSMS"], 3] {
            defaults.set(damaged, forKey: "appsWithoutScreenshots")
            settings = makeSettings()
            XCTAssertTrue(settings.appsWithoutScreenshots.isUnreadable)
            rules = ScreenshotRules(settings: settings) { [unowned self] in apps.map { RunningApp(processID: $0.process, bundleID: $0.id, isRegular: $0.isRegular) } }
            capture = PerceptionScreenCapture(backend: backend, rules: rules, keepWarmDuringIdle: { false })
            var picture = await picture()
            XCTAssertNil(picture)
            turn(true)
            picture = await self.picture()
            XCTAssertNil(picture, "not confirmed yet")
            XCTAssertTrue(makeSettings().appsWithoutScreenshots.isUnreadable, "also after a restart")
            settings.appsWithoutScreenshots.confirm()
            picture = await self.picture()
            XCTAssertEqual(picture, "com.apple.Notes")
            XCTAssertEqual(makeSettings().appsWithoutScreenshots.names.keys.sorted(), ["com.apple.mobilesms"])
        }
    }

    // MARK: Settings

    private static let installed = [("com.apple.Notes", "Notatki"), ("com.apple.mail", "Mail"), (messages, "Wiadomości"), ("com.apple.iCal", "Kalendarz"),
                                    ("com.apple.Passwords", "Hasła"), ("app.hyperglide.mac", "Hyperglide")]
        .map { InstalledApps.Listed(id: $0.0, name: $0.1, url: URL(fileURLWithPath: "/Programy testowe/\($0.1).app")) }

    func testTheListOfApps() async {
        turn(true)
        settings.appsWithoutScreenshots.set(true, "pl.usunieta", name: "Usunięta")
        let model = NoScreenshotsModel(installed: { _ in Self.installed })
        await model.load(settings.appsWithoutScreenshots)
        XCTAssertEqual(model.rows?.map(\.name), ["Usunięta", "Wiadomości", "Hasła", "Kalendarz", "Mail", "Notatki"], "the ones with the switch first")
        turn(true, "com.apple.mail")
        XCTAssertEqual(model.rows?[4].name, "Mail", "a row doesn't jump while it is switched")
        for (words, names) in [("HASLA", ["Hasła"]), (" mobilesms ", ["Wiadomości"]), ("zzz", []), ("  ", model.rows?.map(\.name) ?? [])] {
            model.query = words
            XCTAssertEqual(model.shown.map(\.name), names, words)
        }
    }

    func testReadsBundlesFromFolders() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "zrzuty-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ path: String, _ id: String?) throws -> URL {
            let url = root.appending(path: path, directoryHint: .isDirectory), contents = url.appending(path: "Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info: [String: Any] = id.map { ["CFBundleIdentifier": $0, "CFBundleURLTypes": "damaged"] } ?? [:]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
            return url
        }
        _ = try bundle("A/Pierwsza.app", "pl.pierwsza")
        _ = try bundle("A/Pierwsza.app/Contents/Helpers/Pomocnik.app", "pl.pomocnik")
        _ = try bundle("A/Pakiet/Druga.app", "pl.druga")
        _ = try bundle("A/Pakiet/Kopia.app", "PL.Druga")
        _ = try bundle("A/Bez.app", nil)
        let other = try bundle("B/Dzialajaca.app", "pl.dzialajaca")
        let found = InstalledApps.all(in: [root.appending(path: "A"), root.appending(path: "nie ma")], and: [other])
        XCTAssertEqual(found.map { $0.id.lowercased() }.sorted(), ["pl.druga", "pl.dzialajaca", "pl.pierwsza"])
        XCTAssertEqual(found.first { $0.id == "pl.pierwsza" }?.name, "Pierwsza")
    }

    func testTheSectionOnScreen() async throws {
        let folder = ProcessInfo.processInfo.environment["HG_RENDERS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appending(path: "zrzuty-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func look(_ name: String, query: String = "", installed: [InstalledApps.Listed] = NoScreenshotsTests.installed, _ keys: [String],
                  not absent: [String] = [], apps: [String]) async throws {
            let model = NoScreenshotsModel(installed: { _ in installed })
            model.query = query
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = SettingsTheme.nsCanvas
            window.contentView = NSHostingView(rootView: Form { NoScreenshotsView(settings: settings, model: model) }.settingsForm()
                .background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
            window.setContentSize(NSSize(width: 456, height: 700))
            await model.load(settings.appsWithoutScreenshots)
            for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
                AppLocalization.shared.setSelection(language)
                AccessibleTexts.enable(true)
                _ = AccessibleTexts.all(in: window)
                for _ in 0..<6 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                }
                let shown = AccessibleTexts.all(in: window)
                for key in keys + ["title", "intro", "text.title", "text.detail", "search", "footer"] {
                    XCTAssertTrue(shown.contains { $0.contains(L10n.tr("settings.no_screenshots.\(key)")) }, "\(name)-\(tag): \(key) in \(shown)")
                }
                for key in absent { XCTAssertFalse(shown.contains { $0.contains(L10n.tr("settings.no_screenshots.\(key)")) }, "\(name)-\(tag): \(key)") }
                for app in apps { // The switch says which app it is for.
                    XCTAssertTrue(shown.contains("\(L10n.tr("settings.no_screenshots.title")): \(app)"), "\(name)-\(tag): \(app) in \(shown)")
                }
                XCTAssertTrue(window.uiDebugSnapshot(to: folder.appendingPathComponent("bez-zrzutow-\(name)-\(tag).png")).hasPrefix("window "))
            }
            AppLocalization.shared.setSelection(.polish)
        }

        let unreadable = ["unreadable.title", "unreadable.detail", "unreadable.confirm"]
        try await look("pusto", installed: [], ["no_match"], not: ["on", "off"], apps: []) // Read, and nothing found: not loading for ever.
        try await look("zadna", ["off"], not: ["on"] + unreadable, apps: ["Notatki", "Mail"])
        turn(true)
        settings.appsWithoutScreenshots.set(true, "com.apple.Passwords", name: "Hasła")
        settings.appsWithoutScreenshots.set(true, "pl.usunieta", name: "Program z bardzo długą nazwą, której już nie ma na tym Macu")
        try await look("wlaczone", ["on", "off"], not: unreadable, apps: ["Wiadomości", "Hasła"])
        try await look("szukanie", query: "not", ["off"], not: ["on"], apps: ["Notatki"])
        try await look("brak", query: "zzz", ["no_match"], not: ["on", "off"], apps: [])
        defaults.set(AppsWithoutScreenshots.unknown, forKey: "appsWithoutScreenshots")
        settings = makeSettings()
        try await look("nieczytelna", unreadable, apps: ["Notatki"])
    }
}
