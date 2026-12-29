import Darwin
import Foundation
import XCTest
@testable import GlideCore

/// The folder shared with a connection: which one may be chosen, how it is recognized and what is read from it.
final class MCPFolderTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
    private var data: URL { home.appending(path: "Library/Hyperglide", directoryHint: .isDirectory) }
    private var shared: URL { home.appending(path: "obrazy", directoryHint: .isDirectory) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "folder-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        for folder in [data.appending(path: "Notes"), shared.appending(path: "sub")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func choose(_ url: URL) throws -> MCPFolder { try MCPFolder.choose(url, home: home, data: data) }

    private func write(_ name: String, _ data: Data = Data("treść".utf8)) throws { try data.write(to: shared.appending(path: name)) }

    private func problem(_ folder: MCPFolder, _ name: String, limit: Int = 100, isAllowed: () -> Bool = { true }) -> MCPFolder.FileProblem? {
        do {
            _ = try folder.read(name, limit: limit, isAllowed: isAllowed)
            return nil
        } catch { return error as? MCPFolder.FileProblem }
    }

    func testOnlyASeparateFolderCanBeChosen() throws {
        let folder = try choose(shared)
        XCTAssertTrue(folder.isCurrent)
        XCTAssertTrue(folder.path.hasSuffix("/home/obrazy"))
        XCTAssertEqual(try JSONDecoder().decode(MCPFolder.self, from: JSONEncoder().encode(folder)), folder)

        for tooBroad in [URL(filePath: "/"), root!, home, data, data.deletingLastPathComponent(), data.appending(path: "Notes")] {
            XCTAssertThrowsError(try choose(tooBroad), tooBroad.path) { XCTAssertEqual($0 as? MCPFolder.Problem, .tooBroad) }
        }
        try write("plik")
        for unreadable in [shared.appending(path: "plik"), shared.appending(path: "brak"), URL(string: "https://example.com")!] {
            XCTAssertThrowsError(try choose(unreadable)) { XCTAssertEqual($0 as? MCPFolder.Problem, .unreadable) }
        }
        // A link is followed once, now, and the user sees where it led.
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: shared)
        XCTAssertEqual(try choose(link), folder)
        let around = root.appending(path: "link-home")
        try FileManager.default.createSymbolicLink(at: around, withDestinationURL: home)
        XCTAssertThrowsError(try choose(around)) { XCTAssertEqual($0 as? MCPFolder.Problem, .tooBroad) }
    }

    func testReadsExactlyTheNamedRegularFileWithinTheLimit() throws {
        let folder = try choose(shared)
        let bytes = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try write("a.png", bytes)
        try write("sub/ę ż.png", bytes)
        XCTAssertEqual(try folder.read("a.png", limit: bytes.count) { true }, bytes)
        XCTAssertEqual(try folder.read("sub/ę ż.png", limit: bytes.count) { true }, bytes)
        XCTAssertEqual(problem(folder, "a.png", limit: bytes.count - 1), .tooLarge)
        XCTAssertEqual(try Data(contentsOf: shared.appending(path: "a.png")), bytes, "the source stays")
    }

    func testRefusesEverythingButAPlainNameInside() throws {
        let folder = try choose(shared)
        try write("ok.png")
        try Data("tajne".utf8).write(to: home.appending(path: "tajne.png"))
        for name in ["", "/", "/etc/hosts", shared.path + "/ok.png", "../tajne.png", "sub/../ok.png", "./ok.png", "sub//ok.png", "sub/", "..",
                     "ok.png\0", "/\u{301}x", String(repeating: "a", count: 256), String(repeating: "a/", count: 16) + "b"] {
            XCTAssertEqual(problem(folder, name), .invalidName, name.debugDescription)
        }
        XCTAssertEqual(problem(folder, "brak.png"), .notFound)
        XCTAssertEqual(problem(folder, "brak/ok.png"), .notFound)

        try FileManager.default.createSymbolicLink(at: shared.appending(path: "link.png"), withDestinationURL: home.appending(path: "tajne.png"))
        try FileManager.default.createSymbolicLink(at: shared.appending(path: "inside.png"), withDestinationURL: shared.appending(path: "ok.png"))
        try FileManager.default.createSymbolicLink(at: shared.appending(path: "dir"), withDestinationURL: home)
        try FileManager.default.linkItem(at: home.appending(path: "tajne.png"), to: shared.appending(path: "hard.png"))
        XCTAssertEqual(mkfifo(shared.appending(path: "pipe.png").path, 0o600), 0)
        // The last two: a folder instead of a file, a file instead of a folder.
        for name in ["link.png", "inside.png", "dir/tajne.png", "dir/brak.png", "hard.png", "pipe.png", "sub", "ok.png/x"] {
            XCTAssertEqual(problem(folder, name), .refused, name)
        }
        try write("closed.png")
        XCTAssertEqual(chmod(shared.appending(path: "closed.png").path, 0), 0)
        XCTAssertEqual(problem(folder, "closed.png"), .unreadable)
    }

    func testAnotherFolderAtTheSamePathIsNotTheApprovedOne() throws {
        let folder = try choose(shared)
        try write("a.png")
        let moved = home.appending(path: "przeniesiony")
        try FileManager.default.moveItem(at: shared, to: moved)
        XCTAssertFalse(folder.isCurrent)
        XCTAssertEqual(problem(folder, "a.png"), .folderChanged)

        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try write("a.png", Data("podmiana".utf8))
        XCTAssertFalse(folder.isCurrent)
        XCTAssertEqual(problem(folder, "a.png"), .folderChanged)

        // The approved one, but reached through a link: at its path, then above it.
        try FileManager.default.removeItem(at: shared)
        try FileManager.default.createSymbolicLink(at: shared, withDestinationURL: moved)
        XCTAssertEqual(problem(folder, "a.png"), .folderChanged)
        try FileManager.default.removeItem(at: shared)
        try FileManager.default.moveItem(at: moved, to: shared)
        XCTAssertTrue(folder.isCurrent, "back in its place")
        let elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.moveItem(at: home, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: home, withDestinationURL: elsewhere)
        XCTAssertEqual(problem(folder, "a.png"), .folderChanged)
    }

    func testStopsWhenTheConsentGoesOrTheFileChanges() throws {
        let folder = try choose(shared)
        let bytes = Data(repeating: 7, count: 700_000)
        try write("a.png", bytes)
        XCTAssertEqual(problem(folder, "brak.png", isAllowed: { false }), .cancelled, "nothing is said about the file")
        for allowed in 1...4 {
            var asked = 0
            XCTAssertEqual(problem(folder, "a.png", limit: 1_000_000) { asked += 1; return asked <= allowed }, .cancelled)
        }
        // Longer, then of the same length.
        for (offset, text) in [(UInt64(bytes.count), "dopisek"), (0, "zmiana")] {
            var asked = 0
            XCTAssertEqual(problem(folder, "a.png", limit: 1_000_000) {
                asked += 1
                if asked == 3, let file = try? FileHandle(forWritingTo: self.shared.appending(path: "a.png")) {
                    try? file.seek(toOffset: offset)
                    try? file.write(contentsOf: Data(text.utf8))
                    try? file.close()
                }
                return true
            }, .unreadable, text)
        }
        // Another file under the name: neither it nor the one that was opened.
        try write("a.png", bytes)
        var asked = 0
        XCTAssertEqual(problem(folder, "a.png", limit: 1_000_000) {
            asked += 1
            if asked == 3 {
                try? FileManager.default.moveItem(at: self.shared.appending(path: "a.png"), to: self.shared.appending(path: "stary.png"))
                try? self.write("a.png", Data("inny".utf8))
            }
            return true
        }, .unreadable)
        XCTAssertEqual(try folder.read("a.png", limit: 1_000_000) { true }, Data("inny".utf8), "asked again")
    }
}
