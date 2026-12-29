import AppKit
import AVFoundation
import CoreMedia
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// “No screenshots” on the Shelf and in Astra clips, with the same rules as tasks. The system is made up: a picture is the list of
/// the apps that would be in it. Nothing is captured, recorded or sent.
@MainActor
final class NoScreenshotsShelfAndClipTests: XCTestCase {
    private struct App {
        let process: Int32, id: String
        var isRegular = true
        var location: URL?
    }

    /// `NSWorkspace` as far as the rules look at it. A test changes its list; nothing is launched.
    private final class Workspace: NSObject {
        @objc dynamic var runningApplications: [NSRunningApplication] = []

        /// One app comes and goes at once, as macOS reports one: `change` says only which.
        func runForAMoment(_ app: NSRunningApplication) {
            let list = mutableArrayValue(forKey: "runningApplications")
            list.add(app)
            list.remove(app)
        }
    }

    private final class Program: NSRunningApplication, @unchecked Sendable {
        private let app: App, name: String
        init(_ app: App, name: String = "") {
            (self.app, self.name) = (app, name)
            super.init()
        }
        override var processIdentifier: pid_t { app.process }
        override var bundleIdentifier: String? { app.id }
        override var activationPolicy: NSApplication.ActivationPolicy { app.isRegular ? .regular : .prohibited }
        override var bundleURL: URL? { app.location }
        override var localizedName: String? { name }
    }

    private final class Granted: PermissionsProviding {
        func state(_ kind: PermissionKind) -> PermissionState { .granted }
        func request(_ kind: PermissionKind) async -> PermissionState { .granted }
        func openSystemSettings(_ kind: PermissionKind) {}
    }

    private nonisolated static let messages = "com.apple.MobileSMS"
    private static let canvas = PictureWithoutSwitchTests.canvas
    private static let start = [App(process: 10, id: "com.apple.Notes"), App(process: 20, id: messages), App(process: 30, id: "com.apple.dock"),
                                App(process: 31, id: "app.hyperglide.mac")]
    private var settings: AppSettings!
    private var apps = start
    /// How often the running apps were read.
    private var asked = 0
    private var rules: ScreenshotRules!
    private var workspace: Workspace!
    /// Which app is in front when something is saved on the Shelf.
    private var front: NSRunningApplication?
    private var backend: PictureTestBackend!
    private var capture: PerceptionScreenCapture!
    private var root: URL!
    private var archive: NoteArchive!

    private var clips: ClipTestBackend!
    private var clipCapture: AstraCapture?
    private var clip: AstraClipController!
    private var sent: [(prompt: String, frames: Int, audio: Int)] = []
    /// How often a clip got past the last check.
    private var codexStarts = 0
    private var results: [String] = []
    private var errors: [String] = []
    private var statuses: [AstraClipController.Status] = []
    private var soundLeftOut = 0
    /// Runs after the controller handed the clip over, before the last check.
    private var beforeSending: (@MainActor () -> Void)?
    /// Runs after the last check, while Codex would be starting.
    private var whileCodexStarts: (@MainActor () -> Void)?

    override func setUp() async throws {
        usePolishInterface()
        settings = AppSettings(defaults: InMemoryDefaults(), preferredLanguages: ["pl-PL"])
        AppLocalization.shared.setSelection(.polish)
        settings.model = AppSettings.astraClipModelID
        settings.astraClipConsent = true
        apps = Self.start
        asked = 0
        front = nil
        workspace = Workspace()
        rules = ScreenshotRules(settings: settings, running: { [unowned self] in
            asked += 1
            return apps.map { RunningApp(processID: $0.process, bundleID: $0.id, isRegular: $0.isRegular, location: $0.location) }
        }, workspace: workspace, apps: \.runningApplications)
        backend = PictureTestBackend()
        backend.answer = { [unowned self] key in names(key.scope).map { Data($0.utf8) } }
        capture = PerceptionScreenCapture(backend: backend, rules: rules, keepWarmDuringIdle: { false })
        root = FileManager.default.temporaryDirectory.appending(path: "hg-17-\(UUID().uuidString)")
        archive = NoteArchive(root: root)
        makeClip()
    }

    override func tearDown() async throws {
        clip.reset()
        try? FileManager.default.removeItem(at: root)
    }

