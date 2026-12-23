import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

/// The whole way from the manifest to the replaced app: the real `Updater`, transfer, verifier and installer. Only the
/// server, the signature rule, the relaunch and quitting are stand-ins.
@MainActor
final class UpdateInstallTests: XCTestCase {
    private struct Broken: Error {}
    private let address = "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg"
    private var fixture: UpdateFixture!
    private var app = URL(fileURLWithPath: "/")
    private var suite = ""
    private var relaunched: [URL] = []
    private var quits = 0
    private var opened: [URL] = []
    private var anotherCopy = false

    override func setUpWithError() throws {
        fixture = try UpdateFixture()
        app = try fixture.makeApp(in: fixture.applications, build: 30)
        suite = "app.glide.tests.update-\(UUID().uuidString)"
    }

    override func tearDown() {
        fixture.remove()
        InMemoryDefaults().removePersistentDomain(forName: suite)
        UpdateStubProtocol.answer([:])
    }

    private func makeUpdater(signer: PackageSigner? = UpdateFixture.signer, installer: AppInstaller = AppInstaller(),
                             relaunch: @escaping () throws -> Void = {}) throws -> Updater {
        let installed = try UpdateFixture.version(30)
        let environment = SystemUpdateEnvironment(.init(
            app: app, installed: installed, signer: signer, system: [15, 0, 0], files: fixture.files,
            defaults: try XCTUnwrap(InMemoryDefaults(suiteName: suite)), protocolClasses: [UpdateStubProtocol.self], installer: installer,
            isAnotherCopyRunning: { [unowned self] in anotherCopy },
            relaunch: { [unowned self] in relaunched.append($0); try relaunch() },
            quit: { [unowned self] in quits += 1 },
            open: { [unowned self] in opened.append($0) }))
        return Updater(environment: environment, current: installed, system: [15, 0, 0])
    }

    /// Serves `package`, announced as `build`, and returns once the update is offered.
    private func offer(_ package: URL, build: Int = 31, to updater: Updater) async throws {
        let bytes = try Data(contentsOf: package), middle = bytes.count / 2
        let json = try UpdateFixture.json(build: build, sha256: PackageVerifier.sha256(of: package), size: bytes.count, url: address)
        UpdateStubProtocol.answer([
            UpdateSource.manifestURL.absoluteString: .response(chunks: [json]),
            address: .redirect("https://release-assets.githubusercontent.com/a"),
            "https://release-assets.githubusercontent.com/a": .response(chunks: [bytes.prefix(middle), bytes.suffix(from: middle)]),
        ])
        guard case .available = await updater.checkNow() else { return XCTFail("not offered") }
    }

