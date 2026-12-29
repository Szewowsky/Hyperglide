import AppKit
import GlideCore
import XCTest
@testable import Glide

/// The updater's Mac, made up: no network, no files, no relaunch.
@MainActor
final class FakeUpdateEnvironment: UpdateEnvironment {
    struct Offline: Error {}

    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var snoozedUntil: Date?
    var manifest: Result<UpdateManifest, Error> = .failure(Offline())
    var blocker: InstallBlocker?
    var downloadError: Error?
    var verifyError: Error?
    var stageError: Error?
    var duringDownload: (@MainActor (Double) -> Void) async -> Void = { _ in }
    var duringStage: () async -> Void = {}
    var log: [String] = []

    func fetchManifest() async throws -> UpdateManifest {
        log.append("fetch")
        return try manifest.get()
    }

    func installBlocker(for manifest: UpdateManifest) -> InstallBlocker? { blocker }

    func download(_ manifest: UpdateManifest, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> URL {
        log.append("download")
        await duringDownload(progress)
        if let downloadError { throw downloadError }
        return URL(fileURLWithPath: "/nowhere/update.dmg")
    }

    func verify(_ package: URL, _ manifest: UpdateManifest) async throws {
        if let verifyError { throw verifyError }
    }

    func stage(_ package: URL, _ manifest: UpdateManifest) async throws -> URL {
        log.append("stage")
        await duringStage()
        if let stageError { throw stageError }
        return URL(fileURLWithPath: "/nowhere/staged.app")
    }

    func replaceAndRelaunch(with staged: URL) throws { log.append("replace") }
    func discard(package: URL) { log.append("discard package") }
    func discard(staged: URL) { log.append("discard staged") }
    func openInBrowser(_ url: URL) { log.append("open \(url.absoluteString)") }

    static func manifest(build: Int = 31, system: String = "14.0", pl: [String]? = nil, en: [String]? = nil) throws -> UpdateManifest {
        let pl = pl ?? ["Aktualizacje bezpośrednio w aplikacji.", "Komendy po angielsku i własna długość klipu Astry.",
                        "Szybszy start i mniej pracy w tle."]
        let en = en ?? ["Update directly in Hyperglide.", "English voice commands and custom Astra clip lengths.",
                        "Faster launch and less work in the background."]
        return try UpdateManifest(data: JSONSerialization.data(withJSONObject: [
            "shortVersion": "0.6.0", "build": build, "displayVersion": "0.6.0 Preview 8",
            "url": "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg", "sha256": String(repeating: "0", count: 64),
            "size": 11_000_000, "minimumSystemVersion": system, "notes": ["pl": pl, "en": en],
            "releaseURL": "https://github.com/Szewowsky/Hyperglide/releases/tag/v1",
        ] as [String: Any]))
    }
}

/// The coordinator with a made-up Mac, a clock that moves only when told, and a window that never reaches the screen.
@MainActor
final class UpdateRig {
    let environment = FakeUpdateEnvironment()
    let settings: AppSettings
    let updater: Updater
    let model: UpdateModel
    let window: UpdateWindowController
    private(set) var coordinator: UpdateCoordinator!
    var clock: TimeInterval = 1_000
    /// What is under way. Ignored once `blocker` is replaced.
    var busy: UpdateBlocker?
    lazy var blocker: (UpdateQuiet.Moment) -> UpdateBlocker? = { [unowned self] moment in
        guard let busy = self.busy else { return nil }
        let onlyRestart: Set<UpdateBlocker> = [.draft, .openEditor, .voiceModelDownload, .savingSettings, .settingsSaveFailed, .skillFile, .skillSheet]
        return moment == .prompt && onlyRestart.contains(busy) ? nil : busy
    }
    private(set) var announced: [String] = []
    private(set) var states: [UpdateState] = []

    init(settings: AppSettings? = nil) throws {
        self.settings = settings ?? AppSettings(defaults: nil)
        let current = try XCTUnwrap(UpdateVersion(shortVersion: "0.6.0", build: 30))
        updater = Updater(environment: environment, current: current, system: [15, 2, 0])
        model = UpdateModel(installed: current)
        window = UpdateWindowController(model: model, offscreen: true)
        window.reduceMotion = { true }
        environment.manifest = .success(try FakeUpdateEnvironment.manifest())
        coordinator = UpdateCoordinator(updater: updater, settings: self.settings, window: window, model: model,
                                        blocker: { [unowned self] in self.blocker($0) },
                                        now: { [unowned self] in self.clock }, runsTimers: false)
        coordinator.announce = { [unowned self] in self.announced.append($0) }
        coordinator.onState = { [unowned self] in self.states.append($0) }
    }

    /// Passes time as the once-a-second look does.
    func wait(_ seconds: Int) {
        for _ in 0..<seconds {
            clock += 1
            coordinator.look()
        }
    }

    /// A button pressed after the window has settled, and everything it started.
    func press(_ action: (UpdateModel) -> () -> Void) async {
        clock += 1
        action(model)()
        await settle()
    }

    func settle() async {
        for _ in 0..<60 { await Task.yield() }
    }

    /// Downloaded and checked, with the window open.
    func makeReady() async {
        await coordinator.tick()
        coordinator.showWindow()
        await press(\.onDownload)
        XCTAssertEqual(updater.state.menuTitle, UpdateState.ready(updater.state.manifest!).menuTitle)
        environment.log = []
    }
}
