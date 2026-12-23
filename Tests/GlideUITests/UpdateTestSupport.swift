import Foundation
import GlideCore
import XCTest
@testable import Glide

/// Small made-up apps and disk images in a temporary folder. They are signed ad hoc, which needs no certificate and
/// no Keychain, so the tests inject `UpdateFixture.signer` in place of the Developer ID rule.
final class UpdateFixture {
    static let bundleID = "app.hyperglide.tests.update"
    /// What an ad-hoc signature can prove: the identifier.
    static let signer = PackageSigner(bundleID: bundleID, teamID: nil, requirement: "identifier \"\(bundleID)\"", mustBeNotarized: false)

    let folder: URL
    /// Stands for /Applications.
    let applications: URL
    let files: UpdateFiles

    init() throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("update-tests-\(UUID().uuidString)", isDirectory: true)
        applications = folder.appendingPathComponent("Applications", isDirectory: true)
        let temporary = folder.appendingPathComponent("tmp", isDirectory: true)
        for folder in [applications, temporary] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        files = UpdateFiles(in: temporary)
        try files.prepare()
    }

    func remove() {
        chmod(applications.path, 0o755)
        files.cleanUp()
        try? FileManager.default.removeItem(at: folder)
    }

    static func version(_ build: Int, _ short: String = "0.6.0") throws -> UpdateVersion {
        try XCTUnwrap(UpdateVersion(shortVersion: short, build: build))
    }

    /// Builds an app in `parent` and signs it ad hoc.
    @discardableResult
    func makeApp(in parent: URL, build: Int, bundleID: String = bundleID, architecture: String = "arm64") throws -> URL {
        let app = parent.appendingPathComponent("Hyperglide.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        for name in ["MacOS", "Resources"] {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let plist = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": "0.6.0", "CFBundleVersion": String(build),
                     "CFBundleExecutable": "Glide", "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": "14.0"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data("build \(build)".utf8).write(to: contents.appendingPathComponent("Resources/note.txt"))
        let source = folder.appendingPathComponent("main.c")
        try Data("int main(void) { return 0; }\n".utf8).write(to: source)
        try SystemTool.run("/usr/bin/xcrun", ["clang", "-arch", architecture, "-mmacosx-version-min=14.0", source.path,
                                              "-o", contents.appendingPathComponent("MacOS/Glide").path])
        try SystemTool.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    /// A disk image with one app, changed after signing by `tamper`.
    func makeImage(build: Int, bundleID: String = bundleID, architecture: String = "arm64", likeARelease: Bool = false,
                   tamper: (URL) throws -> Void = { _ in }) throws -> URL {
        let root = folder.appendingPathComponent("image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try tamper(makeApp(in: root, build: build, bundleID: bundleID, architecture: architecture))
        return try makeImage(of: root, likeARelease: likeARelease)
    }

    /// - Parameter likeARelease: the compressed format of `scripts/release_dmg.sh`. It takes seconds, the plain one no time.
    func makeImage(of root: URL, likeARelease: Bool = false) throws -> URL {
        let dmg = files.newPackage(build: 1)
        try SystemTool.run("/usr/bin/hdiutil", likeARelease
            ? ["create", "-quiet", "-volname", "Test", "-srcfolder", root.path, "-fs", "HFS+", "-format", "UDZO", dmg.path]
            : ["makehybrid", "-quiet", "-hfs", "-default-volume-name", "Test", "-o", dmg.path, root.path])
        return dmg
    }

    func manifest(for package: URL, build: Int, sha256: String? = nil, size: Int? = nil,
                  url: String = "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg") throws -> UpdateManifest {
        try UpdateManifest(data: Self.json(build: build, sha256: sha256 ?? PackageVerifier.sha256(of: package),
                                           size: size ?? Data(contentsOf: package).count, url: url))
    }

    static func json(build: Int, sha256: String = String(repeating: "0", count: 64), size: Int = 10,
                     url: String = "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "shortVersion": "0.6.0", "build": build, "displayVersion": "0.6.0 Preview", "url": url, "sha256": sha256,
            "size": size, "minimumSystemVersion": "14.0", "notes": ["pl": ["a", "b"], "en": ["a", "b"]],
            "releaseURL": "https://github.com/Szewowsky/Hyperglide/releases/tag/v1",
        ] as [String: Any])
    }

    func expectation(announced: Int = 31, installed: Int = 30, signer: PackageSigner = signer) throws -> PackageExpectation {
        PackageExpectation(signer: signer, announced: try Self.version(announced), installed: try Self.version(installed),
                           system: [15, 0, 0])
    }

    /// The build of the app at `app`, nil unless its signature is whole.
    static func intactBuild(_ app: URL) -> Int? {
        // Not --strict: it also refuses the Finder attributes that `makehybrid` adds to every file.
        guard (try? SystemTool.run("/usr/bin/codesign", ["--verify", app.path])) != nil,
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return UpdateVersion(infoPlist: plist)?.build
    }

    /// Everything in the folder that stands for /Applications.
    var installedItems: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: applications.path)) ?? []).sorted()
    }

    /// Nothing mounted and no package left.
    var leftovers: [String] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: files.folder.path)) ?? []
        return items.filter { $0 != "mounts" } + ((try? FileManager.default.contentsOfDirectory(atPath: files.mounts.path)) ?? [])
    }
}

/// Answers the updater's requests in the process. It takes every request, so none can reach the network.
final class UpdateStubProtocol: URLProtocol {
    enum Reply {
        case response(status: Int = 200, headers: [String: String] = [:], chunks: [Data])
        case redirect(String)
        /// Sends the chunks and then nothing more.
        case stall([Data])
        case offline
    }

    private static let lock = NSLock()
    private static var replies: [String: Reply] = [:]
    private static var seen: [URLRequest] = []

    static var requests: [URLRequest] { lock.withLock { seen } }

    static func answer(_ replies: [String: Reply]) {
        lock.withLock { (self.replies, seen) = (replies, []) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.seen.append(request)
            return request.url.flatMap { Self.replies[$0.absoluteString] } ?? .offline
        }
        guard let url = request.url, let client else { return }
        func send(_ status: Int, _ headers: [String: String], _ chunks: [Data]) {
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client.urlProtocol(self, didLoad: chunk) }
        }
        switch reply {
        case let .response(status, headers, chunks):
            send(status, headers, chunks)
            client.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            guard let next = URL(string: target), let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                                                                 headerFields: ["Location": target]) else { return }
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: response)
        case let .stall(chunks):
            send(200, [:], chunks)
        case .offline:
            client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
}
