import GlideCore
import XCTest
@testable import Glide

final class AppInstallerTests: XCTestCase {
    private struct Broken: Error {}
    private var fixture: UpdateFixture!

    override func setUpWithError() throws { fixture = try UpdateFixture() }
    override func tearDown() { fixture.remove() }

    private func stage(_ package: URL, nextTo app: URL, build: Int = 31) throws -> URL {
        try AppInstaller.stage(package: package, manifest: fixture.manifest(for: package, build: build),
                               expectation: fixture.expectation(announced: build), mounts: fixture.files.mounts, nextTo: app)
    }

    private func blocker(_ app: URL, build: Int = 30, freeSpace: Int64 = 0) throws -> InstallBlocker? {
        InstallLocation.blocker(for: app, bundleID: UpdateFixture.bundleID, installed: try UpdateFixture.version(build), freeSpace: freeSpace)
    }

    // MARK: Place

    func testSaysWhyAnAppCannotBeReplaced() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30)
        XCTAssertNil(try blocker(app))
        XCTAssertEqual(try blocker(app, freeSpace: .max), .notEnoughSpace)
        XCTAssertEqual(try blocker(app, build: 29), .changedOnDisk)
        XCTAssertEqual(InstallLocation.blocker(for: app, bundleID: "app.other", installed: try UpdateFixture.version(30), freeSpace: 0),
                       .changedOnDisk)
        XCTAssertEqual(try blocker(URL(fileURLWithPath: "/private/var/folders/x/T/AppTranslocation/1/d/Hyperglide.app")), .translocated)
        XCTAssertEqual(try blocker(fixture.applications), .notAnApp)
        XCTAssertEqual(try blocker(fixture.applications.appendingPathComponent("Missing.app")), .notAnApp)
        let link = fixture.applications.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        XCTAssertEqual(try blocker(link), .notAnApp)
        chmod(app.path, 0o555)
        XCTAssertEqual(try blocker(app), .notWritable)
        chmod(app.path, 0o755)
        chmod(fixture.applications.path, 0o555)
        XCTAssertEqual(try blocker(app), .notWritable)
    }

    // MARK: Replacing

    func testReplacesTheAppAndSweepsTheOldOne() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30)
        let staged = try stage(fixture.makeImage(build: 31), nextTo: app)
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
        let folder = staged.deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)

        var relaunched = 0
        try AppInstaller().replace(app, with: staged, check: { XCTAssertEqual($0, app) }) {
            relaunched += 1
            XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
        }
        XCTAssertEqual(relaunched, 1)
        XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
        XCTAssertEqual(UpdateFixture.intactBuild(staged), 30, "the old app waits for the new one to start")
        AppInstaller.sweep(AppInstaller.leftovers(nextTo: app))
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])
    }

    func testAFailedSwapOrRelaunchLeavesTheOldApp() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30), package = try fixture.makeImage(build: 31)
        let noSwap = AppInstaller(exchange: { _, _ in throw Broken() })
        XCTAssertThrowsError(try noSwap.replace(app, with: stage(package, nextTo: app), check: { _ in }) { XCTFail("relaunched") })
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])

        XCTAssertThrowsError(try AppInstaller().replace(app, with: stage(package, nextTo: app), check: { _ in }) {
            XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
            throw Broken()
        }) { XCTAssertTrue($0 is Broken) }
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])
    }

    /// Another process changes the checked copy before the swap: it never starts, and the old app is back.
    func testACopyChangedAfterItsCheckIsNotStarted() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30), package = try fixture.makeImage(build: 31)
        let staged = try stage(package, nextTo: app), rule = try fixture.expectation(announced: 31)
        try Data("changed".utf8).write(to: staged.appendingPathComponent("Contents/Resources/note.txt"))
        XCTAssertThrowsError(try AppInstaller().replace(app, with: staged, check: { try PackageVerifier.check($0, rule) }) { XCTFail("relaunched") }) {
            guard case PackageRejection.signature = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])
    }

    func testABadPackageOrPlaceLeavesNothingBehind() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30)
        // Changed between the first check and "Restart now".
        let package = try fixture.makeImage(build: 31), manifest = try fixture.manifest(for: package, build: 31)
        var bytes = try Data(contentsOf: package)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: package)
        XCTAssertThrowsError(try AppInstaller.stage(package: package, manifest: manifest, expectation: fixture.expectation(),
                                                    mounts: fixture.files.mounts, nextTo: app)) {
            XCTAssertEqual($0 as? PackageRejection, .checksum)
        }
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])

        let good = try fixture.makeImage(build: 31)
        chmod(fixture.applications.path, 0o555)
        XCTAssertThrowsError(try stage(good, nextTo: app)) { XCTAssertEqual(($0 as? POSIXError)?.code, .EACCES) }
        XCTAssertEqual(fixture.installedItems, ["Hyperglide.app"])
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
    }

    // MARK: Cleaning up

    func testSweepsOnlyFoldersWithExactlyItsOwnName() throws {
        let app = try fixture.makeApp(in: fixture.applications, build: 30), id = UUID().uuidString
        let ours = ".Hyperglide-update-\(id)"
        let others = [".Hyperglide-update-", ".Hyperglide-update-old", "Hyperglide-update-\(id)", ".Hyperglide-update-\(id)-x", ".Other-\(id)"]
        for name in [ours] + others {
            try FileManager.default.createDirectory(at: fixture.applications.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        // A file and a link with the right name aren't staging folders.
        let file = ".Hyperglide-update-\(UUID().uuidString)", link = ".Hyperglide-update-\(UUID().uuidString)"
        try Data("x".utf8).write(to: fixture.applications.appendingPathComponent(file))
        try FileManager.default.createSymbolicLink(at: fixture.applications.appendingPathComponent(link), withDestinationURL: fixture.folder)
        // The right name with something else in it isn't one either.
        let foreign = ".Hyperglide-update-\(UUID().uuidString)"
        let inside = fixture.applications.appendingPathComponent(foreign)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: inside.appendingPathComponent("notes.txt"))
        AppInstaller.sweep(AppInstaller.leftovers(nextTo: app))
        XCTAssertEqual(fixture.installedItems, (["Hyperglide.app", file, link, foreign] + others).sorted())

        // Discarding something that isn't staged does nothing.
        AppInstaller.discard(staged: app)
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
    }

    func testCleaningUpUnmountsAndRemovesOnlyTheUpdateFolder() throws {
        let package = try fixture.makeImage(build: 31), files = fixture.files
        let image = try DiskImage.attach(package, under: files.mounts)
        let neighbour = files.folder.deletingLastPathComponent().appendingPathComponent("neighbour.txt")
        try Data("x".utf8).write(to: neighbour)
        files.discard(neighbour)
        files.cleanUp()
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.mountPoint.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbour.path))
    }

    func testTheUpdateFolderIsClosedToOthersAndNeverALink() throws {
        let files = fixture.files
        chmod(files.folder.path, 0o777)
        try files.prepare()
        for folder in [files.folder, files.mounts] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        }
        files.cleanUp()
        try FileManager.default.createSymbolicLink(at: files.folder, withDestinationURL: fixture.applications)
        XCTAssertThrowsError(try files.prepare())
        let app = try fixture.makeApp(in: fixture.applications, build: 30)
        files.cleanUp()
        XCTAssertEqual(UpdateFixture.intactBuild(app), 30)
        try FileManager.default.removeItem(at: files.folder)
    }

    func testCleaningUpDoesNotFollowALinkInPlaceOfTheMounts() throws {
        let files = fixture.files, others = fixture.folder.appendingPathComponent("others")
        try FileManager.default.createDirectory(at: others, withIntermediateDirectories: true)
        let image = try DiskImage.attach(fixture.makeImage(build: 31), under: others)
        defer { image.detach() }
        try FileManager.default.removeItem(at: files.mounts)
        try FileManager.default.createSymbolicLink(at: files.mounts, withDestinationURL: others)
        files.cleanUp()
        XCTAssertNoThrow(try image.singleApp(), "still attached")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.folder.path))
    }

    // MARK: Relaunch

    /// The real shell script with a stand-in for `/usr/bin/open` that writes down what it was asked to open.
    func testTheShellWaitsForTheAppToQuitAndTakesThePathLiterally() async throws {
        let marker = fixture.folder.appendingPathComponent("injected"), opened = fixture.folder.appendingPathComponent("opened.txt")
        let opener = fixture.folder.appendingPathComponent("open.sh")
        try Data("#!/bin/sh\nprintf '%s|' \"$@\" > '\(opened.path)'\n".utf8).write(to: opener)
        chmod(opener.path, 0o755)
        let app = fixture.applications.appendingPathComponent("It's \"$(touch \(marker.lastPathComponent))\"; `id` & Co.app")

        let running = Process()
        running.executableURL = URL(fileURLWithPath: "/bin/sleep")
        running.arguments = ["60"]
        try running.run()
        defer { running.terminate() }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.currentDirectoryURL = fixture.folder
        shell.arguments = AppRelauncher.arguments(waitingFor: running.processIdentifier, app: app, opener: opener.path)
        try shell.run()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(shell.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: opened.path))
        running.terminate()
        try await eventually { !shell.isRunning }
        XCTAssertFalse(shell.isRunning)
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "-n|\(app.path)|")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}
