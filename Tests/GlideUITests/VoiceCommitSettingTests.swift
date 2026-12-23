import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

@MainActor
final class VoiceCommitSettingTests: XCTestCase {
    private let suite = "app.glide.tests.voice-commit-\(UUID())"
    private var defaults: UserDefaults!

    override func setUp() { defaults = InMemoryDefaults(suiteName: suite) }
    override func tearDown() { InMemoryDefaults().removePersistentDomain(forName: suite) }

    func testAPauseSavedEarlierSurvivesTheNewDefault() {
        defaults.set(1.5, forKey: "voiceCommitPause") // Saved by 0.3.2.
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.voiceCommitMode, .fixed, "nothing changes for them until they choose quiet")
        XCTAssertEqual(settings.voiceCommitPause, 1.5)
        XCTAssertNil(defaults.object(forKey: "voiceCommitMode"), "reading settings writes nothing")
        XCTAssertEqual(defaults.double(forKey: "voiceCommitPause"), 1.5)

        settings.voiceCommitMode = .auto
        let reopened = AppSettings(defaults: defaults)
        XCTAssertEqual(reopened.voiceCommitMode, .auto)
        XCTAssertEqual(reopened.voiceCommitPause, 1.5, "the pause is kept as the limit")
    }

    func testTheBarNamesThePauseThatReallyApplies() async {
        usePolishInterface()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        settings.voiceLocale = "pl-PL"
        settings.voiceAccuracy = .parakeetV3
        settings.voiceCommitPause = 1.5
        let perf = PerfTrace(file: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-perf.jsonl"), isEnabled: { false })
        let ready = VoiceModelStore(selection: .parakeetV3, root: FileManager.default.temporaryDirectory,
                                    decoder: { _, _ in .text("") }, perf: perf, observeMemoryPressure: false)
        let panel = CommandPanelController(settings: settings, offscreen: true, voiceModel: ready)
        XCTAssertEqual(panel.model.pauseText, "1,5 s", "the default is the fixed pause")
        settings.voiceCommitMode = .auto
        XCTAssertEqual(panel.model.pauseText, "0,6 s")
        settings.voiceLocale = "hi-IN" // Not one of the model's languages: Apple and the fixed pause.
        XCTAssertEqual(panel.model.pauseText, "1,5 s")

        let missing = VoiceModelStore(selection: .parakeetV3, root: FileManager.default.temporaryDirectory,
                                      isDownloaded: { _, _ in false }, perf: perf, observeMemoryPressure: false)
        settings.voiceLocale = "pl-PL"
        XCTAssertEqual(CommandPanelController(settings: settings, offscreen: true, voiceModel: missing).model.pauseText, "1,5 s")
    }
}
