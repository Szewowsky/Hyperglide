import GlideCore
import XCTest
@testable import Glide

final class PackageVerifierTests: XCTestCase {
    private var fixture: UpdateFixture!

    override func setUpWithError() throws { fixture = try UpdateFixture() }
    override func tearDown() { fixture.remove() }

    private func verify(_ package: URL, _ manifest: UpdateManifest, _ expectation: PackageExpectation) throws {
        try PackageVerifier.withVerifiedApp(in: package, manifest: manifest, expectation: expectation, mounts: fixture.files.mounts) { _ in }
    }

    private func rejection(_ package: URL, build: Int = 31, _ expectation: PackageExpectation? = nil) throws -> PackageRejection? {
        do {
            try verify(package, fixture.manifest(for: package, build: build), expectation ?? fixture.expectation(announced: build))
            return nil
        } catch let rejection as PackageRejection {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.files.mounts.path), [], "still mounted")
            return rejection
        }
    }

    func testAGoodPackagePassesAndIsUnmounted() throws {
        let package = try fixture.makeImage(build: 31, likeARelease: true)
        var seen: URL?
        try PackageVerifier.withVerifiedApp(in: package, manifest: fixture.manifest(for: package, build: 31),
                                            expectation: fixture.expectation(), mounts: fixture.files.mounts) { app in
            seen = app
            XCTAssertEqual(UpdateFixture.intactBuild(app), 31)
            XCTAssertThrowsError(try Data().write(to: app.appendingPathComponent("x")), "mounted read-only")
            // An app started from the image can't be replaced in place.
            XCTAssertEqual(InstallLocation.blocker(for: app, bundleID: UpdateFixture.bundleID, installed: try UpdateFixture.version(31),
                                                   freeSpace: 0), .readOnlyVolume)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(seen).path))
    }

    func testAChangedByteOrSizeIsFoundBeforeMounting() throws {
        let package = try fixture.makeImage(build: 31), manifest = try fixture.manifest(for: package, build: 31)
        var bytes = try Data(contentsOf: package)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: package)
        // No folder to mount in: it isn't reached.
        let nowhere = fixture.folder.appendingPathComponent("missing")
        XCTAssertThrowsError(try PackageVerifier.withVerifiedApp(in: package, manifest: manifest, expectation: fixture.expectation(),
                                                                 mounts: nowhere) { _ in }) {
            XCTAssertEqual($0 as? PackageRejection, .checksum)
        }
        try bytes.dropLast().write(to: package)
        XCTAssertThrowsError(try verify(package, manifest, fixture.expectation())) {
            XCTAssertEqual($0 as? PackageRejection, .size(Int64(bytes.count - 1)))
        }
    }

    func testAFileChangedAfterSigningBreaksTheSeal() throws {
        for path in ["Contents/Resources/note.txt", "Contents/MacOS/Glide", "Contents/Resources/added.txt"] {
            let package = try fixture.makeImage(build: 31) { app in
                let file = app.appendingPathComponent(path)
                var bytes = (try? Data(contentsOf: file)) ?? Data()
                if bytes.count > 1000 { bytes[600] ^= 1 } else { bytes.append(1) }
                try bytes.write(to: file)
            }
            guard case .signature = try rejection(package) else { return XCTFail("\(path) was accepted") }
        }
    }

    func testAnUnsignedAppIsRefused() throws {
        let package = try fixture.makeImage(build: 31) { try SystemTool.run("/usr/bin/codesign", ["--remove-signature", $0.path]) }
        guard case .signature = try rejection(package) else { return XCTFail("accepted") }
    }

    func testTheRealDeveloperIDRuleRefusesAnotherSignature() throws {
        let package = try fixture.makeImage(build: 31)
        let real = try XCTUnwrap(PackageSigner.developerID(bundleID: UpdateFixture.bundleID, teamID: "ABCDE12345"))
        XCTAssertEqual(try rejection(package, fixture.expectation(signer: real)), .team(nil))
        // Even if the team were the same, the certificates decide.
        let sameTeam = PackageSigner(bundleID: UpdateFixture.bundleID, teamID: nil, requirement: real.requirement, mustBeNotarized: false)
        guard case .signature = try rejection(package, fixture.expectation(signer: sameTeam)) else { return XCTFail("accepted") }
        let onlyNotarized = PackageSigner(bundleID: UpdateFixture.bundleID, teamID: nil, requirement: UpdateFixture.signer.requirement,
                                          mustBeNotarized: true)
        XCTAssertEqual(try rejection(package, fixture.expectation(signer: onlyNotarized)), .notarization)
    }

    func testTheTestsThemselvesAreNotAReleaseBuild() {
        XCTAssertNil(PackageSigner.running())
    }

    func testAnotherBundleIDIsRefused() throws {
        XCTAssertEqual(try rejection(fixture.makeImage(build: 31, bundleID: "app.other")), .bundleID("app.other"))
    }

    func testAnOlderBuildIsRefusedWhateverTheManifestSays() throws {
        let package = try fixture.makeImage(build: 29)
        XCTAssertEqual(try rejection(package, build: 31), .version(try UpdateFixture.version(29)))
        XCTAssertEqual(try rejection(package, build: 29), .notNewer(try UpdateFixture.version(29)))
    }

    func testAnIntelOnlyAppIsRefused() throws {
        XCTAssertEqual(try rejection(fixture.makeImage(build: 31, architecture: "x86_64")), .architecture)
    }

    func testTheImageHasToHoldExactlyOneRealApp() throws {
        func image(_ fill: (URL) throws -> Void) throws -> URL {
            let root = fixture.folder.appendingPathComponent("root-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try fill(root)
            return try fixture.makeImage(of: root)
        }
        let none = try image { try Data("x".utf8).write(to: $0.appendingPathComponent("a.txt")) }
        XCTAssertEqual(try rejection(none), .image("0 apps"))
        let two = try image {
            let app = try fixture.makeApp(in: $0, build: 31)
            try FileManager.default.copyItem(at: app, to: $0.appendingPathComponent("Other.app"))
        }
        XCTAssertEqual(try rejection(two), .image("2 apps"))
        let link = try image {
            try FileManager.default.createSymbolicLink(at: $0.appendingPathComponent("Hyperglide.app"),
                                                       withDestinationURL: fixture.applications)
        }
        XCTAssertEqual(try rejection(link), .image("app is not a folder"))
        let noImage = fixture.files.newPackage(build: 1)
        try Data("not a disk image".utf8).write(to: noImage)
        guard case .image = try rejection(noImage) else { return XCTFail("accepted") }
    }
}
