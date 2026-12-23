import Foundation
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class AppSettingsDefaultsTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeDefaults() -> (suite: String, defaults: UserDefaults) {
        let suite = "app.hyperglide.tests.defaults.\(UUID().uuidString)"
        suites.append(suite)
        return (suite, InMemoryDefaults(suiteName: suite)!)
    }

    func testFreshDomainUsesNewDefaultsWithoutWritingToDefaults() {
        let (suite, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults)

        XCTAssertEqual(settings.model, "sonnet")
        XCTAssertEqual(settings.effort, "low")
        XCTAssertEqual(settings.maxStepsPerTask, 80)
        XCTAssertTrue(settings.hybridBar)
        XCTAssertEqual(settings.voiceCommitMode, .fixed)
        XCTAssertEqual(settings.voiceCommitPause, 0.7, accuracy: 0.001)
        XCTAssertEqual(settings.voiceAccuracy, .parakeetV3)
        XCTAssertEqual(settings.customInstructions, "")
        XCTAssertEqual(settings.voiceLocale, "")
        XCTAssertTrue(settings.localPushToTalk)
        XCTAssertFalse(settings.localPushToTalkWasChosen)
        XCTAssertTrue(settings.pushToTalk)
        XCTAssertFalse(settings.speakReplies)
        XCTAssertTrue(settings.pauseOnUserInput)
        XCTAssertTrue(settings.instantCommands)
        XCTAssertFalse(settings.hasCompletedOnboarding)
        XCTAssertNil(defaults.persistentDomain(forName: suite))

        // Switching away and back to Claude with no remembered Claude model falls back to sonnet.
        settings.selectProvider("codex")
        settings.selectProvider(AppSettings.claudeProviderID)
        XCTAssertEqual(settings.model, "sonnet")
    }

    func testSavedOldValuesTakePrecedenceOverNewDefaults() {
        let (_, defaults) = makeDefaults()
        defaults.set("haiku", forKey: "model")
        defaults.set("medium", forKey: "effort")
        defaults.set(40, forKey: "maxStepsPerTask")
        defaults.set(false, forKey: "hybridCommandBar")
        defaults.set("auto", forKey: "voiceCommitMode")
        defaults.set(1.5, forKey: "voiceCommitPause")
        defaults.set("best", forKey: "voiceAccuracy")
        defaults.set("Keep replies short", forKey: "customInstructions")
        defaults.set("pl-PL", forKey: "voiceLocale")
        defaults.set(false, forKey: "localPushToTalk")
        defaults.set(true, forKey: "speakReplies")
        defaults.set(false, forKey: "pushToTalk")
        defaults.set(false, forKey: "pauseOnUserInput")
        defaults.set(false, forKey: "instantCommands")
        defaults.set(true, forKey: "hasCompletedOnboarding")

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.model, "haiku")
        XCTAssertEqual(settings.effort, "medium")
        XCTAssertEqual(settings.maxStepsPerTask, 40)
        XCTAssertFalse(settings.hybridBar)
        XCTAssertEqual(settings.voiceCommitMode, .auto)
        XCTAssertEqual(settings.voiceCommitPause, 1.5, accuracy: 0.001)
        XCTAssertEqual(settings.voiceAccuracy, .best)
        XCTAssertEqual(settings.customInstructions, "Keep replies short")
        XCTAssertEqual(settings.voiceLocale, "pl-PL")
        XCTAssertFalse(settings.localPushToTalk)
        XCTAssertTrue(settings.localPushToTalkWasChosen)
        XCTAssertFalse(settings.pushToTalk)
        XCTAssertTrue(settings.speakReplies)
        XCTAssertFalse(settings.pauseOnUserInput)
        XCTAssertFalse(settings.instantCommands)
        XCTAssertTrue(settings.hasCompletedOnboarding)
    }

    func testZeroMeansUnsetSemanticsPreserveSavedValues() {
        let (_, defaults) = makeDefaults()
        defaults.set(0, forKey: "maxStepsPerTask")
        defaults.set(0.0, forKey: "voiceCommitPause")
        defaults.set("appleOnly", forKey: "voiceAccuracy")

        let unset = AppSettings(defaults: defaults)
        XCTAssertEqual(unset.maxStepsPerTask, 80)
        XCTAssertEqual(unset.voiceCommitPause, 0.7, accuracy: 0.001)
        XCTAssertEqual(unset.voiceAccuracy, .appleOnly)

        defaults.set(25, forKey: "maxStepsPerTask")
        defaults.set(1.2, forKey: "voiceCommitPause")
        let explicit = AppSettings(defaults: defaults)
        XCTAssertEqual(explicit.maxStepsPerTask, 25)
        XCTAssertEqual(explicit.voiceCommitPause, 1.2, accuracy: 0.001)
    }

    func testParakeetDefaultUnsupportedLocaleFallsBackToAppleAndSupportsOnDemandDownload() async {
        let (_, defaults) = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.voiceAccuracy, .parakeetV3)

        settings.voiceLocale = "pl-PL"
        XCTAssertEqual(settings.voiceModelLanguage, "pl")

        // Japanese is not supported by Parakeet TDT v3: voiceModelLanguage becomes nil so Apple Speech handles it.
        settings.voiceLocale = "ja-JP"
        XCTAssertNil(settings.voiceModelLanguage)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyperglide-parakeet-default-\(UUID().uuidString)", isDirectory: true)
        tempDirs.append(root)
        let perf = PerfTrace(file: root.appendingPathComponent("perf.jsonl"), isEnabled: { false })
        let store = VoiceModelStore(root: root, perf: perf, observeMemoryPressure: false)
        XCTAssertEqual(store.selection, .parakeetV3)
        XCTAssertEqual(store.state, .notDownloaded)
        store.prepare()
        XCTAssertEqual(store.state, .notDownloaded)
        store.prepare(allowDownload: true)
        XCTAssertEqual(store.state, .downloading(0))
        store.cancelPreparation()
        await Task.yield()
        XCTAssertFalse(store.state.isBusy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
