import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// When the update window comes, steps aside and returns, and what its buttons do.
@MainActor
final class UpdateCoordinatorTests: XCTestCase {
    override func setUp() async throws { usePolishInterface() }

    private func makeRig() throws -> UpdateRig {
        try UpdateRig(settings: AppSettings(defaults: nil, preferredLanguages: ["pl-PL"]))
    }

    // MARK: Checking

    func testTheSwitchStopsTheDailyCheckButNotCheckNow() async throws {
        let rig = try makeRig()
        XCTAssertTrue(rig.settings.checksForUpdates, "on by default")
        rig.settings.checksForUpdates = false
        rig.coordinator.start()
        await rig.settle()
        await rig.coordinator.tick()
        XCTAssertEqual(rig.environment.log, [], "nothing is asked over the network")
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.environment.log, ["fetch"])

        let second = try makeRig()
        second.coordinator.start()
        await second.settle()
        XCTAssertEqual(second.environment.log, ["fetch"], "at launch")
        await second.coordinator.tick()
        XCTAssertEqual(second.environment.log, ["fetch"], "once a day")
        second.environment.now += Updater.checkInterval
        await second.coordinator.tick()
        XCTAssertEqual(second.environment.log, ["fetch", "fetch"])
    }

    func testTurningTheSwitchOnChecksAtOnce() async throws {
        let rig = try makeRig()
        rig.settings.checksForUpdates = false
        rig.coordinator.start()
        await rig.settle()
        XCTAssertEqual(rig.environment.log, [])
        rig.settings.checksForUpdates = true
        await rig.settle()
        XCTAssertEqual(rig.environment.log, ["fetch"])
    }

    func testTheSwitchIsKept() throws {
        let suite = "app.glide.tests.updates-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryDefaults(suiteName: suite))
        defer { InMemoryDefaults().removePersistentDomain(forName: suite) }
        XCTAssertTrue(AppSettings(defaults: defaults).checksForUpdates)
        AppSettings(defaults: defaults).checksForUpdates = false
        XCTAssertFalse(AppSettings(defaults: defaults).checksForUpdates)
    }

    func testCheckNowAnswersInWords() async throws {
        let rig = try makeRig()
        XCTAssertNil(rig.model.statusText)
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest(build: 30))
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.model.statusText, "Masz najnowszą wersję.")
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest(system: "16.1"))
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.model.statusText, "Jest nowa wersja 0.6.0 Preview 8, ale potrzebuje macOS 16.1 lub nowszego.")
        rig.environment.manifest = .failure(FakeUpdateEnvironment.Offline())
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.model.statusText, "Nie udało się sprawdzić. Sprawdź połączenie z internetem i spróbuj ponownie.")
        XCTAssertFalse(rig.window.isOpen)
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest())
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.model.statusText, "Jest nowa wersja: 0.6.0 Preview 8.")
        XCTAssertTrue(rig.window.isOpen, "asked for, so it doesn't wait for the calm")
        XCTAssertEqual(rig.announced.count, 4, "VoiceOver hears every answer")
    }

    func testCheckNowDoesNotOpenTheWindowOverSomethingUnderWay() async throws {
        let rig = try makeRig()
        rig.busy = .recording
        await rig.coordinator.checkNow()
        XCTAssertEqual(rig.model.statusText, "Jest nowa wersja: 0.6.0 Preview 8.")
        XCTAssertFalse(rig.window.isOpen)
    }

    // MARK: Waiting

    func testTheWindowComesOnlyAfterACalmMoment() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        XCTAssertFalse(rig.window.isOpen)
        rig.wait(5)
        XCTAssertFalse(rig.window.isOpen)
        rig.wait(1)
        XCTAssertTrue(rig.window.isOpen)
        XCTAssertEqual(rig.announced, ["Jest nowa wersja. Hyperglide 0.6.0 Preview 8"])
    }

    /// Decision 5, state by state: the window waits, the menu line doesn't, and the calm starts anew afterwards.
    func testEveryBusyStateHoldsTheWindowBackAndTheMenuLineStays() async throws {
        let states: [UpdateBlocker] = [.setup, .question, .task, .command, .voice, .recording, .presentation, .clip, .settingsEdit]
        for state in states {
            let rig = try makeRig()
            rig.busy = state
            await rig.coordinator.tick()
            rig.wait(120)
            XCTAssertFalse(rig.window.isOpen, state.rawValue)
            XCTAssertEqual(rig.states.last?.menuTitle, "Nowa wersja: 0.6.0 Preview 8…", state.rawValue)
            rig.busy = nil
            rig.wait(3)
            rig.busy = state // Starts again before the calm is over.
            rig.wait(1)
            rig.busy = nil
            rig.wait(5)
            XCTAssertFalse(rig.window.isOpen, state.rawValue)
            rig.wait(1)
            XCTAssertTrue(rig.window.isOpen, state.rawValue)
        }
        // The rest is only about a restart: a draft in the bar doesn't hide the news.
        XCTAssertEqual(Set(UpdateBlocker.allCases).subtracting(states), [.draft, .openEditor, .voiceModelDownload, .savingSettings, .settingsSaveFailed, .skillFile, .skillSheet])
    }

    func testAnOpenWindowStepsAsideAndComesBackByItself() async throws {
        for state in UpdateBlocker.allCases where state.needsScreen {
            let rig = try makeRig()
            await rig.coordinator.tick()
            rig.wait(6)
            XCTAssertTrue(rig.window.isOpen)
            rig.busy = state
            rig.wait(1)
            XCTAssertFalse(rig.window.isOpen, state.rawValue)
            XCTAssertNil(rig.environment.snoozedUntil, "not a \"Later\"")
            rig.busy = nil
            rig.wait(6)
            XCTAssertTrue(rig.window.isOpen, state.rawValue)
        }
    }

    func testAWindowAskedForStaysWhileTheSameThingGoesOn() async throws {
        let rig = try makeRig()
        rig.busy = .task
        await rig.coordinator.tick()
        rig.coordinator.showWindow()
        rig.wait(30)
        XCTAssertTrue(rig.window.isOpen)
        rig.busy = .recording // Something new.
        rig.wait(1)
        XCTAssertFalse(rig.window.isOpen)
        rig.busy = nil
        rig.wait(6)
        XCTAssertTrue(rig.window.isOpen)
    }

    func testAWindowOpenedFromTheMenuReturnsEvenAfterAnEarlierLater() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.updater.later()
        rig.coordinator.showWindow()
        rig.busy = .task
        rig.wait(1)
        XCTAssertFalse(rig.window.isOpen)
        rig.busy = nil
        rig.wait(6)
        XCTAssertTrue(rig.window.isOpen)
    }

    func testLaterLastsUntilTheNextDayAndTheMenuLineStays() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        await rig.press(\.onLater)
        XCTAssertFalse(rig.window.isOpen)
        rig.wait(600)
        await rig.coordinator.tick()
        rig.wait(60)
        XCTAssertFalse(rig.window.isOpen)
        XCTAssertEqual(rig.model.state.menuTitle, "Nowa wersja: 0.6.0 Preview 8…")
        rig.environment.now += 24 * 60 * 60
        await rig.coordinator.tick()
        rig.wait(6)
        XCTAssertTrue(rig.window.isOpen)
    }

    /// With the switch off too: an update found by hand and put off returns.
    func testLaterEndsWithoutAutomaticChecks() async throws {
        let rig = try makeRig()
        rig.settings.checksForUpdates = false
        await rig.coordinator.checkNow()
        rig.coordinator.later()
        rig.environment.now += 24 * 60 * 60
        await rig.coordinator.tick()
        rig.wait(6)
        XCTAssertTrue(rig.window.isOpen)
        XCTAssertEqual(rig.environment.log, ["fetch"])
    }

    func testARecordingFinishedInScreenStudioIsAskedAboutOnceAMinute() async throws {
        let rig = try makeRig()
        rig.busy = .recording
        var asked = 0
        rig.coordinator.refreshRecording = {
            asked += 1
            if asked == 3 { rig.busy = nil }
        }
        await rig.coordinator.tick()
        for _ in 0..<130 {
            rig.wait(1)
            await rig.settle()
        }
        XCTAssertEqual(asked, 4, "and once more when it is quiet")
        XCTAssertTrue(rig.window.isOpen)
    }

    func testARecordingStartedInScreenStudioIsFoundBeforeTheWindowAndBeforeARestart() async throws {
        let rig = try makeRig()
        var records = true
        rig.coordinator.refreshRecording = { rig.busy = records ? .recording : nil }
        await rig.coordinator.tick()
        for _ in 0..<10 { rig.wait(1); await rig.settle() }
        XCTAssertFalse(rig.window.isOpen)
        records = false
        for _ in 0..<70 { rig.wait(1); await rig.settle() }
        XCTAssertTrue(rig.window.isOpen)
        await rig.press(\.onDownload)
        rig.environment.log = []
        records = true
        await rig.press(\.onRestart)
        XCTAssertEqual(rig.environment.log, [])
        XCTAssertEqual(rig.model.waitingFor, .recording)
    }

    func testTheWindowWaitsForTheAnswerOfScreenStudio() async throws {
        let rig = try makeRig()
        var answer: CheckedContinuation<Void, Never>?
        rig.coordinator.refreshRecording = { await withCheckedContinuation { answer = $0 } }
        await rig.coordinator.tick()
        for _ in 0..<10 { rig.wait(1); await rig.settle() }
        XCTAssertFalse(rig.window.isOpen)
        answer?.resume()
        await rig.settle()
        rig.wait(1)
        XCTAssertTrue(rig.window.isOpen)
    }

    // MARK: Buttons

    func testDownloadShowsProgressAndEndsReady() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        var lines: [String?] = []
        rig.environment.duringDownload = { progress in
            progress(0.42)
            lines.append(rig.model.state.menuTitle)
            progress(1)
            lines.append(rig.model.state.menuTitle)
        }
        await rig.press(\.onDownload)
        XCTAssertEqual(lines, ["Pobieram aktualizację: 42%", "Sprawdzam pobrany plik…"])
        XCTAssertEqual(rig.model.state.menuTitle, "Aktualizacja gotowa: uruchom ponownie…")
        XCTAssertTrue(rig.window.isOpen)
        XCTAssertEqual(rig.announced.last, "Nowa wersja jest gotowa")
        XCTAssertFalse(rig.environment.log.contains("stage"), "nothing installs without a click")
    }

    func testCancelGoesBackToAvailableAndClosesTheWindow() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        rig.environment.duringDownload = { _ in try? await Task.sleep(for: .seconds(30)) }
        await rig.press(\.onDownload)
        XCTAssertEqual(rig.model.state.menuTitle, "Pobieram aktualizację: 0%")
        await rig.press(\.onCancel)
        XCTAssertEqual(rig.model.state.menuTitle, "Nowa wersja: 0.6.0 Preview 8…")
        XCTAssertFalse(rig.window.isOpen)
        rig.wait(60)
        XCTAssertFalse(rig.window.isOpen)
    }

    func testADoubleClickDoesNotPressTheButtonThatTookItsPlace() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        await rig.press(\.onDownload)
        XCTAssertEqual(rig.model.state.menuTitle, "Aktualizacja gotowa: uruchom ponownie…")
        rig.clock += 0.2
        rig.model.onRestart()
        await rig.settle()
        XCTAssertFalse(rig.environment.log.contains("stage"))
        await rig.press(\.onRestart)
        XCTAssertTrue(rig.environment.log.contains("replace"))
    }

    func testAFailureStaysInTheWindowAndTheBrowserButtonClosesIt() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        rig.environment.downloadError = FakeUpdateEnvironment.Offline()
        await rig.press(\.onDownload)
        XCTAssertEqual(rig.model.state.menuTitle, "Aktualizacja się nie udała…")
        XCTAssertTrue(rig.window.isOpen)
        rig.environment.downloadError = nil
        XCTAssertEqual(rig.announced.last, "Aktualizacja się nie udała. Nie udało się pobrać nowej wersji. Sprawdź połączenie z internetem.")
        await rig.press(\.onDownload) // Try again.
        XCTAssertEqual(rig.model.state.menuTitle, "Aktualizacja gotowa: uruchom ponownie…")
        rig.environment.blocker = .notWritable
        await rig.press(\.onRestart)
        guard case .failed(_, .cannotReplace(.notWritable)) = rig.model.state else { return XCTFail("\(rig.model.state)") }
        await rig.press(\.onBrowser)
        XCTAssertEqual(rig.environment.log.last, "open https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg")
        XCTAssertFalse(rig.window.isOpen)
    }

    // MARK: Restart

    func testRestartInstallsWhenItIsQuiet() async throws {
        let rig = try makeRig()
        await rig.makeReady()
        await rig.press(\.onRestart)
        XCTAssertEqual(rig.environment.log, ["stage", "replace"])
    }

    /// Every state, on the click: nothing happens to the app, and the window says what it waits for.
    func testEveryBusyStateStopsTheRestartAndSaysWhy() async throws {
        for state in UpdateBlocker.allCases {
            let rig = try makeRig()
            await rig.makeReady()
            rig.busy = state
            await rig.press(\.onRestart)
            XCTAssertEqual(rig.environment.log, [], state.rawValue)
            XCTAssertEqual(rig.model.waitingFor, state)
            XCTAssertEqual(rig.announced.last, state.message)
            XCTAssertFalse(state.message.hasPrefix("update."), "no text for \(state.rawValue)")
            rig.wait(20)
            XCTAssertTrue(rig.window.isOpen, "the answer stays readable: \(state.rawValue)")
            rig.busy = nil
            rig.wait(20)
            XCTAssertNil(rig.model.waitingFor)
            XCTAssertEqual(rig.announced.last, "Możesz już uruchomić ponownie.")
            XCTAssertEqual(rig.environment.log, [], "it never restarts by itself: \(state.rawValue)")
            await rig.press(\.onRestart)
            XCTAssertEqual(rig.environment.log, ["stage", "replace"], state.rawValue)
        }
    }

    /// Every state, between the click and the swap: the prepared copy goes, the old app stays.
    func testEveryBusyStateThatStartsAfterTheClickStopsTheSwap() async throws {
        for state in UpdateBlocker.allCases {
            let rig = try makeRig()
            await rig.makeReady()
            rig.environment.duringStage = {
                rig.busy = state
                rig.wait(3) // The window looks around meanwhile and must not step aside.
            }
            await rig.press(\.onRestart)
            XCTAssertEqual(rig.environment.log, ["stage", "discard staged"], state.rawValue)
            XCTAssertEqual(rig.model.waitingFor, state)
            XCTAssertEqual(rig.model.state.menuTitle, "Aktualizacja gotowa: uruchom ponownie…")
            XCTAssertTrue(rig.window.isOpen, state.rawValue)
        }
    }

    func testTheReasonFollowsWhatIsGoingOnNow() async throws {
        let rig = try makeRig()
        await rig.makeReady()
        rig.busy = .draft
        await rig.press(\.onRestart)
        rig.busy = .openEditor
        rig.wait(1)
        XCTAssertEqual(rig.model.waitingFor, .openEditor)
    }

    /// Known before the click, also when the window is opened from the menu in the middle of something.
    func testTheReasonShowsBeforeAnyClick() async throws {
        let rig = try makeRig()
        await rig.makeReady()
        XCTAssertNil(rig.model.waitingFor)
        rig.coordinator.later()
        rig.busy = .task
        rig.coordinator.showWindow()
        XCTAssertEqual(rig.model.waitingFor, .task)
        XCTAssertNil(rig.model.primaryAction)
        let spoken = rig.announced.count
        rig.busy = nil
        rig.wait(1)
        XCTAssertNil(rig.model.waitingFor)
        XCTAssertEqual(rig.announced.count, spoken, "nobody asked for the restart yet")
        rig.busy = .draft
        rig.wait(1)
        XCTAssertEqual(rig.model.waitingFor, .draft)
    }

    func testARecordingFinishedMeanwhileFreesTheRestart() async throws {
        let rig = try makeRig()
        await rig.makeReady()
        rig.coordinator.later()
        rig.busy = .recording
        rig.coordinator.refreshRecording = { rig.busy = nil }
        rig.coordinator.showWindow()
        XCTAssertEqual(rig.model.waitingFor, .recording)
        rig.wait(1)
        await rig.settle()
        rig.wait(1)
        XCTAssertNil(rig.model.waitingFor)
        await rig.press(\.onRestart)
        XCTAssertEqual(rig.environment.log, ["stage", "replace"])
    }

    func testVoiceOverHearsEveryStepButNoPercents() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        rig.environment.duringDownload = { progress in for value in [0.1, 0.5, 0.9, 1] { progress(value) } }
        await rig.press(\.onDownload)
        await rig.press(\.onRestart)
        XCTAssertEqual(Array(rig.announced.dropFirst()),
                       ["Pobieram nową wersję", "Sprawdzam pobrany plik", "Nowa wersja jest gotowa", "Instaluję nową wersję"])
    }

    func testNothingClosesTheWindowWhileInstalling() async throws {
        let rig = try makeRig()
        await rig.makeReady()
        var stayed = false
        rig.environment.duringStage = {
            rig.coordinator.later()
            stayed = rig.window.isOpen
        }
        await rig.press(\.onRestart)
        XCTAssertTrue(stayed)
        XCTAssertNil(rig.environment.snoozedUntil)
    }

    func testAWithdrawnUpdateTakesItsWindowAndLineAway() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.wait(6)
        rig.environment.manifest = .success(try FakeUpdateEnvironment.manifest(build: 30))
        await rig.coordinator.checkNow()
        XCTAssertFalse(rig.window.isOpen)
        XCTAssertNil(rig.states.last?.menuTitle)
    }

    func testAVersionWithdrawnDuringTheDownloadClosesTheWindow() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.coordinator.showWindow()
        rig.environment.duringDownload = { _ in
            rig.environment.manifest = .success(try! FakeUpdateEnvironment.manifest(build: 30))
            _ = await rig.updater.checkNow()
        }
        await rig.press(\.onDownload)
        XCTAssertEqual(rig.updater.state, .none)
        XCTAssertFalse(rig.window.isOpen)
        XCTAssertNil(rig.states.last?.menuTitle)
    }

    func testARefusedPackageLeadsNowhereAlsoAfterAnotherCheck() async throws {
        let rig = try makeRig()
        await rig.coordinator.tick()
        rig.coordinator.showWindow()
        XCTAssertTrue(rig.model.showsBrowser)
        rig.environment.verifyError = PackageRejection.signature("")
        await rig.press(\.onDownload)
        XCTAssertFalse(rig.model.showsBrowser)
        await rig.coordinator.checkNow()
        guard case .available = rig.model.state else { return XCTFail("\(rig.model.state)") }
        XCTAssertFalse(rig.model.showsBrowser)
        rig.environment.verifyError = nil
        await rig.press(\.onDownload)
        guard case .ready = rig.model.state else { return XCTFail("\(rig.model.state)") }
        XCTAssertTrue(rig.model.showsBrowser)
    }

    func testTheWindowSaysWhenTheConversationEnds() async throws {
        let rig = try makeRig()
        rig.coordinator.hasConversation = { true }
        await rig.makeReady()
        XCTAssertTrue(rig.model.endsConversation)
    }
}
