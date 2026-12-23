import XCTest
@testable import GlideCore

@MainActor
final class UpdaterTests: XCTestCase {
    private struct Offline: Error {}

    @MainActor
    private final class FakeEnvironment: UpdateEnvironment {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var snoozedUntil: Date?
        var manifest: Result<UpdateManifest, Error> = .failure(Offline())
        var blocker: InstallBlocker?
        var downloadError: Error?
        var verifyError: Error?
        var stageError: Error?
        var replaceError: Error?
        var duringFetch: () async -> Void = {}
        var duringDownload: (@MainActor (Double) -> Void) async -> Void = { _ in }
        var duringVerify: () async -> Void = {}
        var duringStage: () async -> Void = {}
        var log: [String] = []
        private var files = 0

        func fetchManifest() async throws -> UpdateManifest {
            log.append("fetch")
            await duringFetch()
            return try manifest.get()
        }

        func installBlocker(for manifest: UpdateManifest) -> InstallBlocker? { blocker }

        func download(_ manifest: UpdateManifest, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> URL {
            files += 1
            let file = URL(fileURLWithPath: "/nowhere/\(files).dmg")
            log.append("download \(manifest.version.build)")
            await duringDownload(progress)
            if let downloadError { throw downloadError }
            return file
        }

        func verify(_ package: URL, _ manifest: UpdateManifest) async throws {
            log.append("verify \(package.lastPathComponent)")
            await duringVerify()
            if let verifyError { throw verifyError }
        }

        func stage(_ package: URL, _ manifest: UpdateManifest) async throws -> URL {
            log.append("stage \(package.lastPathComponent)")
            await duringStage()
            if let stageError { throw stageError }
            return URL(fileURLWithPath: "/nowhere/staged.app")
        }

        func replaceAndRelaunch(with staged: URL) throws {
            log.append("replace")
            if let replaceError { throw replaceError }
        }

        func discard(package: URL) { log.append("discard \(package.lastPathComponent)") }
        func discard(staged: URL) { log.append("discard staged") }
        func openInBrowser(_ url: URL) { log.append("open \(url.absoluteString)") }
    }

