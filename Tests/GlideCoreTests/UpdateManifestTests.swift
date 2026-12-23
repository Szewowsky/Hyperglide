import XCTest
@testable import GlideCore

final class UpdateManifestTests: XCTestCase {
    static let good: [String: Any] = [
        "shortVersion": "0.6.0", "build": 31, "displayVersion": "0.6.0 Preview 8",
        "url": "https://github.com/Szewowsky/Hyperglide/releases/download/v0.6.0-preview.8/Hyperglide.dmg",
        "sha256": String(repeating: "a1", count: 32), "size": 7_930_257, "minimumSystemVersion": "14.0",
        "notes": ["pl": ["Aktualizacje w aplikacji", "Szybszy start"], "en": ["Updates in the app", "Faster start"]],
        "releaseURL": "https://github.com/Szewowsky/Hyperglide/releases/tag/v0.6.0-preview.8",
    ]

    /// `good` with some fields replaced; `NSNull` in `changes` removes one.
    static func manifest(_ changes: [String: Any] = [:]) throws -> UpdateManifest {
        let fields = good.merging(changes) { $1 }.filter { !($0.value is NSNull) }
        return try UpdateManifest(data: JSONSerialization.data(withJSONObject: fields))
    }

    // MARK: Versions

    private func version(_ short: String, _ build: Int) throws -> UpdateVersion {
        try XCTUnwrap(UpdateVersion(shortVersion: short, build: build))
    }

    func testTheBuildDecidesBetweenPreviewsAndTheShortVersionComesFirst() throws {
        XCTAssertLessThan(try version("0.6.0", 30), try version("0.6.0", 31))
        XCTAssertLessThan(try version("0.6.0", 9), try version("0.6.0", 10))
        XCTAssertLessThan(try version("0.6.0", 99), try version("0.6.1", 1))
        XCTAssertLessThan(try version("0.9", 1), try version("0.10", 1))
        XCTAssertFalse(try version("0.6.0", 30) < version("0.6.0", 30))
        XCTAssertEqual(try version("0.6", 30), try version("0.6.0", 30))
        XCTAssertEqual(Set([try version("0.6", 30), try version("0.6.0", 30)]).count, 1)
        XCTAssertEqual(try version("0.6.0", 30).description, "0.6.0 (30)")
    }

    func testDamagedVersionsAreNotVersions() {
        for text in ["", ".", "0.6.", "0..6", "v0.6", "0.6 beta", "-1", "+1", "0.6.0.0.0", "1234567890", "٠.٦"] {
            XCTAssertNil(UpdateVersion(shortVersion: text, build: 1), text)
        }
        XCTAssertNil(UpdateVersion(shortVersion: "0.6.0", build: 0))
        XCTAssertNil(UpdateVersion(shortVersion: "0.6.0", build: -3))
        XCTAssertNil(UpdateVersion(shortVersion: "0.6.0", build: "3.1"))
        XCTAssertEqual(UpdateVersion(shortVersion: "0.6.0", build: "31")?.build, 31)
    }

    // MARK: The file

    func testReadsEveryFieldAndIgnoresUnknownOnes() throws {
        let manifest = try Self.manifest(["sha256": String(repeating: "A1", count: 32), "channel": "beta", "extra": ["x": 1]])
        XCTAssertEqual(manifest.version, try version("0.6.0", 31))
        XCTAssertEqual(manifest.displayVersion, "0.6.0 Preview 8")
        XCTAssertEqual(manifest.url.lastPathComponent, "Hyperglide.dmg")
        XCTAssertEqual(manifest.sha256, String(repeating: "a1", count: 32))
        XCTAssertEqual(manifest.size, 7_930_257)
        XCTAssertEqual(manifest.minimumSystemVersion, [14, 0])
        XCTAssertEqual(manifest.notes.pl, ["Aktualizacje w aplikacji", "Szybszy start"])
        XCTAssertEqual(manifest.notes.en, ["Updates in the app", "Faster start"])
        XCTAssertEqual(manifest.releaseURL.lastPathComponent, "v0.6.0-preview.8")
    }