    /// What the live backends do with a decision.
    private func names(_ scope: PictureScope) -> String? {
        if scope == .everythingButHyperglide { return apps.filter { $0.id != "app.hyperglide.mac" }.map(\.id).joined(separator: " ") }
        return scope.picked(from: apps, processID: \.process, bundleID: \.id)?.map(\.id).joined(separator: " ")
    }

    private func turn(_ isOn: Bool, _ id: String = messages) { settings.appsWithoutScreenshots.set(isOn, id, name: "Wiadomości") }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(2)) }
        guard condition() else { throw NeverHappened(what: what) }
    }

    private struct NeverHappened: Error { let what: String }

    /// Long enough for anything late to arrive.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(40)) }

    // MARK: The Shelf

    private func shelfPicture(display: CGDirectDisplayID = 7) async throws -> String {
        let contents = try await NoteCapture.read(.screen, settings: settings, screenCapture: capture, hasScreenPermission: { true },
                                                  screenTarget: { (display, Self.canvas) })
        return String(decoding: contents.jpeg ?? Data(), as: UTF8.self)
    }

    private func shelfRefusal() async -> ScreenshotRules.Refusal? {
        do {
            _ = try await shelfPicture()
            return nil
        } catch { return error as? ScreenshotRules.Refusal }
    }

    private func shelf() -> NoteShelf {
        NoteShelf(settings: settings, archive: archive, screenCapture: capture, permissions: Granted(), offscreen: true,
                  frontApp: { [unowned self] in front }, screenTarget: { (7, Self.canvas) })
    }

    /// 1: in front, behind, on another display, started later, also as another copy.
    func testTheProtectedAppIsInNoShelfPicture() async throws {
        turn(true)
        for display in [CGDirectDisplayID(7), 8] {
            let picture = try await shelfPicture(display: display)
            XCTAssertEqual(picture, "com.apple.Notes")
        }
        apps.swapAt(0, 1)
        var picture = try await shelfPicture()
        XCTAssertEqual(picture, "com.apple.Notes")
        apps += [App(process: 40, id: Self.messages), App(process: 41, id: "com.apple.mobilesms"), App(process: 50, id: "com.apple.mail")]
        picture = try await shelfPicture()
        XCTAssertEqual(picture, "com.apple.Notes com.apple.mail")
        XCTAssertTrue(backend.keys.allSatisfy { $0.area == CGSize(width: 2560, height: 1600) }, "the whole display, not a window's corner")
    }

    /// 2: what macOS and its services draw for the protected app.
    private static let system = [App(process: 60, id: "com.apple.notificationcenterui", isRegular: false),
                                 App(process: 61, id: "com.apple.appkit.xpc.openAndSavePanelService", isRegular: false),
                                 App(process: 62, id: "com.apple.quicklook.QuickLookUIService", isRegular: false),
                                 App(process: 63, id: "com.apple.controlcenter", isRegular: false),
                                 App(process: 64, id: "com.apple.WindowManager", isRegular: false)]

    func testNothingTheSystemDrawsIsInAShelfPicture() async throws {
        apps += Self.system
        turn(true)
        let picture = try await shelfPicture()
        XCTAssertEqual(picture, "com.apple.Notes", "no notifications, panels, Quick Look, Control Center, Stage Manager or Dock")
    }

    /// 4: turned on for the first app, for another one, and off again.
    private let changes: [(name: String, before: [String], change: (AppSettings) -> Void)] = [
        ("first", [], { $0.appsWithoutScreenshots.set(true, NoScreenshotsShelfAndClipTests.messages, name: "") }),
        ("another", ["pl.inna"], { $0.appsWithoutScreenshots.set(true, NoScreenshotsShelfAndClipTests.messages, name: "") }),
        ("one that doesn't run", ["pl.inna"], { $0.appsWithoutScreenshots.set(true, "pl.nie.dziala", name: "") }),
        ("off", ["pl.inna"], { $0.appsWithoutScreenshots.set(false, "pl.inna", name: "") }),
    ]

    func testAChangeDropsTheShelfPictureAndKeepsEarlierEntries() async throws {
        for (name, before, change) in changes {
            try await setUp()
            before.forEach { turn(true, $0) }
            let old = ClipNote(kind: .screen, source: "Wiadomości", caption: "wcześniejszy", hasImage: true)
            try await archive.save(old, image: Data([9]))
            // While the picture is being taken.
            backend.holds = "once"
            let shelf = shelf()
            let saving = Task { try await shelf.perform(.save(.screen, "nowy")) }
            try await eventually("\(name): taking") { backend.isHolding }
            change(settings)
            backend.release()
            do {
                _ = try await saving.value
                XCTFail("\(name): saved")
            } catch { XCTAssertEqual(error as? ScreenshotRules.Refusal, .changed, name) }
            var entries = try await archive.list()
            XCTAssertEqual(entries.map(\.caption), ["wcześniejszy"], name)
            let image = try await archive.image(for: old.id)
            XCTAssertEqual(image, Data([9]), name)
            // The next one is fine.
            _ = try await shelf.perform(.save(.screen, "następny"))
            entries = try await archive.list()
            XCTAssertEqual(entries.count, 2, name)
        }
    }

    /// 4: the picture is ready and waits for “Ask before every change”.
    func testAChangeBeforeSavingDropsTheShelfPicture() async throws {
        for (name, before, change) in changes {
            try await setUp()
            before.forEach { turn(true, $0) }
            let shelf = shelf()
            do {
                _ = try await shelf.perform(.save(.screen, "nowy")) { [settings] _ in change(settings!) }
                XCTFail("\(name): saved")
            } catch { XCTAssertEqual(error as? ScreenshotRules.Refusal, .changed, name) }
            let entries = try await archive.list()
            XCTAssertTrue(entries.isEmpty, name)
            // A text isn't a picture.
            _ = try await shelf.perform(.save(.text, "tekst")) { [self] _ in turn(true, "pl.jeszcze.inna") }
            let texts = try await archive.list()
            XCTAssertEqual(texts.map(\.caption), ["tekst"], name)
        }
    }

    /// 6: only Hyperglide and the protected app run. And a list nobody could read.
    func testTheShelfSaysWhyThereIsNoPicture() async throws {
        turn(true)
        apps.removeAll { $0.id == "com.apple.Notes" }
        var refusal = await shelfRefusal()
        XCTAssertEqual(refusal, .nothingLeft)
        apps = Self.start
        settings.appsWithoutScreenshots = AppsWithoutScreenshots(saved: 3)
        refusal = await shelfRefusal()
        XCTAssertEqual(refusal, .unreadable)
        turn(true)
        refusal = await shelfRefusal()
        XCTAssertEqual(refusal, .unreadable, "not confirmed yet")
        XCTAssertEqual(backend.log, [], "macOS isn't even asked")
        settings.appsWithoutScreenshots.confirm()
        let picture = try await shelfPicture()
        XCTAssertEqual(picture, "com.apple.Notes")
    }

    /// The message a model gets when it interprets a command about the Shelf.
    private func shelfForTheModel(_ shelf: NoteShelf) async throws -> String {
        let facts = ShelfRequestFacts(operation: .copy, scope: .all, number: nil, destination: .here, isCurrentThread: false, hasCaption: false)
        let contents = try await shelf.interpretationContents()
        let plan = try XCTUnwrap(ShelfInterpretationPlan(utterance: "Skopiuj ostatni wpis z półki", facts: facts, contents: contents))
        return plan.request.message
    }

    /// The protected app is in front, the picture shows what is behind it: its name isn't kept with it, so no model gets it.
    func testAShelfPictureDoesNotNameTheProtectedApp() async throws {
        let messages = Program(Self.start[1], name: "Wiadomości"), notes = Program(Self.start[0], name: "Notatki")
        let menuBar = Program(App(process: 42, id: "pl.pasek", isRegular: false), name: "Pasek")
        apps.append(App(process: 42, id: "pl.pasek", isRegular: false))
        let shelf = shelf()
        turn(true)
        for (app, name) in [(messages, ""), (notes, "Notatki"), (menuBar, ""), (nil, "")] {
            front = app
            _ = try await shelf.perform(.save(.screen, "zrzut"))
            let saved = try await archive.list()
            XCTAssertEqual(saved.first?.source, name)
            XCTAssertEqual(saved.first?.hasImage, true)
        }
        let message = try await shelfForTheModel(shelf)
        XCTAssertTrue(message.contains("app=\"Notatki\""), message)
        XCTAssertEqual(message.components(separatedBy: "kind=screen").count, 5, message)
        for name in ["Wiadomości", "MobileSMS", "Pasek"] { XCTAssertFalse(message.contains(name), message) }
        // Another kind of entry, and one saved before the switch, keep their names.
        front = messages
        _ = try await shelf.perform(.save(.text, "tekst"))
        var saved = try await archive.list()
        XCTAssertEqual(saved.first?.source, "Wiadomości")
        turn(false)
        _ = try await shelf.perform(.save(.screen, "bez przełącznika"))
        turn(true)
        saved = try await archive.list()
        XCTAssertEqual(saved.first?.source, "Wiadomości", "as without a switch")
    }

    func testAShelfWithoutASourceTakesNoPicture() async throws {
        let shelf = NoteShelf(settings: settings, archive: archive, permissions: Granted(), offscreen: true,
                  frontApp: { [unowned self] in front }, screenTarget: { (7, Self.canvas) })
        do { _ = try await shelf.perform(.save(.screen, "")); XCTFail("saved") } catch NoteError.noScreenshot {}
        do {
            _ = try await NoteCapture.read(.screen, settings: settings, hasScreenPermission: { true }, screenTarget: { (7, Self.canvas) })
            XCTFail("read")
        } catch NoteError.noScreenshot {}
    }

    func testTheRefusalsInBothLanguagesNameNoApp() {
        for refusal in [ScreenshotRules.Refusal.unreadable, .nothingLeft, .changed] {
            var texts: Set<String> = []
            for (language, name) in [(InterfaceLanguage.polish, "Bez zrzutów"), (.english, "No screenshots")] {
                AppLocalization.shared.setSelection(language)
                let text = refusal.localizedDescription
                XCTAssertTrue(text.contains(name), text)
                XCTAssertEqual(AstraCaptureError.leftOut(refusal).localizedDescription, text)
                texts.insert(text)
            }
            XCTAssertEqual(texts.count, 2)
        }
    }

    // MARK: Clips

    /// Wired as in AppDelegate, with a made-up system and Codex.
    private func makeClip() {
        clips = ClipTestBackend { [unowned self] in names($0) }
        clipCapture = nil
        codexStarts = 0
        (sent, results, errors, beforeSending, whileCodexStarts) = ([], [], [], nil, nil)
        (statuses, soundLeftOut) = ([], 0)
        let guarded = AstraClipPolicy.guardedAnalyze(settings: settings) { [weak self] prompt, frames, audio in
            await MainActor.run {
                self?.codexStarts += 1
                self?.whileCodexStarts?()
            }
            try await Task.sleep(for: .milliseconds(5))
            await MainActor.run { self?.sent.append((prompt, frames.count, audio.count)) }
            return "opis"
        }
        clip = AstraClipController(
            isEnabled: true, prompt: AstraClipPolicy.prompt,
            startCapture: { [unowned self] in
                let capture = AstraCapture(backend: clips, rules: rules)
                clipCapture = capture
                try await capture.start()
            },
            finishCapture: { [unowned self] in try await clipCapture!.finish() },
            cancelCapture: { [unowned self] in clipCapture?.cancel() },
            rules: rules,
            bindAnalysis: { [weak self] in
                return { prompt, frames, audio in
                    await MainActor.run { self?.beforeSending?() }
                    return try await guarded(prompt, frames, audio)
                }
            },
            onSoundLeftOut: { [unowned self] in soundLeftOut += 1 },
            onStatus: { [unowned self] in statuses.append($0) },
            onResult: { [unowned self] in results.append($0) },
            onError: { [unowned self] in errors.append(AstraClipPolicy.errorText($0)) })
    }

    private func record() async throws {
        clip.shortcutPressed()
        try await eventually("recording") { clip.status == .recording }
    }

    private func finish() async throws {
        let before = results.count
        clip.shortcutReleased()
        try await eventually("described") { results.count > before }
    }

    private func launch(_ app: App) {
        apps.append(app)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
    }

    /// 1: in front, behind, on another display, started or given a window while the clip runs. The filter is chosen once, by app.
    func testTheProtectedAppIsInNoClip() async throws {
        turn(true)
        try await record()
        try await finish()
        apps.swapAt(0, 1)
        try await record()
        launch(App(process: 40, id: Self.messages))
        try await finish()
        apps.removeAll { $0.id == Self.messages }
        try await record()
        launch(App(process: 41, id: "com.apple.mobilesms"))
        try await finish()
        XCTAssertEqual(clips.shown, ["com.apple.Notes", "com.apple.Notes", "com.apple.Notes"])
        XCTAssertEqual(sent.map(\.frames), [1, 1, 1])
        for scope in clips.scopes {
            for process in [Int32(20), 40, 41] { XCTAssertFalse(scope.shows(processID: process, bundleID: Self.messages)) }
        }
        let made = AstraCapture.configuration(width: 1280, height: 800, frameInterval: 0.5, area: CGSize(width: 2560, height: 1600), capturesAudio: false)
        XCTAssertEqual(made.sourceRect, CGRect(x: 0, y: 0, width: 2560, height: 1600), "in points, from the display's own corner")
        XCTAssertEqual([made.width, made.height], [1280, 800], "as without a switch")
        XCTAssertFalse(made.capturesAudio)
    }

    /// 2: what macOS and its services draw for the protected app.
    func testNothingTheSystemDrawsIsInAClip() async throws {
        apps += Self.system
        turn(true)
        try await record()
        try await finish()
        XCTAssertEqual(clips.shown, ["com.apple.Notes"])
    }

    /// 4: at every moment from the press to the sending.
    func testAChangeDiscardsTheWholeClip() async throws {
        for (name, before, change) in changes {
            for moment in ["create", "start", "recording", "stop", "before sending", "while Codex starts"] {
                try await setUp()
                let what = "\(name), \(moment)"
                before.forEach { turn(true, $0) }
                switch moment {
                case "create", "start":
                    clips.holds = moment
                    clip.shortcutPressed()
                    try await eventually(what) { clips.isHolding }
                    change(settings)
                    clips.release()
                case "recording":
                    try await record()
                    change(settings)
                case "stop":
                    try await record()
                    clips.holds = moment
                    clip.shortcutReleased()
                    try await eventually(what) { clips.isHolding }
                    change(settings)
                    clips.release()
                case "before sending":
                    beforeSending = { [settings] in change(settings!) }
                    try await record()
                    clip.shortcutReleased()
                default:
                    whileCodexStarts = { [settings] in change(settings!) }
                    try await record()
                    clip.shortcutReleased()
                }
                try await eventually("\(what): over") { clip.status == .idle && !clip.isConnectionInUse }
                clip.shortcutReleased()
                try await settle()
                XCTAssertEqual(sent.count, 0, what)
                XCTAssertEqual(codexStarts, moment == "while Codex starts" ? 1 : 0, "\(what): Codex isn't even started")
                XCTAssertEqual(results, [], what)
                XCTAssertEqual(errors, [], "\(what): cancelled, as with Esc")
                XCTAssertEqual(clips.running, 0, "\(what): the stream is gone")
                // The next clip is a new one, under the new rules.
                (beforeSending, whileCodexStarts) = (nil, nil)
                try await record()
                try await finish()
                XCTAssertEqual(sent.count, 1, what)
                XCTAssertEqual(clips.scopes.last, rules.scope, what)
            }
        }
    }

    /// An app that only starts or quits doesn't end the clip.
    func testAnotherAppStartingKeepsTheClip() async throws {
        turn(true, "pl.nie.dziala")
        try await record()
        launch(App(process: 50, id: "com.apple.mail"))
        try await settle()
        XCTAssertEqual(clip.status, .recording)
        try await finish()
        XCTAssertGreaterThan(try XCTUnwrap(sent.last).audio, 0, "with its sound")
        XCTAssertEqual(sent.last?.prompt, AstraClipPolicy.prompt)
        XCTAssertEqual(clips.shown, ["com.apple.Notes com.apple.MobileSMS"], "the new app isn't in it")
    }

    /// 6: only Hyperglide and the protected app run. And a list nobody could read.
    func testWithNothingToShowThereIsNoClip() async throws {
        func refused(_ refusal: ScreenshotRules.Refusal, _ what: String) async throws {
            errors = []
            clip.shortcutPressed()
            try await eventually(what) { !errors.isEmpty }
            clip.shortcutReleased()
            try await settle()
            XCTAssertEqual(errors, ["Astra: " + refusal.localizedDescription], what)
            XCTAssertEqual(clip.status, .idle, what)
        }
        turn(true)
        apps.removeAll { $0.id == "com.apple.Notes" }
        try await refused(.nothingLeft, "nothing left")
        apps = Self.start
        settings.appsWithoutScreenshots = AppsWithoutScreenshots(saved: 3)
        try await refused(.unreadable, "unreadable")
        turn(true)
        try await refused(.unreadable, "not confirmed yet")
        XCTAssertEqual(clips.scopes, [], "macOS isn't even asked")
        XCTAssertTrue(sent.isEmpty)
        settings.appsWithoutScreenshots.confirm()
        // macOS lists none of the allowed apps.
        clips.listsNothing = true
        try await refused(.nothingLeft, "not listed")
        clips.listsNothing = false
        try await record()
        try await finish()
        XCTAssertEqual(clips.shown, ["com.apple.Notes"])
    }

    /// No sound while an app with the switch runs: from the start, or from any moment of the clip.
    func testTheSoundIsLeftOut() async throws {
        let silent = AstraClipPolicy.withoutSound(AstraClipPolicy.prompt)
        let menuBar = App(process: 42, id: "pl.pasek", isRegular: false)
        let cases: [(name: String, running: [App], during: () -> Void)] = [
            ("runs", Self.start, {}),
            ("runs in the menu bar", [Self.start[0], menuBar], {}),
            ("quits", Self.start, { self.apps.removeAll { $0.id == Self.messages } }),
            ("starts", [Self.start[0]], { self.launch(Self.start[1]) }),
            ("starts, and macOS says nothing", [Self.start[0]], { self.apps.append(menuBar) }),
        ]
        for (name, running, during) in cases {
            try await setUp()
            turn(true)
            turn(true, "pl.pasek")
            apps = running
            try await record()
            let startsWithSound = running.count == 1
            XCTAssertEqual(clips.audio, [startsWithSound], "\(name): not even recorded when it is known")
            XCTAssertEqual(AstraClipPolicy.panelStatus(clip.status, shortcut: "⌃⌥V", hasSound: clip.hasSound)?.title,
                           startsWithSound ? "Astra nagrywa ekran i dźwięk" : "Astra nagrywa ekran bez dźwięku", name)
            during()
            try await settle()
            try await finish()
            XCTAssertEqual(sent.map(\.audio), [0], name)
            XCTAssertEqual(sent.map(\.frames), [1], "\(name): the picture stays")
            XCTAssertEqual(sent.map(\.prompt), [silent], name)
        }
        // It started and quit again within the clip.
        try await setUp()
        turn(true)
        apps = [Self.start[0]]
        try await record()
        launch(Self.start[1])
        try await eventually("noticed") { !clip.hasSound }
        apps.removeLast()
        rules.changes.send()
        try await finish()
        XCTAssertEqual(sent.map(\.audio), [0])
        // The next clip has its sound again.
        try await record()
        try await finish()
        XCTAssertGreaterThan(try XCTUnwrap(sent.last).audio, 0)
        XCTAssertEqual(sent.last?.prompt, AstraClipPolicy.prompt)
        for name in ["Wiadomości", "MobileSMS", "zrzut"] { XCTAssertFalse(silent.localizedCaseInsensitiveContains(name)) }
    }

    /// A bundle on disk with one inside it. Nothing in them can run.
    private func bundle(_ id: String, helper: String, suffix: String = "app") throws -> URL {
        let outer = root.appending(path: "Aplikacja \(id).\(suffix)"), inner = outer.appending(path: "Contents/Frameworks/Pomocnik.app")
        for (url, id) in [(outer, id), (inner, helper)] {
            try FileManager.default.createDirectory(at: url.appending(path: "Contents"), withIntermediateDirectories: true)
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
            try info.write(to: url.appending(path: "Contents/Info.plist"))
        }
        return inner
    }

    /// Only the notification names the app. No KVO change, and the current list never includes it.
    func testTheNotificationAloneTakesTheSound() async throws {
        turn(true)
        apps = [Self.start[0]]
        let version = rules.version
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            try await record()
            XCTAssertTrue(clip.hasSound)
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil,
                                                       userInfo: [NSWorkspace.applicationUserInfoKey: Program(Self.start[1])])
            XCTAssertFalse(clip.hasSound, "\(name): before handing over the clip")
            try await finish()
            XCTAssertEqual(sent.last?.audio, 0, name.rawValue)
            XCTAssertEqual(sent.last?.frames, 1)
            XCTAssertEqual(rules.version, version)
        }
    }

    /// It starts, makes a sound and is gone before anybody could look: the running apps never show it, and no notification comes.
    func testAnAppThatRanForAMomentTakesTheSound() async throws {
        for kind in ["ordinary", "menu bar", "helper", "helper in .APP"] {
            for moment in ["start", "recording", "stop"] {
                try await setUp()
                let what = "\(kind), \(moment)"
                turn(true)
                apps = [Self.start[0]]
                let app = switch kind {
                case "ordinary": App(process: 40, id: "com.apple.mobilesms")
                case "menu bar": App(process: 40, id: Self.messages, isRegular: false)
                default: try App(process: 40, id: "pl.pomocnik", isRegular: false,
                                 location: bundle(Self.messages, helper: "pl.pomocnik", suffix: kind == "helper" ? "app" : "APP"))
                }
                if moment == "recording" {
                    try await record()
                    workspace.runForAMoment(Program(app))
                    XCTAssertFalse(clip.hasSound, "\(what): at once")
                    workspace.runForAMoment(Program(app))
                    let row = AstraClipPolicy.panelStatus(clip.status, shortcut: "⌃⌥V", hasSound: clip.hasSound, recordingStartedAt: .distantPast)
                    XCTAssertEqual(row?.title, "Astra nagrywa ekran bez dźwięku", what)
                    XCTAssertEqual(row?.startedAt, .distantPast, "\(what): the clock goes on")
                    clip.shortcutReleased()
                } else {
                    if moment == "stop" { try await record() }
                    clips.holds = moment
                    if moment == "stop" { clip.shortcutReleased() } else { clip.shortcutPressed() }
                    try await eventually(what) { clips.isHolding }
                    workspace.runForAMoment(Program(app))
                    clips.release()
                    if moment == "start" {
                        try await eventually(what) { clip.status == .recording }
                        clip.shortcutReleased()
                    }
                }
                try await eventually("\(what): described") { !results.isEmpty }
                XCTAssertEqual(clips.audio, [true], "\(what): it started with sound")
                XCTAssertEqual(sent.map(\.audio), [0], what)
                XCTAssertEqual(sent.map(\.frames), [1], what)
                XCTAssertEqual(sent.map(\.prompt), [AstraClipPolicy.withoutSound(AstraClipPolicy.prompt)], what)
                XCTAssertEqual(soundLeftOut, 1, "\(what): said once")
                XCTAssertEqual(statuses, [.starting, .recording, .analyzing, .idle], "\(what): the recording begins once")
                // The next clip has its sound again.
                try await record()
                try await finish()
                XCTAssertGreaterThan(try XCTUnwrap(sent.last).audio, 0, what)
            }
        }
    }

    /// macOS may also hand over the whole list anew.
    func testAnAppInAReplacedListTakesTheSound() async throws {
        turn(true)
        apps = [Self.start[0]]
        try await record()
        let notes = Program(Self.start[0])
        workspace.runningApplications = [notes, Program(Self.start[1])]
        workspace.runningApplications = [notes]
        try await finish()
        XCTAssertEqual(sent.map(\.audio), [0])
    }

    /// Nothing is taken from the sound because of others: not by a similar identifier, nor for an app that has its own switch.
    func testOtherAppsKeepTheSound() async throws {
        turn(true)
        let inside = try bundle(Self.messages, helper: "pl.narzedzie"), elsewhere = try bundle("pl.inna", helper: "pl.inna.pomocnik")
        let others = [App(process: 50, id: "com.apple.mail"), App(process: 51, id: "pl.pasek", isRegular: false),
                      App(process: 52, id: Self.messages + ".helper", isRegular: false),
                      App(process: 53, id: "pl.inna.pomocnik", isRegular: false, location: elsewhere),
                      App(process: 54, id: "pl.narzedzie", isRegular: true, location: inside)]
        // The protected one ran before this clip.
        workspace.runForAMoment(Program(Self.start[1]))
        apps = [Self.start[0]] + others
        try await record()
        for app in others { workspace.runForAMoment(Program(app)) }
        try await finish()
        XCTAssertEqual(clips.audio, [true])
        XCTAssertGreaterThan(try XCTUnwrap(sent.last).audio, 0)
        XCTAssertEqual(sent.last?.prompt, AstraClipPolicy.prompt)
        XCTAssertEqual(soundLeftOut, 0)
        // A helper that runs without its app, from the start.
        apps = [Self.start[0], App(process: 55, id: "pl.narzedzie", isRegular: false, location: inside)]
        try await record()
        try await finish()
        XCTAssertEqual(clips.audio.last, false)
        XCTAssertEqual(sent.last?.audio, 0)
    }

    /// How macOS describes an app, read off the Finder. Nothing is done with it.
    func testARealRunningAppIsRecognized() async throws {
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        turn(true, "com.apple.finder")
        apps = [Self.start[0]]
        try await record()
        workspace.runForAMoment(finder)
        try await finish()
        XCTAssertEqual(sent.map(\.audio), [0])
        let read = ScreenshotRules.runningNow().first { $0.bundleID == "com.apple.finder" }
        XCTAssertEqual(read?.location?.lastPathComponent, "Finder.app")
    }

    /// The Shelf and clips with rules and no switch: as without rules.
    func testWithRulesAndNoSwitchNothingChanges() async throws {
        let picture = try await shelfPicture()
        XCTAssertEqual(picture, "com.apple.Notes com.apple.MobileSMS com.apple.dock")
        XCTAssertEqual(backend.keys, [.init(displayID: 7, width: 1280, height: 800)])
        try await record()
        launch(App(process: 50, id: "com.apple.mail"))
        workspace.runForAMoment(Program(Self.start[1]))
        try await settle()
        try await finish()
        XCTAssertEqual(soundLeftOut, 0)
        XCTAssertEqual(clips.scopes, [.everythingButHyperglide])
        XCTAssertEqual(clips.audio, [true])
        XCTAssertEqual(sent.map(\.prompt), [AstraClipPolicy.prompt])
        XCTAssertGreaterThan(try XCTUnwrap(sent.last).audio, 0)
        XCTAssertEqual(asked, 0, "the running apps aren't even read")
    }
}

