import GlideCore
import XCTest
@testable import Glide

final class UpdateTransferTests: XCTestCase {
    private let options = UpdateTransfer.Options(userAgent: "Hyperglide/0.6.0 (30)", timeouts: (5, 10), protocolClasses: [UpdateStubProtocol.self])
    private let feed = UpdateSource.manifestURL.absoluteString
    private let address = "https://github.com/Szewowsky/Hyperglide/releases/download/v1/a.dmg"
    private var file = URL(fileURLWithPath: "/")

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-\(UUID().uuidString).dmg")
    }

    override func tearDown() {
        unlink(file.path)
        UpdateStubProtocol.answer([:])
    }

    private func error(_ body: () async throws -> Void) async -> Error? {
        do { try await body(); return nil } catch { return error }
    }

    private func download(size: Int) async throws {
        let manifest = try UpdateManifest(data: UpdateFixture.json(build: 31, size: size))
        try await UpdateTransfer.package(manifest, to: file, options: options) { _ in }
    }

    private func assertRefused(_ expected: UpdateTransferError, size: Int = 10, line: UInt = #line) async {
        let error = await error { try await download(size: size) }
        XCTAssertEqual(error as? UpdateTransferError, expected, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), line: line)
    }

    func testReadsTheManifestAndSaysNothingButTheVersion() async throws {
        UpdateStubProtocol.answer([feed: .response(chunks: [try UpdateFixture.json(build: 31)])])
        let manifest = try await UpdateTransfer.manifest(options: options)
        XCTAssertEqual(manifest.version.build, 31)
        let requests = UpdateStubProtocol.requests
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [feed])
        let headers = requests.first?.allHTTPHeaderFields ?? [:]
        XCTAssertEqual(headers["User-Agent"], "Hyperglide/0.6.0 (30)")
        // Accept-Language is fixed so that URLSession doesn't add the person's own languages.
        XCTAssertEqual(headers["Accept-Language"], "en")
        XCTAssertTrue(Set(headers.keys).isSubset(of: ["User-Agent", "Accept-Language", "Accept", "Accept-Encoding"]), "\(headers.keys)")
    }

    func testRefusesALargeDamagedOrMissingManifest() async throws {
        let half = Data(repeating: 32, count: Int(UpdateSource.manifestLimit) / 2 + 1)
        UpdateStubProtocol.answer([feed: .response(chunks: [half, half])])
        var error = await error { _ = try await UpdateTransfer.manifest(options: options) }
        XCTAssertEqual(error as? UpdateTransferError, .tooLarge)
        UpdateStubProtocol.answer([feed: .response(chunks: [Data("{".utf8)])])
        error = await self.error { _ = try await UpdateTransfer.manifest(options: options) }
        XCTAssertEqual(error as? UpdateManifest.Problem, .notJSON)
        UpdateStubProtocol.answer([feed: .response(status: 404, chunks: [try UpdateFixture.json(build: 31)])])
        error = await self.error { _ = try await UpdateTransfer.manifest(options: options) }
        XCTAssertEqual(error as? UpdateTransferError, .status(404))
        UpdateStubProtocol.answer([:])
        error = await self.error { _ = try await UpdateTransfer.manifest(options: options) }
        XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
    }

    func testFollowsGitHubsOwnRedirectWithTheSameHeaders() async throws {
        let target = "https://release-assets.githubusercontent.com/x?sig=1"
        UpdateStubProtocol.answer([address: .redirect(target), target: .response(chunks: [Data("01234".utf8), Data("56789".utf8)])])
        try await download(size: 10)
        XCTAssertEqual(try Data(contentsOf: file), Data("0123456789".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(UpdateStubProtocol.requests.map { $0.value(forHTTPHeaderField: "User-Agent") },
                       ["Hyperglide/0.6.0 (30)", "Hyperglide/0.6.0 (30)"])
    }

    func testARedirectElsewhereIsRefusedBeforeItIsAsked() async throws {
        let hop = "https://release-assets.githubusercontent.com/x"
        for target in ["https://example.org/a.dmg", "http://github.com/a.dmg", "https://github.com.example.org/a.dmg"] {
            for replies in [[address: UpdateStubProtocol.Reply.redirect(target)], [address: .redirect(hop), hop: .redirect(target)]] {
                UpdateStubProtocol.answer(replies.merging([target: .response(chunks: [Data("0123456789".utf8)])]) { $1 })
                await assertRefused(.untrustedAddress)
                XCTAssertFalse(UpdateStubProtocol.requests.contains { $0.url?.absoluteString == target }, target)
            }
        }
    }

    func testAnUntrustedAddressIsNeverAsked() async throws {
        UpdateStubProtocol.answer([:])
        for text in ["http://github.com/a", "https://example.org/a"] {
            let url = try XCTUnwrap(URL(string: text))
            let error = await error { try await UpdateTransfer.get(url, limit: 10, options: options) { _ in } }
            XCTAssertEqual(error as? UpdateTransferError, .untrustedAddress)
        }
        XCTAssertEqual(UpdateStubProtocol.requests.count, 0)
    }

    func testTheLimitCountsTheBytesThatArrive() async throws {
        let chunks = [Data(repeating: 1, count: 6), Data(repeating: 1, count: 5)]
        UpdateStubProtocol.answer([address: .response(chunks: chunks)])
        await assertOversized()
        // The server says it is small.
        UpdateStubProtocol.answer([address: .response(headers: ["Content-Length": "5"], chunks: chunks)])
        await assertOversized()
        // It admits it is large: refused before a byte is read.
        UpdateStubProtocol.answer([address: .response(headers: ["Content-Length": "11"], chunks: [])])
        await assertOversized()
    }

    /// Refused as a package, so the browser isn't offered for it.
    private func assertOversized(line: UInt = #line) async {
        let error = await error { try await download(size: 10) }
        guard case PackageRejection.size? = error else { return XCTFail("\(String(describing: error))", line: line) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), line: line)
    }

    func testAnErrorPageIsNotAPackage() async throws {
        UpdateStubProtocol.answer([address: .response(status: 503, chunks: [Data("0123456789".utf8)])])
        await assertRefused(.status(503))
    }

    func testCancelStopsAStalledDownloadAndRemovesTheFile() async throws {
        UpdateStubProtocol.answer([address: .stall([Data(repeating: 1, count: 1000)])])
        // URLSession holds back the first 512 bytes of an answer without a type.
        let manifest = try UpdateManifest(data: UpdateFixture.json(build: 31, size: 2000))
        let arrived = expectation(description: "first bytes")
        let task = Task { [file, options] in
            try await UpdateTransfer.package(manifest, to: file, options: options) { _ in arrived.fulfill() }
        }
        await fulfillment(of: [arrived], timeout: 10)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        task.cancel()
        let error = await error { try await task.value }
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCancelBeforeTheStartDoesNotHang() async throws {
        UpdateStubProtocol.answer([address: .stall([])])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await download(size: 10)
        }
        let error = await error { try await task.value }
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
    }

    func testAnExistingFileIsNeverOverwritten() async throws {
        try Data("mine".utf8).write(to: file)
        UpdateStubProtocol.answer([address: .response(chunks: [Data("0123456789".utf8)])])
        let error = await error { try await download(size: 10) }
        XCTAssertEqual((error as? POSIXError)?.code, .EEXIST)
        XCTAssertEqual(try Data(contentsOf: file), Data("mine".utf8))
    }
}
