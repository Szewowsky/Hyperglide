import CryptoKit
import XCTest
@testable import GlideCore

/// `scripts/update_manifest.py` on a small made-up image, read back by the parser in the app.
final class UpdateManifestScriptTests: XCTestCase {
    private static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("scripts/update_manifest.py")

    private var folder = URL(fileURLWithPath: "/")
    private var output: URL { folder.appendingPathComponent("updates/preview.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, text: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func image(build: String, short: String = "0.6.0", bundleID: String = "app.hyperglide.mac") throws -> URL {
        let root = folder.appendingPathComponent("root-\(UUID().uuidString)")
        let contents = root.appendingPathComponent("Hyperglide.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": short, "CFBundleVersion": build,
                     "LSMinimumSystemVersion": "14.0"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let dmg = folder.appendingPathComponent("Hyperglide-\(build)-\(UUID().uuidString).dmg")
        let made = try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-hfs", "-default-volume-name", "Test", "-o", dmg.path, root.path])
        XCTAssertEqual(made.status, 0, made.text)
        return dmg
    }

    private func write(_ dmg: URL, url: String = "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg",
                       pl: [String] = ["Zażółć „gęślą”", "Drugi"], en: [String] = ["First", "Second", "Third"],
                       checkSignature: Bool = false) throws -> (status: Int32, text: String) {
        try run("/usr/bin/env", ["python3", Self.script.path, dmg.path, "--name", "0.6.0 Preview 8", "--url", url,
                                 "--release-url", "https://github.com/Szewowsky/Hyperglide/releases/tag/v1", "--output", output.path]
            + pl.flatMap { ["--pl", $0] } + en.flatMap { ["--en", $0] } + (checkSignature ? [] : ["--skip-signature-check"]))
    }

    func testTheAppReadsWhatTheScriptWrites() throws {
        let dmg = try image(build: "31")
        let result = try write(dmg)
        XCTAssertEqual(result.status, 0, result.text)
        let manifest = try UpdateManifest(data: Data(contentsOf: output)), bytes = try Data(contentsOf: dmg)
        XCTAssertEqual(manifest.version, UpdateVersion(shortVersion: "0.6.0", build: 31))
        XCTAssertEqual(manifest.displayVersion, "0.6.0 Preview 8")
        XCTAssertEqual(manifest.size, Int64(bytes.count))
        XCTAssertEqual(manifest.sha256, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(manifest.minimumSystemVersion, [14, 0])
        XCTAssertEqual(manifest.notes.pl, ["Zażółć „gęślą”", "Drugi"])
        XCTAssertEqual(manifest.notes.en, ["First", "Second", "Third"])
        XCTAssertEqual(manifest.url.absoluteString, "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg")
    }

    func testTheBuildHasToGrow() throws {
        XCTAssertEqual(try write(image(build: "31")).status, 0)
        let first = try Data(contentsOf: output)
        for (build, short) in [("31", "0.6.0"), ("30", "0.6.0"), ("30", "0.7.0"), ("32", "0.5.9")] {
            let result = try write(image(build: build, short: short))
            XCTAssertEqual(result.status, 1, "\(short) (\(build)): \(result.text)")
            XCTAssertEqual(try Data(contentsOf: output), first)
        }
        XCTAssertEqual(try write(image(build: "32")).status, 0)
        XCTAssertEqual(try UpdateManifest(data: Data(contentsOf: output)).version.build, 32)
    }

    func testRefusesWhatInstalledCopiesWouldRefuse() throws {
        let dmg = try image(build: "31")
        XCTAssertEqual(try write(dmg, checkSignature: true).status, 1, "not signed with Developer ID")
        XCTAssertEqual(try write(image(build: "31", bundleID: "app.other")).status, 1)
        XCTAssertEqual(try write(image(build: "3.1")).status, 1)
        for url in ["http://github.com/a.dmg", "https://example.org/a.dmg", "https://github.com@example.org/a.dmg",
                    "https://github.com/someone/else/releases/download/v1/a.dmg", "https://github.com/Szewowsky/Hyperglide/releases/%2e%2e/a.dmg"] {
            XCTAssertEqual(try write(dmg, url: url).status, 1, url)
        }
        XCTAssertEqual(try write(dmg, pl: ["Jeden"]).status, 1)
        XCTAssertEqual(try write(dmg, en: ["1", "2", "3", "4"]).status, 1)
        XCTAssertEqual(try write(dmg, en: ["One\ntwo", "b"]).status, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
}