/// Writes down what a clip asked of ScreenCaptureKit. A stream gives one frame, and some sound if asked for it.
@MainActor
private final class ClipTestBackend: AstraCaptureBackend {
    private(set) var scopes: [PictureScope] = []
    private(set) var shown: [String] = []
    private(set) var audio: [Bool] = []
    /// Streams started and not stopped.
    fileprivate(set) var running = 0
    /// macOS doesn't list any of the apps yet.
    var listsNothing = false
    /// The next step of this kind ("create", "start", "stop") waits for `release()`.
    var holds: String?
    private(set) var isHolding = false
    private var held: CheckedContinuation<Void, Never>?
    private let names: @MainActor (PictureScope) -> String?

    init(names: @escaping @MainActor (PictureScope) -> String?) { self.names = names }

    func hasScreenRecordingPermission() -> Bool { true }

    func createStream(recorder: AstraCaptureRecorder, maxDimension: Int, frameInterval: TimeInterval, scope: PictureScope, capturesAudio: Bool,
                      onUnexpectedError: @escaping @Sendable (Error) -> Void) async throws -> any AstraCaptureStream {
        scopes.append(scope)
        audio.append(capturesAudio)
        await hold("create")
        guard !listsNothing, let names = names(scope) else { throw AstraCaptureError.leftOut(.nothingLeft) }
        shown.append(names)
        return Stream(backend: self, recorder: recorder, capturesAudio: capturesAudio)
    }