    private func assertOldAppUntouched(line: UInt = #line) {
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30, line: line)
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"], line: line)
        XCTAssertEqual(quits, 0, line: line)
    }

    private func assertFailed(_ updater: Updater, _ failure: UpdateFailure, line: UInt = #line) {
        guard case .failed(_, failure) = updater.state else { return XCTFail("\(updater.state)", line: line) }
        XCTAssertEqual(fixture.leftovers, [], line: line)
        assertOldAppUntouched(line: line)
    }

    func testFromTheManifestToTheReplacedApp() async throws {
        let package = try fixture.makeImage(build: 31), updater = try makeUpdater()
        try await offer(package, to: updater)
        unlink(package.path)
        await updater.download()
        guard case .ready = updater.state else { return XCTFail("\(updater.state)") }
        assertOldAppUntouched()
        let result = await updater.install { true }
        XCTAssertEqual(result, .restarting)
        XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
        XCTAssertEqual(relaunched, [app])
        XCTAssertEqual(quits, 1)

        // The new version's first start. The old app goes only after a while.
        let next = SystemUpdateEnvironment(.init(app: app, installed: try UpdateFixture.version(31), signer: UpdateFixture.signer,
                                                 system: [15, 0, 0], files: fixture.files, isAnotherCopyRunning: { false },
                                                 keepsOldApp: .milliseconds(300)))
        next.cleanUp()
        await next.finishCleanUp()
        XCTAssertEqual(fixture.installedItems.count, 2)
        await next.finishSweep()
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.files.folder.path))
        XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
    }

    func testRefusedPackagesLeaveTheOldApp() async throws {
        let older = try fixture.makeImage(build: 29), other = try fixture.makeImage(build: 31, bundleID: "app.other")
        for (package, rejection) in [(older, PackageRejection.version(try UpdateFixture.version(29))), (other, .bundleID("app.other"))] {
            let updater = try makeUpdater()
            try await offer(package, to: updater)
            for file in [older, other] where file == package { unlink(file.path) }
            await updater.download()
            guard case .failed(_, .package(rejection)) = updater.state else { return XCTFail("\(updater.state)") }
            assertOldAppUntouched()
        }
        let package = try fixture.makeImage(build: 31)
        let updater = try makeUpdater(signer: .developerID(bundleID: UpdateFixture.bundleID, teamID: "ABCDE12345"))
        try await offer(package, to: updater)
        unlink(package.path)
        await updater.download()
        assertFailed(updater, .package(.team(nil)))
        updater.openInBrowser()
        XCTAssertEqual(opened, [], "a refused package isn't offered in the browser")
    }

    func testFailuresWhileInstallingLeaveTheOldApp() async throws {
        let package = try fixture.makeImage(build: 31), bytes = try Data(contentsOf: package)
        let noSwap = AppInstaller(exchange: { _, _ in throw Broken() })
        for updater in [try makeUpdater(installer: noSwap), try makeUpdater(relaunch: { throw Broken() })] {
            try bytes.write(to: package)
            try await offer(package, to: updater)
            unlink(package.path)
            await updater.download()
            let result = await updater.install { true }
            XCTAssertEqual(result, .failed)
            assertFailed(updater, .install)
        }
    }

    func testAPlaceThatCannotBeChangedLeadsToTheBrowserWithoutADownload() async throws {
        let package = try fixture.makeImage(build: 31)
        let unsigned = try makeUpdater(signer: nil)
        try await offer(package, to: unsigned)
        unlink(package.path)
        await unsigned.download()
        assertFailed(unsigned, .cannotReplace(.notReleaseBuild))

        let updater = try makeUpdater()
        _ = await updater.checkNow()
        anotherCopy = true
        await updater.download()
        assertFailed(updater, .cannotReplace(.anotherCopyRunning))
        anotherCopy = false
        chmod(fixture.applications.path, 0o555)
        await updater.download()
        assertFailed(updater, .cannotReplace(.notWritable))
        XCTAssertFalse(UpdateStubProtocol.requests.contains { $0.url?.absoluteString == address })
        chmod(fixture.applications.path, 0o755)

        // The same is asked again before restarting.
        await updater.download()
        guard case .ready = updater.state else { return XCTFail("\(updater.state)") }
        anotherCopy = true
        _ = await updater.install { true }
        assertFailed(updater, .cannotReplace(.anotherCopyRunning))
    }

    func testCancelRemovesTheDownload() async throws {
        let package = try fixture.makeImage(build: 31), updater = try makeUpdater()
        try await offer(package, to: updater)
        let bytes = try Data(contentsOf: package), start = bytes.prefix(bytes.count / 2)
        unlink(package.path)
        UpdateStubProtocol.answer([address: .stall([start])])
        updater.onChange = { [unowned updater] in
            if case let .downloading(_, progress) = updater.state, progress > 0 { updater.cancelDownload() }
        }
        let download = Task { await updater.download() }
        try await eventually { if case .available = updater.state { !updater.shouldPrompt } else { false } }
        await download.value
        guard case .available = updater.state else { return XCTFail("\(updater.state)") }
        XCTAssertEqual(fixture.leftovers, [])
        assertOldAppUntouched()
    }

    func testLaterOutlivesTheApp() async throws {
        let package = try fixture.makeImage(build: 31), updater = try makeUpdater()
        try await offer(package, to: updater)
        updater.later()
        let restarted = try makeUpdater()
        await restarted.checkIfDue()
        guard case .available = restarted.state else { return XCTFail("\(restarted.state)") }
        XCTAssertFalse(restarted.shouldPrompt)
    }
}