    private let environment = FakeEnvironment()
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3600)!
        return calendar
    }

    private func manifest(build: Int = 31, _ changes: [String: Any] = [:]) throws -> UpdateManifest {
        try UpdateManifestTests.manifest(changes.merging(["build": build]) { $1 })
    }

    private func makeUpdater() throws -> Updater {
        let current = try XCTUnwrap(UpdateVersion(shortVersion: "0.6.0", build: 30))
        return Updater(environment: environment, current: current, system: [15, 2, 0], calendar: calendar)
    }

    private func readyUpdater() async throws -> Updater {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        await updater.download()
        XCTAssertEqual(updater.state, .ready(try manifest()))
        environment.log = []
        return updater
    }

    // MARK: Checking

    func testOnlyANewerVersionIsOffered() async throws {
        let updater = try makeUpdater()
        for build in [29, 30] {
            environment.manifest = .success(try manifest(build: build))
            let result = await updater.checkNow()
            XCTAssertEqual(result, .upToDate)
            XCTAssertEqual(updater.state, .none)
            XCTAssertFalse(updater.shouldPrompt)
        }
        environment.manifest = .success(try manifest(build: 1, ["shortVersion": "0.5.9"]))
        let older = await updater.checkNow()
        XCTAssertEqual(older, .upToDate)
        environment.manifest = .success(try manifest())
        let newer = await updater.checkNow()
        XCTAssertEqual(newer, .available(try manifest()))
        XCTAssertEqual(updater.state, .available(try manifest()))
        XCTAssertTrue(updater.shouldPrompt)
        // Checking alone never downloads.
        XCTAssertFalse(environment.log.contains { $0.hasPrefix("download") })
    }

    func testAFailedCheckSaysSoAndKeepsWhatIsKnown() async throws {
        let updater = try makeUpdater()
        let first = await updater.checkNow()
        XCTAssertEqual(first, .failed)
        XCTAssertEqual(updater.state, .none)
        environment.manifest = .success(try manifest())
        _ = await updater.checkNow()
        environment.manifest = .failure(UpdateManifest.Problem.notJSON)
        let second = await updater.checkNow()
        XCTAssertEqual(second, .failed)
        XCTAssertEqual(updater.state, .available(try manifest()))
    }

    func testAVersionForANewerMacOSIsNotOffered() async throws {
        let needed = try manifest(["minimumSystemVersion": "16.0"])
        environment.manifest = .success(needed)
        let updater = try makeUpdater()
        let result = await updater.checkNow()
        XCTAssertEqual(result, .needsNewerSystem(needed))
        XCTAssertEqual(updater.state, .none)
    }

    func testChecksOnceADayButTriesAgainAfterAFailure() async throws {
        let updater = try makeUpdater()
        await updater.checkIfDue()
        await updater.checkIfDue()
        XCTAssertEqual(environment.log.count, 2)
        environment.manifest = .success(try manifest(build: 30))
        await updater.checkIfDue()
        environment.now += 23 * 3600
        await updater.checkIfDue()
        XCTAssertEqual(environment.log.count, 3)
        environment.now += 3600
        await updater.checkIfDue()
        XCTAssertEqual(environment.log.count, 4)
        // A clock set back must not stop the checks.
        environment.now -= 10 * 24 * 3600
        await updater.checkIfDue()
        XCTAssertEqual(environment.log.count, 5)
    }

    func testSimultaneousChecksShareOneRequest() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        var second: Task<UpdateCheckResult, Never>?
        environment.duringFetch = {
            second = Task { await updater.checkNow() }
            await Task.yield()
        }
        let first = await updater.checkNow()
        let joined = await second?.value
        XCTAssertEqual(first, .available(try manifest()))
        XCTAssertEqual(joined, first)
        XCTAssertEqual(environment.log, ["fetch"])
    }

    // MARK: Later

    func testLaterHidesTheWindowUntilTheNextDayAndKeepsTheState() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        await updater.checkIfDue()
        XCTAssertTrue(updater.shouldPrompt)
        updater.later()
        XCTAssertFalse(updater.shouldPrompt)
        XCTAssertEqual(updater.state, .available(try manifest()))
        let midnight = try XCTUnwrap(environment.snoozedUntil)
        XCTAssertEqual(calendar.startOfDay(for: midnight), midnight)
        environment.now = midnight - 1
        XCTAssertFalse(updater.shouldPrompt)
        // A daily check that finds the same version leaves "Later" alone, also after a restart of the app.
        await updater.checkIfDue()
        let restarted = try makeUpdater()
        await restarted.checkIfDue()
        XCTAssertFalse(updater.shouldPrompt)
        XCTAssertFalse(restarted.shouldPrompt)
        environment.now = midnight
        XCTAssertTrue(updater.shouldPrompt)
    }

    func testCheckingByHandEndsLaterAndAClockSetBackDoesNotKeepIt() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        updater.later()
        _ = await updater.checkNow()
        XCTAssertTrue(updater.shouldPrompt)
        updater.later()
        environment.now -= 5 * 24 * 3600
        XCTAssertTrue(updater.shouldPrompt)
    }

    // MARK: Downloading

    func testDownloadsWithProgressInWholePercentsAndVerifies() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        await updater.download()
        XCTAssertEqual(environment.log, [])
        _ = await updater.checkNow()
        var shown: [Double] = []
        updater.onChange = { if case let .downloading(_, progress) = updater.state { shown.append(progress) } }
        environment.duringDownload = { progress in
            for value in [0.001, 0.101, 0.109, 0.05, 0.5, 7] { progress(value) }
            // A second click and another check change nothing while it runs.
            await updater.download()
            let result = await updater.checkNow()
            XCTAssertEqual(result, .available(try! self.manifest()))
        }
        await updater.download()
        XCTAssertEqual(shown, [0, 0.101, 0.5, 1])
        XCTAssertEqual(updater.state, .ready(try manifest()))
        XCTAssertEqual(environment.log, ["fetch", "download 31", "fetch", "verify 1.dmg"])
    }

    func testFailuresLeadToTheBrowserAndAllowAnotherTry() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        updater.later()

        environment.downloadError = Offline()
        await updater.download()
        XCTAssertEqual(updater.state, .failed(try manifest(), .download))
        XCTAssertTrue(updater.shouldPrompt, "the person clicked, so they see how it ended")
        XCTAssertTrue(updater.offersBrowser)
        updater.openInBrowser()
        XCTAssertEqual(environment.log.last, "open \(try manifest().url.absoluteString)")
        XCTAssertFalse(updater.shouldPrompt)
        updater.openReleasePage()
        XCTAssertEqual(environment.log.last, "open \(try manifest().releaseURL.absoluteString)")

        environment.downloadError = nil
        environment.verifyError = PackageRejection.checksum
        environment.log = []
        await updater.download()
        XCTAssertEqual(updater.state, .failed(try manifest(), .package(.checksum)))
        XCTAssertEqual(environment.log, ["download 31", "verify 2.dmg", "discard 2.dmg"])

        XCTAssertFalse(updater.offersBrowser)
        updater.openInBrowser()
        XCTAssertEqual(environment.log.last, "discard 2.dmg", "a refused package isn't offered another way")
        _ = await updater.checkNow()
        XCTAssertEqual(updater.state, .available(try manifest()))
        XCTAssertFalse(updater.offersBrowser, "nor after another check")
        environment.manifest = .success(try manifest(["sha256": String(repeating: "b", count: 64)]))
        _ = await updater.checkNow()
        XCTAssertTrue(updater.offersBrowser, "a corrected package")
        environment.manifest = .success(try manifest())
        _ = await updater.checkNow()
        XCTAssertFalse(updater.offersBrowser)

        environment.verifyError = nil
        environment.downloadError = Offline()
        await updater.download()
        XCTAssertFalse(updater.offersBrowser, "no word yet that the package is good")

        environment.downloadError = nil
        await updater.download()
        XCTAssertEqual(updater.state, .ready(try manifest()))
        XCTAssertTrue(updater.offersBrowser)
    }

    func testAVersionWithdrawnOrReplacedDuringADownloadIsNotKept() async throws {
        for (build, after) in [(30, UpdateState.none), (32, .available(try manifest(build: 32)))] {
            for ending in ["ready", "failed", "cancelled"] {
                environment.manifest = .success(try manifest())
                environment.downloadError = ending == "failed" ? Offline() : nil
                let updater = try makeUpdater()
                _ = await updater.checkNow()
                environment.duringDownload = { _ in
                    self.environment.manifest = .success(try! self.manifest(build: build))
                    _ = await updater.checkNow()
                    if ending == "cancelled" { updater.cancelDownload() }
                }
                var changes: [UpdateState] = []
                updater.onChange = { changes.append(updater.state) }
                await updater.download()
                XCTAssertEqual(updater.state, after, "\(build) \(ending)")
                XCTAssertFalse(changes.contains(.ready(try manifest())), "\(build) \(ending)")
                if ending == "ready" { XCTAssertEqual(environment.log.last?.hasPrefix("discard"), true) }
            }
        }
    }

    func testAVersionWithdrawnWhileInstallingIsNotInstalled() async throws {
        for staysIdle in [true, false] {
            let updater = try await readyUpdater()
            var isIdle = true
            environment.duringStage = {
                isIdle = staysIdle
                self.environment.manifest = .success(try! self.manifest(build: 30))
                _ = await updater.checkNow()
            }
            let result = await updater.install { isIdle }
            XCTAssertEqual(result, .notReady)
            XCTAssertEqual(updater.state, .none)
            XCTAssertFalse(environment.log.contains("replace"))
            XCTAssertTrue(environment.log.contains("discard staged"))
            environment.duringStage = {}
        }
    }

    func testLaterClickedDuringACheckByHandStays() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        environment.duringFetch = { updater.later() }
        for _ in 0..<2 { // the second time to the same day as the first
            _ = await updater.checkNow()
            XCTAssertFalse(updater.shouldPrompt)
        }
    }

    func testNothingIsDownloadedWhereTheAppCannotBeReplaced() async throws {
        environment.manifest = .success(try manifest())
        environment.blocker = .translocated
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        await updater.download()
        XCTAssertEqual(updater.state, .failed(try manifest(), .cannotReplace(.translocated)))
        XCTAssertEqual(environment.log, ["fetch"])
    }

    func testCancelReturnsToAvailableAndIgnoresWhatStillArrives() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        environment.duringDownload = { progress in
            updater.cancelDownload()
            progress(0.9)
            XCTAssertTrue(Task.isCancelled)
        }
        await updater.download()
        XCTAssertEqual(updater.state, .available(try manifest()))
        XCTAssertFalse(updater.shouldPrompt)
        XCTAssertEqual(environment.log, ["fetch", "download 31", "discard 1.dmg"])
    }

    func testCancelWhileVerifyingThenDownloadingAgain() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        var again: Task<Void, Never>?
        environment.duringVerify = {
            self.environment.duringVerify = {}
            updater.cancelDownload()
            again = Task { await updater.download() }
            await Task.yield()
        }
        await updater.download()
        await again?.value
        XCTAssertEqual(updater.state, .ready(try manifest()))
        XCTAssertTrue(environment.log.contains("discard 1.dmg"))
        XCTAssertFalse(environment.log.contains("discard 2.dmg"))
    }

    func testANewerOrWithdrawnVersionReplacesTheReadyPackage() async throws {
        let updater = try await readyUpdater()
        _ = await updater.checkNow()
        XCTAssertEqual(updater.state, .ready(try manifest()), "the same version keeps its package")
        environment.manifest = .success(try manifest(build: 32))
        _ = await updater.checkNow()
        XCTAssertEqual(updater.state, .available(try manifest(build: 32)))
        XCTAssertEqual(environment.log, ["fetch", "fetch", "discard 1.dmg"])
        environment.manifest = .success(try manifest(build: 30))
        _ = await updater.checkNow()
        XCTAssertEqual(updater.state, .none)
    }

    // MARK: Installing

    func testInstallsOnlyAReadyPackage() async throws {
        environment.manifest = .success(try manifest())
        let updater = try makeUpdater()
        _ = await updater.checkNow()
        let result = await updater.install { true }
        XCTAssertEqual(result, .notReady)
        XCTAssertEqual(environment.log, ["fetch"])
    }

    func testInstallStagesReplacesAndRestarts() async throws {
        let updater = try await readyUpdater()
        environment.duringStage = {
            XCTAssertEqual(updater.state, .installing(try! self.manifest()))
            let second = await updater.install { true }
            XCTAssertEqual(second, .notReady)
            self.environment.manifest = .success(try! self.manifest(build: 32))
            _ = await updater.checkNow()
        }
        let result = await updater.install { true }
        XCTAssertEqual(result, .restarting)
        XCTAssertEqual(environment.log, ["stage 1.dmg", "fetch", "replace"])
    }

    func testInstallWaitsForWorkInProgressAlsoWorkThatStartsWhileCopying() async throws {
        let updater = try await readyUpdater()
        let busy = await updater.install { false }
        XCTAssertEqual(busy, .busy)
        XCTAssertEqual(environment.log, [])
        var idle = true
        environment.duringStage = { idle = false }
        let later = await updater.install { idle }
        XCTAssertEqual(later, .busy)
        XCTAssertEqual(environment.log, ["stage 1.dmg", "discard staged"])
        XCTAssertEqual(updater.state, .ready(try manifest()))
    }

    func testInstallFailuresAreShownEvenAfterLater() async throws {
        for (error, failure) in [(PackageRejection.checksum as Error, UpdateFailure.package(.checksum)),
                                 (InstallBlocker.anotherCopyRunning, .cannotReplace(.anotherCopyRunning)), (Offline(), .install)] {
            for duringStage in [true, false] {
                environment.stageError = duringStage ? error : nil
                environment.replaceError = duringStage ? nil : error
                let updater = try await readyUpdater()
                updater.later()
                let result = await updater.install { true }
                XCTAssertEqual(result, .failed)
                XCTAssertEqual(updater.state, .failed(try manifest(), failure))
                XCTAssertTrue(updater.shouldPrompt)
                XCTAssertTrue(environment.log.last?.hasPrefix("discard ") == true, "\(environment.log)")
            }
        }
    }

    func testABlockerFoundOnRestartStopsBeforeCopying() async throws {
        let updater = try await readyUpdater()
        environment.blocker = .notWritable
        let result = await updater.install { true }
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(updater.state, .failed(try manifest(), .cannotReplace(.notWritable)))
        XCTAssertEqual(environment.log, ["discard 1.dmg"])
    }
}
