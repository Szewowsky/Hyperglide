import AppKit
import GlideTestSupport
import ImageIO
import os
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Glide
@testable import GlideCore

/// Images from agents with the app's own archive: what is accepted, what is kept and what comes back. Everything is drawn
/// here and stays in a test folder; the Trash is a folder too.
@MainActor
final class ShelfImageTests: XCTestCase {
    private var root: URL!
    private var notes: URL { root.appendingPathComponent("notes", isDirectory: true) }

    override func setUp() async throws {
        usePolishInterface()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("hg21-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("trash"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        AppearanceStore.shared.set(AppearanceStyle())
        AppLocalization.shared.resetToSystem()
        AccessibleTexts.enable(false)
        try FileManager.default.removeItem(at: root)
    }

    private func archive(limits: NoteArchive.AgentLimits = .default,
                         space: @escaping @Sendable (URL) -> Int64? = { NoteArchive.volumeAvailableBytes(for: $0) },
                         writeFile: @escaping @Sendable (Data, URL) throws -> Void = { try NoteArchive.writePrivateFile($0, to: $1) }) -> NoteArchive {
        let trash = root.appendingPathComponent("trash")
        return NoteArchive(root: notes, agentLimits: limits, availableSpace: space, writeFile: writeFile) { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
        }
    }

    // MARK: Drawn images

    private nonisolated static func image(_ width: Int, _ height: Int, noise: Bool = false, seed: UInt64 = 1, alpha: Bool = false) throws -> CGImage {
        let info = alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: info.rawValue))
        if noise, let data = context.data {
            var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
            let words = data.bindMemory(to: UInt64.self, capacity: width * height / 2)
            for index in 0..<(width * height / 2) {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                words[index] = state
            }
        } else if !alpha {
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private nonisolated static func encoded(_ image: CGImage, _ type: UTType, _ properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The same picture in a file of exactly this size: comments are part of the format.
    private static func padded(_ jpeg: Data, to size: Int) -> Data {
        var result = Data(jpeg.prefix(2))
        var left = size - jpeg.count
        while left > 0 {
            var part = min(left, 65_537)
            if left - part > 0, left - part < 4 { part -= 4 }
            result.append(contentsOf: [0xFF, 0xFE, UInt8((part - 2) >> 8), UInt8((part - 2) & 0xFF)])
            result.append(Data(repeating: 0x20, count: part - 4))
            left -= part
        }
        return result + jpeg.dropFirst(2)
    }

    private func size(_ data: Data) throws -> CGSize {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        return CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
    }

    // MARK: What is an image

    func testLimitsAtTheirEdgesAndThePreview() throws {
        let jpeg = try Self.encoded(Self.image(300, 200), .jpeg)
        let largest = Self.padded(jpeg, to: MCPShelfLimits.maxImageBytes)
        XCTAssertEqual(largest.count, 10 * 1024 * 1024)
        let checked = try ShelfImage.check(largest)
        XCTAssertEqual([checked.width, checked.height], [300, 200])
        XCTAssertEqual(try size(checked.preview), CGSize(width: 300, height: 200), "never enlarged")
        XCTAssertThrowsError(try ShelfImage.check(Self.padded(jpeg, to: MCPShelfLimits.maxImageBytes + 1))) { XCTAssertEqual($0 as? ShelfImage.Problem, .tooLarge) }

        let edge = try ShelfImage.check(Self.encoded(Self.image(4000, 4000), .png))
        XCTAssertEqual(edge.width * edge.height, MCPShelfLimits.maxImagePixels)
        XCTAssertEqual(try size(edge.preview), CGSize(width: 2048, height: 2048))
        for (width, height) in [(4001, 4000), (6000, 4000)] {
            for type in [UTType.png, .jpeg] {
                XCTAssertThrowsError(try ShelfImage.check(Self.encoded(Self.image(width, height), type)), "\(width)") {
                    XCTAssertEqual($0 as? ShelfImage.Problem, .tooLarge)
                }
            }
        }
        // The hardest picture to make small: every pixel different, on a whole preview.
        let noise = try ShelfImage.check(Self.encoded(Self.image(2100, 2100, noise: true), .jpeg, [kCGImageDestinationLossyCompressionQuality: 0.5]))
        XCTAssertLessThanOrEqual(noise.preview.count, MCPShelfLimits.maxPreviewBytes)
        XCTAssertLessThanOrEqual(try XCTUnwrap(FieldPaste.pngData(from: noise.preview)).count, FieldPaste.maxImageBytes)
        XCTAssertThrowsError(try ShelfImage.check(jpeg, isAllowed: { false })) { XCTAssertTrue($0 is CancellationError) }
    }

    func testOnlyACompletePNGOrJPEGIsAnImage() throws {
        let png = try Self.encoded(Self.image(400, 300, noise: true), .png), jpeg = try Self.encoded(Self.image(400, 300, noise: true), .jpeg)
        XCTAssertEqual(try ShelfImage.check(png).format, .png)
        XCTAssertEqual(try ShelfImage.check(jpeg).format, .jpeg)
        XCTAssertEqual(try ShelfImage.check(Self.encoded(Self.image(400, 300, noise: true), .jpeg, [
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true], kCGImageDestinationEmbedThumbnail: true,
        ])).format, .jpeg, "several scans and a picture inside the metadata")
        XCTAssertEqual(try ShelfImage.check(jpeg + Data("po końcu".utf8)).format, .jpeg, "as some cameras write")
        for (name, data) in [
            ("empty", Data()), ("text", Data("tekst".utf8)), ("gif", try Self.encoded(Self.image(10, 10), .gif)), ("tiff", try Self.encoded(Self.image(10, 10), .tiff)),
            ("half png", png.prefix(png.count / 2)), ("half jpeg", jpeg.prefix(jpeg.count / 2)), ("signature", png.prefix(8)),
            ("almost all of the png", png.dropLast(12)), ("almost all of the jpeg", jpeg.dropLast(2)), ("jpeg start", jpeg.prefix(3)), ("png start, jpeg inside", png.prefix(8) + jpeg),
        ] {
            XCTAssertThrowsError(try ShelfImage.check(Data(data)), name) { XCTAssertEqual($0 as? ShelfImage.Problem, .invalid, name) }
        }
    }

    func testThePreviewIsUprightOnWhiteAndWithoutPrivateData() throws {
        let turned = try Self.encoded(Self.image(400, 200), .jpeg, [
            kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 52.2, kCGImagePropertyGPSLatitudeRef: "N"],
        ])
        let checked = try ShelfImage.check(turned)
        XCTAssertEqual([checked.width, checked.height], [200, 400])
        let preview = checked.preview
        XCTAssertEqual(try size(preview), CGSize(width: 200, height: 400))
        func gps(_ data: Data) throws -> Any? {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary]
        }
        XCTAssertNotNil(try gps(turned))
        XCTAssertNil(try gps(preview))
        let own = try XCTUnwrap(ShelfImage.readable(turned))
        XCTAssertNil(try gps(own))
        XCTAssertEqual(try size(own), CGSize(width: 200, height: 400))
        let clear = try XCTUnwrap(NSBitmapImageRep(data: ShelfImage.check(Self.encoded(Self.image(50, 50, alpha: true), .png)).preview))
        XCTAssertGreaterThan(try XCTUnwrap(clear.colorAt(x: 25, y: 25)?.usingColorSpace(.sRGB)).redComponent, 0.98)
    }

    // MARK: From two clients to the archive

    private final class Card: @unchecked Sendable {
        private let lock = NSLock()
        private var current: MCPPairingCard?
        var shown: MCPPairingCard? {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private struct Agent {
        let client: ShelfPipeClient
        let session: String
        let connection: MCPConnection.ID
        let folder: URL

        func add(_ key: String, _ file: String) async -> (isError: Bool, body: MCPJSON, image: Data?) {
            await client.call("shelf_add", ["session": .string(session), "request_key": .string(key), "file": .string(file)])
        }
    }

    private func server(_ archive: NoteArchive) throws -> (server: MCPServer, access: MCPAccess, card: Card) {
        let card = Card(), access = MCPAccess(storage: ShelfMCPMemoryStorage())
        let server = MCPServer(directory: root.appendingPathComponent("m", isDirectory: true), access: access, trust: .controlled(requirement: nil),
                               version: MCPBridge.version, tools: MCPShelfTools.make(store: archive), clock: MCPClock.now,
                               makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime) { card.shown = $0 }
        try server.start()
        return (server, access, card)
    }

    /// Paired with the Shelf and with a folder of its own.
    private func agent(_ name: String, _ app: (server: MCPServer, access: MCPAccess, card: Card)) async throws -> Agent {
        let folder = root.appendingPathComponent("folder \(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let directory = root.appendingPathComponent("m", isDirectory: true)
        let client = await Task.detached { ShelfPipeClient(directory, name: name, connection: name) }.value
        let code = await client.call("pair_status").body["code"]?.string
        for _ in 0..<500 where app.card.shown?.code != code { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(app.server.answer(try XCTUnwrap(app.card.shown?.id), approve: true, grants: [.shelf]))
        let session = await client.call("pair_status").body["session"]?.string
        let connection = try XCTUnwrap(app.access.connections.first { $0.name == name }?.id)
        let chosen = try MCPFolder.choose(folder, home: root.appendingPathComponent("home"), data: root.appendingPathComponent("data"))
        XCTAssertTrue(app.access.share(chosen, with: connection))
        return Agent(client: client, session: try XCTUnwrap(session), connection: connection, folder: folder)
    }

    private func id(_ answer: (isError: Bool, body: MCPJSON, image: Data?)) throws -> UUID {
        guard case .array(let ids)? = answer.body["result_ids"], let id = ids.first?.string.flatMap(UUID.init) else {
            throw NSError(domain: "no id in \(answer.body)", code: 1)
        }
        return id
    }

    func testTheOriginalStaysExactAndThePreviewIsReadAndPasted() async throws {
        let archive = archive()
        try await archive.save(ClipNote(kind: .text, source: "", caption: "Własny"))
        let app = try server(archive)
        defer { app.server.stop() }
        let alpha = try await agent("Alfa", app), beta = try await agent("Beta", app)
        defer { alpha.client.close(); beta.client.close() }

        // Over 2 MiB, and larger than a preview.
        let png = try Self.encoded(Self.image(2200, 1000, noise: true), .png), jpeg = Self.padded(try Self.encoded(Self.image(640, 360), .jpeg), to: 2 * 1024 * 1024)
        XCTAssertGreaterThan(png.count, 2 * 1024 * 1024)
        // The same name in each one's own folder.
        try png.write(to: alpha.folder.appendingPathComponent("miniatura.png"))
        try jpeg.write(to: beta.folder.appendingPathComponent("miniatura.png"))
        let first = try id(await alpha.add("k", "miniatura.png")), second = try id(await beta.add("k", "miniatura.png"))
        for (id, bytes, name, file, folder) in [(first, png, "Alfa", "original.png", alpha.folder), (second, jpeg, "Beta", "original.jpg", beta.folder)] {
            let original = try await archive.original(for: id)
            XCTAssertEqual(original.data, bytes)
            XCTAssertEqual(original.note.agentAuthor, name)
            let kept = archive.directory(for: id).appendingPathComponent(file)
            XCTAssertEqual(try Data(contentsOf: kept), bytes)
            XCTAssertEqual(archive.revealedFile(of: original.note), kept)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: kept.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("miniatura.png")), bytes, "the source stays")
        }
        let got = await beta.client.call("shelf_get", ["id": .string(first.uuidString)])
        let preview = try await archive.image(for: first)
        XCTAssertEqual(got.image, preview)
        XCTAssertEqual(try size(preview), CGSize(width: 2048, height: 931))
        XCTAssertEqual(got.body["original"]?["byte_size"], .int(Int64(png.count)))
        XCTAssertEqual(got.body["author"], .string("Alfa"))
        XCTAssertFalse("\(got.body)".contains("folder Alfa"), "no path of the other connection")
        XCTAssertFalse("\(got.body)".contains("miniatura"))

        // The user's own numbers don't move, and the preview is what is pasted.
        let own = try await archive.resolvedEntry(at: 1)
        XCTAssertEqual(own.note.caption, "Własny")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let shelf = NoteShelf(archive: archive, offscreen: true, pasteboard: board) { _ in .init() }
        let note = try await archive.entry(byID: first)
        try await shelf.copy(note, to: board, verifyCurrent: true)
        XCTAssertEqual(try size(XCTUnwrap(board.data(forType: .tiff))), CGSize(width: 2048, height: 931))
        board.clearContents()
        board.setString("Zachowaj", forType: .string)

        // Either file changed on the disk: neither read, copied, attached nor confirmed.
        for file in ["original.png", "image.jpg"] {
            let url = archive.directory(for: first).appendingPathComponent(file)
            let bytes = try Data(contentsOf: url)
            var changed = bytes
            changed[changed.count / 2] ^= 1
            try changed.write(to: url)
            do { _ = try await archive.image(for: first); XCTFail(file) } catch {}
            let read = await alpha.client.call("shelf_get", ["id": .string(first.uuidString)])
            XCTAssertEqual(read.body["code"], .string("unavailable"), file)
            XCTAssertNil(read.image)
            let again = await alpha.add("k", "miniatura.png")
            XCTAssertEqual(again.body["code"], .string("unavailable"), file)
            do { try await shelf.copy(note, to: board, verifyCurrent: true); XCTFail(file) } catch {}
            do { _ = try await archive.original(for: first); XCTFail(file) } catch {}
            XCTAssertEqual(board.string(forType: .string), "Zachowaj")
            try bytes.write(to: url)
        }
        let restored = await alpha.add("k", "miniatura.png")
        XCTAssertEqual(try id(restored), first)
        let list = try await archive.list(requireComplete: true)
        XCTAssertEqual(NoteArchive.agentEntries(in: list).map(\.note.id), [first, second])
        do { try await archive.save(note); XCTFail("no edits") } catch NoteError.agentReadOnly {}
        try Data("invalid".utf8).write(to: archive.directory(for: first).appendingPathComponent("note.json"))
        do { _ = try await archive.image(for: first); XCTFail("missing provenance") } catch {}
    }

    func testIdenticalImagesKeepTheirOwnIdentifiersAndADeletedOneDoesNotComeBack() async throws {
        let archive = archive()
        let app = try server(archive)
        defer { app.server.stop() }
        let alpha = try await agent("Alfa", app), beta = try await agent("Beta", app)
        defer { alpha.client.close(); beta.client.close() }
        let png = try Self.encoded(Self.image(320, 180), .png)
        for agent in [alpha, beta] { try png.write(to: agent.folder.appendingPathComponent("a.png")) }
        try png.write(to: alpha.folder.appendingPathComponent("b.png"))
        let a = try id(await alpha.add("1", "a.png")), b = try id(await alpha.add("2", "b.png")), c = try id(await beta.add("1", "a.png"))
        XCTAssertEqual(Set([a, b, c]).count, 3)
        for (agent, key, file, expected) in [(alpha, "2", "b.png", b), (beta, "1", "a.png", c), (alpha, "1", "a.png", a)] {
            let again = try id(await agent.add(key, file))
            XCTAssertEqual(again, expected)
        }
        try Self.encoded(Self.image(321, 180), .png).write(to: alpha.folder.appendingPathComponent("a.png"))
        let swapped = await alpha.add("1", "a.png")
        XCTAssertEqual(swapped.body["code"], .string("request_conflict"))
        try png.write(to: alpha.folder.appendingPathComponent("a.png"))

        try await archive.trash(a)
        let gone = await alpha.add("1", "a.png")
        XCTAssertEqual(gone.body["code"], .string("unavailable"))
        let others = try await archive.list(requireComplete: true)
        XCTAssertEqual(Set(others.map(\.id)), [b, c])

        // Refused by what it is, by the archive itself.
        try Data("tekst".utf8).write(to: alpha.folder.appendingPathComponent("t.png"))
        try Self.encoded(Self.image(6000, 4000), .png).write(to: alpha.folder.appendingPathComponent("24mp.png"))
        for (file, code) in [("t.png", "image_invalid"), ("24mp.png", "image_too_large")] {
            let refused = await alpha.add(file, file)
            XCTAssertEqual(refused.body["code"], .string(code))
        }
        let usage = try await archive.agentGroupUsage()
        XCTAssertEqual(usage.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.folder.appendingPathComponent("24mp.png").path))
    }

    func testTheUsersOwnImageIsReadAsAPreviewToo() async throws {
        let archive = archive()
        let screen = ClipNote(kind: .screen, source: "Sekret", caption: "", hasImage: true), large = ClipNote(kind: .clipboard, source: "", caption: "", hasImage: true)
        let small = try Self.encoded(Self.image(800, 500), .jpeg)
        try await archive.save(screen, image: small)
        try await archive.save(large, image: try Self.encoded(Self.image(3000, 2000, noise: true), .jpeg))
        guard case .success(let first) = await archive.getForMCP(id: screen.id, checkPermit: { true }),
              case .success(let second) = await archive.getForMCP(id: large.id, checkPermit: { true }) else { return XCTFail("not read") }
        XCTAssertEqual(try size(XCTUnwrap(first.preview)), CGSize(width: 800, height: 500))
        XCTAssertNil(first.original)
        let preview = try XCTUnwrap(second.preview)
        XCTAssertLessThanOrEqual(preview.count, MCPShelfLimits.maxPreviewBytes)
        XCTAssertLessThanOrEqual(try size(preview).width, 2048)
        do { _ = try await archive.original(for: screen.id); XCTFail("the user's own has none") } catch NoteError.unreadable {}
    }

    // MARK: The whole group

    func testTheGroupLimitsCountOriginalsAndPreviews() async throws {
        let png = try Self.encoded(Self.image(700, 500, noise: true), .png)
        let first = archive()
        guard case .success(let saved) = await first.addAgentImageForMCP(png, author: "A", checkPermit: { true }) else { return XCTFail("not saved") }
        let folder = first.directory(for: saved.id)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["note.json", "image.jpg", "original.png"])
        let each = try ["note.json", "image.jpg", "original.png"].map { try Data(contentsOf: folder.appendingPathComponent($0)).count }.reduce(0, +)
        let used = try await first.agentGroupUsage()
        XCTAssertEqual(used.bytes, Int64(each))

        // Room for one more to the byte. Dates may be written with another number of digits, so the note has some slack.
        let short = await archive(limits: .init(maxEntries: 200, maxGroupBytes: Int64(2 * each - 100))).addAgentImageForMCP(png, author: "A", checkPermit: { true })
        XCTAssertEqual(short, .failure(.shelfFull))
        guard case .success = await archive(limits: .init(maxEntries: 200, maxGroupBytes: Int64(2 * each + 100))).addAgentImageForMCP(png, author: "A", checkPermit: { true })
        else { return XCTFail("fits") }

        for index in 3...200 { _ = try await first.saveAgentText(text: "\(index)", author: "A") }
        let over = await first.addAgentImageForMCP(png, author: "A", checkPermit: { true })
        XCTAssertEqual(over, .failure(.shelfFull), "the 201st")
        let after = try await first.agentGroupUsage()
        XCTAssertEqual(after.count, 200, "nothing was deleted")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: notes.path).count, 200, "and nothing left behind")
    }

    func testNothingIsLeftWhenTheDiskIsFullOrTheConsentGoesHalfway() async throws {
        let png = try Self.encoded(Self.image(320, 180), .png)
        let tight = await archive(space: { _ in Int64(png.count) }).addAgentImageForMCP(png, author: "A", checkPermit: { true })
        XCTAssertEqual(tight, .failure(.shelfFull), "the preview needs room as well")
        for name in ["original.png", "image.jpg", "note.json"] {
            let full = await archive(writeFile: { data, url in
                if url.lastPathComponent == name { throw POSIXError(.ENOSPC) }
                try NoteArchive.writePrivateFile(data, to: url)
            }).addAgentImageForMCP(png, author: "A", checkPermit: { true })
            XCTAssertEqual(full, .failure(.shelfFull), name)
            let allowed = OSAllocatedUnfairLock(initialState: true)
            let revoked = await archive(writeFile: { data, url in
                try NoteArchive.writePrivateFile(data, to: url)
                if url.lastPathComponent == name { allowed.withLock { $0 = false } }
            }).addAgentImageForMCP(png, author: "A", checkPermit: { allowed.withLock { $0 } })
            XCTAssertEqual(revoked, .failure(.cancelled), name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: notes.path), [], name)
        }
    }

    // MARK: The Shelf

    func testTheShelfShowsAnAgentsImageWithoutEditing() async throws {
        let archive = archive()
        guard case .success(let saved) = await archive.addAgentImageForMCP(try Self.encoded(Self.image(2400, 1350, noise: true), .jpeg), author: "Klient testowy",
                                                                          checkPermit: { true }) else { return XCTFail("not saved") }
        let renders = ProcessInfo.processInfo.environment["HG_RENDERS"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root!
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        for (language, code) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for (name, appearance) in [("ciemny", NSAppearance.Name.darkAqua), ("jasny", .aqua)] {
                NSApplication.shared.appearance = NSAppearance(named: appearance)
                defer { NSApplication.shared.appearance = nil }
                let shelf = NoteShelf(archive: archive, studioMode: GlideStudioMode(defaults: InMemoryDefaults()), offscreen: true) { _ in .init() }
                shelf.onAttachToT3 = {}
                try await shelf.reload()
                XCTAssertEqual(shelf.selectedID, saved.id)
                let host = NSHostingView(rootView: NoteShelfView(shelf: shelf))
                host.sizingOptions = [.minSize]
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: NoteShelfView.minimumContentSize), styleMask: [.borderless], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.backgroundColor = SettingsTheme.nsCanvas
                window.sharingType = .none
                window.alphaValue = 0
                window.contentView = host
                window.orderFrontRegardless()
                defer { window.close() }
                AccessibleTexts.enable(true)
                let l10n = AppLocalization.shared
                var shown: [String] = []
                // The picture is loaded after the view appears.
                for _ in 0..<100 {
                    try await Task.sleep(for: .milliseconds(30))
                    host.layoutSubtreeIfNeeded()
                    shown = AccessibleTexts.all(in: window)
                    if shown.contains(l10n.tr("notes.detail.image_a11y")) { break }
                }
                for text in [l10n.tr("notes.detail.image_a11y"), l10n.tr("notes.agent.copy_preview"), l10n.format("notes.agent.image", "JPEG", "2400", "1350"), "2048 px", "A1"] {
                    XCTAssertTrue(shown.contains { $0.contains(text) }, "\(text) in \(shown)")
                }
                for key in ["notes.detail.edit_help", "notes.detail.add_caption", "notes.detail.to_t3"] {
                    XCTAssertFalse(shown.contains { $0.contains(l10n.tr(key)) }, key)
                }
                let url = renders.appendingPathComponent("shelf-image-\(code)-\(name).png")
                XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window "))
                XCTAssertGreaterThan(try Data(contentsOf: url).count, 5_000)
            }
        }
    }
}