    func release() {
        isHolding = false
        held?.resume()
        held = nil
    }

    fileprivate func hold(_ kind: String) async {
        guard holds == kind else { return }
        holds = nil
        isHolding = true
        await withCheckedContinuation { held = $0 }
    }

    private final class Stream: AstraCaptureStream, @unchecked Sendable {
        private let backend: ClipTestBackend, recorder: AstraCaptureRecorder, capturesAudio: Bool

        init(backend: ClipTestBackend, recorder: AstraCaptureRecorder, capturesAudio: Bool) {
            (self.backend, self.recorder, self.capturesAudio) = (backend, recorder, capturesAudio)
        }

        func startCapture() async throws {
            await MainActor.run { backend.running += 1 }
            await backend.hold("start")
            let frame = await MainActor.run { PerceptionPixelBufferBox(buffer: PictureTestBackend.frame(64, 40)) }
            let sound = capturesAudio ? try Self.sound() : nil
            recorder.sampleQueue.sync {
                recorder.handleVideoPixelBuffer(frame.buffer, timestamp: 0)
                if let sound { recorder.handleAudioSample(sound) }
            }
        }

        func stopCapture() async throws {
            await backend.hold("stop")
            await MainActor.run { backend.running -= 1 }
        }

        /// A tenth of a second, loud enough not to be silence.
        private static func sound() throws -> CMSampleBuffer {
            let samples = [Int16](repeating: 9000, count: 1600)
            let size = samples.count * 2
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                               offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            let bytes = try XCTUnwrap(block)
            CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: bytes, offsetIntoDestination: 0, dataLength: size)
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
            var buffer: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bytes, formatDescription: format.formatDescription,
                                                                 sampleCount: samples.count, presentationTimeStamp: .zero,
                                                                 packetDescriptions: nil, sampleBufferOut: &buffer)
            return try XCTUnwrap(buffer)
        }
    }
}