    func testEveryFieldIsRequired() {
        for field in Self.good.keys {
            XCTAssertThrowsError(try Self.manifest([field: NSNull()]), field) {
                XCTAssertEqual($0 as? UpdateManifest.Problem, .field(field))
            }
        }
    }

    func testOddFieldsMakeTheWholeFileInvalid() {
        let odd: [(String, Any)] = [
            ("shortVersion", "0.6.0 beta"), ("shortVersion", 6), ("build", "31"), ("displayVersion", " "),
            ("displayVersion", "a\nb"), ("displayVersion", "\u{202E}8 weiverP"), ("displayVersion", String(repeating: "a", count: 61)),
            ("sha256", ""), ("sha256", String(repeating: "a", count: 63)), ("sha256", String(repeating: "g", count: 64)),
            ("size", 0), ("size", -1), ("size", UpdateSource.packageLimit + 1), ("minimumSystemVersion", "Sonoma"),
            ("notes", ["pl": ["a", "b"], "en": [String]()]), ("notes", ["pl": ["a", "b"], "en": ["a", ""]]), ("notes", "a"),
            ("url", "http://github.com/a.dmg"), ("url", "https://example.org/a.dmg"), ("url", "file:///tmp/a.dmg"), ("url", ""),
            ("url", "https://github.com/someone/else/releases/download/v1/a.dmg"),
            ("url", "https://github.com/Szewowsky/Hyperglide/releases/../../../someone/else/a.dmg"),
            ("url", "https://github.com/Szewowsky/Hyperglide/releases/%2e%2e/%2e%2e/a.dmg"),
            ("url", "https://release-assets.githubusercontent.com/Szewowsky/Hyperglide/releases/a.dmg"),
            ("releaseURL", "http://github.com/a"), ("releaseURL", "https://github.com.example.org/a"),
        ]
        for (field, value) in odd {
            XCTAssertThrowsError(try Self.manifest([field: value]), "\(field): \(value)") {
                XCTAssertEqual($0 as? UpdateManifest.Problem, .field(field), "\(value)")
            }
        }
        XCTAssertThrowsError(try Self.manifest(["build": 0]))
        XCTAssertThrowsError(try Self.manifest(["build": 31.5]))
        XCTAssertThrowsError(try Self.manifest(["notes": ["pl": ["a", "b"]]]))
    }

    func testDamagedFilesAreRefused() throws {
        let whole = try JSONSerialization.data(withJSONObject: Self.good)
        for data in [Data(), Data("404: Not Found".utf8), Data("[]".utf8), Data("null".utf8), whole.dropLast(5)] {
            XCTAssertThrowsError(try UpdateManifest(data: data)) { XCTAssertEqual($0 as? UpdateManifest.Problem, .notJSON) }
        }
    }

    // MARK: Addresses

    func testOnlyHTTPSOnGitHubIsTrusted() throws {
        let trusted = [
            UpdateSource.manifestURL.absoluteString, "https://github.com/a", "HTTPS://GitHub.com/a", "https://github.com:443/a",
            "https://release-assets.githubusercontent.com/a?sig=1", "https://objects.githubusercontent.com/a",
        ]
        for text in trusted { XCTAssertTrue(UpdateSource.isTrusted(try XCTUnwrap(URL(string: text))), text) }
        let refused = [
            "http://github.com/a", "http://raw.githubusercontent.com/a", "https://example.org/github.com", "https://github.com.example.org/",
            "https://evilgithub.com/", "https://evilgithubusercontent.com/", "https://githubusercontent.com.example.org/",
            "https://gist.github.com/", "https://github.com@example.org/", "https://user@github.com/", "https://user:pw@github.com/",
            "https://github.com:8443/", "ftp://github.com/a", "file:///github.com/a", "https:///a", "github.com/a",
        ]
        for text in refused { XCTAssertFalse(URL(string: text).map(UpdateSource.isTrusted) ?? false, text) }
    }

    func testTheManifestAddressIsTheOneInstalledCopiesKnow() {
        XCTAssertEqual(UpdateSource.manifestURL.absoluteString,
                       "https://raw.githubusercontent.com/Szewowsky/Hyperglide/main/updates/preview.json")
    }
}
