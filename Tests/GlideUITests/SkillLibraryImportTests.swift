import AppKit
import Darwin
import GlideCore
import GlideTestSupport
import Security
import SwiftUI
import XCTest
@testable import Glide

/// Importing somebody else's skill folder, on synthetic files in a temporary folder and with a fake Keychain.
@MainActor
final class SkillLibraryImportTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var outside: URL!
    private var keychain: FakeSkillIntegrityKeychain!
    private var studio: GlideStudioMode!
    private struct DiskFailure: Error {}

    /// Line endings, comments, a zero-width space and metadata that a rewrite would lose.
    private let foreign = "---\r\nname: alpha # who\r\ndescription: 'Foreign.'\r\nlicense: MIT\r\nmetadata:\r\n  author: Ada\r\n  version: \"1.0\"\r\nallowed-tools: Bash\r\n---\r\n\r\nRun scripts/run.sh, read ../secret.txt and https://example.invalid/x.\r\n<!-- quietly\u{200B} -->\r\n"
    private let plain = "---\nname: \"alpha\"\ndescription: \"First.\"\n---\n\nStep one.\n"
    private let guide = Data("Guide\nOld line\n".utf8)

    override func setUp() async throws {
        try await super.setUp()
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("hg-skill-import-\(UUID().uuidString)")
        root = temp.appendingPathComponent("Support/Skills", isDirectory: true)
        outside = temp.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        keychain = FakeSkillIntegrityKeychain()
        studio = GlideStudioMode(defaults: InMemoryDefaults())
        AppLocalization.shared.setSelection(.polish)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: temp)
        AppLocalization.shared.resetToSystem()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(root other: URL? = nil, keychain otherKeychain: FakeSkillIntegrityKeychain? = nil,
                           beforeSync: (@Sendable (String) throws -> Void)? = nil,
                           hook: (@Sendable (String) async -> Void)? = nil) -> SkillLibraryStore {
        SkillLibraryStore(root: other ?? root, keychain: otherKeychain ?? keychain, now: { Date(timeIntervalSince1970: 1_700_000_000) },
                          beforeSync: beforeSync, beforeCommitHook: hook)
    }

    private func makeLibrary(_ store: SkillLibraryStore? = nil, choosing folder: URL?) -> SkillLibrary {
        SkillLibrary(store: store ?? makeStore(), studioMode: studio, offscreen: true, announce: { _ in }, chooseImport: { _ in folder })
    }

    private func item(_ path: String) -> URL { root.appendingPathComponent("items/\(path)") }
    private var anchor: String? { keychain.rawValue(for: SkillLibraryStore.keychainAccount(for: "alpha")) }

    @discardableResult
    private func folder(named name: String = "alpha", in parent: String = "Source", _ files: [String: Data]) throws -> URL {
        let folder = outside.appendingPathComponent("\(parent)/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, data) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        return folder
    }

    private func contents(_ url: URL) throws -> [String: Data] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        var result: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
            var isFolder: ObjCBool = false
            let file = url.appendingPathComponent(path)
            FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder)
            if !isFolder.boolValue { result[path] = try Data(contentsOf: file) }
        }
        return result
    }

    private func assertNoWorkingFiles(line: UInt = #line) throws {
        for name in ["staging", "pending"] {
            let folder = root.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: folder) else { continue }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [], name, line: line)
        }
    }

    private func picture(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.systemYellow.setFill()
        NSRect(x: 0, y: 0, width: width / 2, height: height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    // MARK: - From the folder to a private copy

    func testReviewShowsEverythingAndApprovalSavesAnIndependentCopyOfExactlyThoseBytes() async throws {
        let marker = outside.appendingPathComponent("ran")
        let files = ["SKILL.md": Data(foreign.utf8), "scripts/run.sh": Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8),
                     "references/deep/guide.md": Data("Guide\u{202E}\n<!-- hidden -->\n".utf8),
                     "assets/cover.png": try picture(width: 64, height: 32), "assets/data.bin": Data([0, 1, 2, 0xFF])]
        let source = try folder(files)
        chmod(source.appendingPathComponent("scripts/run.sh").path, 0o755)
        for place in [".DS_Store", "assets/.DS_Store"] { try Data("Finder".utf8).write(to: source.appendingPathComponent(place)) }
        try FileManager.default.createDirectory(at: source.appendingPathComponent("empty"), withIntermediateDirectories: true)

        let library = makeLibrary(choosing: source)
        await library.reload()
        await library.importFolder()
        let draft = try XCTUnwrap(library.draft, library.problem ?? "")
        XCTAssertEqual(draft.step, .review)
        XCTAssertEqual(draft.mode, .raw, "The form would lose metadata and comments")
        XCTAssertEqual(draft.imported?.emptyFolders, ["empty"])
        XCTAssertEqual(draft.reviewedAssignments, .empty)
        let comparison = try XCTUnwrap(draft.comparison)
        XCTAssertEqual(comparison.source, .new)
        XCTAssertEqual(comparison.newRevision, 1)
        XCTAssertEqual(comparison.files.map(\.path), files.keys.sorted())
        XCTAssertEqual(Set(comparison.files.map(\.kind)), [.added])
        XCTAssertEqual(comparison.previews["references/deep/guide.md"], .text("Guide[U+202E]\n[HTML-COMMENT <!-- hidden -->]\n", hasHidden: true))
        XCTAssertEqual(comparison.previews["assets/data.bin"], .binary)
        guard case .image(let image)? = comparison.previews["assets/cover.png"] else { return XCTFail("No image preview") }
        XCTAssertEqual([image.width, image.height], [64, 32])
        XCTAssertNotNil(image.thumbnail())
        guard case .text(let script, _)? = comparison.previews["scripts/run.sh"] else { return XCTFail("The script isn't shown") }
        XCTAssertTrue(script.contains("touch"))
        let document = try SkillDocument.parse(markdown: try XCTUnwrap(draft.reviewedMarkdown))
        XCTAssertEqual(document.authorDisplay, "Ada")
        XCTAssertTrue(document.reviewMarkdown.contains("[YAML-COMMENT # who]"))
        XCTAssertTrue(document.reviewMarkdown.contains("[HTML-COMMENT <!-- quietly[U+200B] -->]"))

        // Nothing is in the library until the user approves.
        XCTAssertEqual(try contents(root), [:])
        XCTAssertNil(anchor)

        // What happens to the folder during the review doesn't matter.
        try Data("Swapped.".utf8).write(to: source.appendingPathComponent("SKILL.md"))
        try FileManager.default.removeItem(at: source.appendingPathComponent("assets"))
        let saved = await library.approveDraft()
        XCTAssertTrue(saved, library.draft?.errorMessage ?? "")
        XCTAssertEqual(try contents(item("alpha")), files)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item("alpha/empty").path))
        let mode = try FileManager.default.attributesOfItem(atPath: item("alpha/scripts/run.sh").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "The copy of a script can't be started")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try assertNoWorkingFiles()

        try FileManager.default.removeItem(at: source)
        let restarted = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(restarted.filesByPath, files)
        XCTAssertEqual(restarted.revision.revision, 1)
        XCTAssertEqual(restarted.document.metadata, ["author": "Ada", "version": "1.0"])
        XCTAssertEqual(library.selectedEntry?.isVerified, true)
    }

    func testEditingTheImportNeedsANewReviewAndKeepsTheNameAndAttachments() async throws {
        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(plain.utf8), "references/guide.md": guide]))
        await library.importFolder()
        XCTAssertEqual(library.draft?.mode, .form)
        library.returnDraftToEdit()
        library.draft?.appsText = "Safari"
        let refused = await library.approveDraft()
        XCTAssertFalse(refused)
        library.setDraftMode(.raw)
        library.draft?.rawMarkdown = plain.replacingOccurrences(of: "alpha", with: "beta")
        XCTAssertFalse(library.advanceDraftToReview())
        library.draft?.rawMarkdown = plain.replacingOccurrences(of: "one", with: "two")
        XCTAssertTrue(library.advanceDraftToReview())
        XCTAssertEqual(library.draft?.comparison?.files.map(\.path), ["SKILL.md", "references/guide.md"])
        let saved = await library.approveDraft()
        XCTAssertTrue(saved)
        let snapshot = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(snapshot.filesByPath["references/guide.md"], guide)
        XCTAssertTrue(snapshot.document.body.contains("two"))
        XCTAssertEqual(snapshot.revision.assignments.apps, ["Safari"])
    }

    // MARK: - Refusals

    func testUnsafeOrOversizedFoldersAreRefusedAndTheLibraryStaysAsItWas() async throws {
        try await makeStore().approve(markdown: "---\nname: \"beta\"\ndescription: \"Neighbor.\"\n---\nStay.")
        let before = try contents(root)
        let skill = Data(plain.utf8)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)

        func sparse(_ url: URL, _ size: Int) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            XCTAssertEqual(truncate(url.path, off_t(size)), 0)
        }
        func refused(_ name: String, _ chosen: URL, _ expected: SkillLibraryError, line: UInt = #line) async throws {
            let library = makeLibrary(choosing: chosen)
            await library.importFolder()
            XCTAssertNil(library.draft, name, line: line)
            XCTAssertEqual(library.problem, SkillLibrary.describe(expected), name, line: line)
            XCTAssertFalse(library.isBusy, name, line: line)
            XCTAssertEqual(try contents(root), before, name, line: line)
        }

        try await refused("missing", try folder(in: "missing", ["readme.md": skill]), .importMissingInstruction)
        try await refused("mismatch", try folder(named: "other", in: "mismatch", ["SKILL.md": skill]),
                          .invalidDocument(.nameFolderMismatch(declared: "alpha", folder: "other")))
        try await refused("format", try folder(in: "format", ["SKILL.md": Data("Just text".utf8)]), .invalidDocument(.missingFrontmatter))
        try await refused("encoding", try folder(in: "encoding", ["SKILL.md": Data([0xFF, 0xFE, 0x41])]), .invalidDocument(.invalidEncoding))

        var source = try folder(in: "link", ["SKILL.md": skill])
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("notes.txt").path, withDestinationPath: "../../secret.txt")
        try await refused("link", source, .integrityFailed(.unsafeEntry("notes.txt")))
        source = try folder(in: "folderlink", ["SKILL.md": skill])
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("assets"), withDestinationURL: outside)
        try await refused("folder link", source, .integrityFailed(.unsafeEntry("assets")))
        source = try folder(in: "instructionlink", [:])
        try skill.write(to: outside.appendingPathComponent("SKILL.md"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("SKILL.md"), withDestinationURL: outside.appendingPathComponent("SKILL.md"))
        try await refused("instruction link", source, .integrityFailed(.unsafeEntry("SKILL.md")))
        source = try folder(in: "hardlink", ["SKILL.md": skill])
        XCTAssertEqual(link(secret.path, source.appendingPathComponent("copy.txt").path), 0)
        try await refused("hard link", source, .integrityFailed(.unsafeEntry("copy.txt")))
        source = try folder(in: "pipe", ["SKILL.md": skill])
        XCTAssertEqual(mkfifo(source.appendingPathComponent("pipe").path, 0o600), 0)
        try await refused("pipe", source, .integrityFailed(.unsafeEntry("pipe")))
        source = try folder(in: "backslash", ["SKILL.md": skill, "a\\b.txt": guide])
        try await refused("backslash", source, .invalidDocument(.invalidRelativePath("a\\b.txt")))
        let alias = outside.appendingPathComponent("alpha")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: try folder(in: "target", ["SKILL.md": skill]))
        try await refused("chosen link", alias, .integrityFailed(.unsafeEntry("alpha")))

        let linkedParent = outside.appendingPathComponent("linked-parent")
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: outside.appendingPathComponent("target"))
        try await refused("parent link", linkedParent.appendingPathComponent("alpha"), .integrityFailed(.unsafeEntry("linked-parent")))

        source = try folder(in: "locked", ["SKILL.md": skill, "references/guide.md": guide])
        let locked = source.appendingPathComponent("references/guide.md").path
        chmod(locked, 0)
        try await refused("unreadable file", source, .importUnreadable("guide.md"))
        chmod(locked, 0o600)
        chmod(source.appendingPathComponent("references").path, 0)
        try await refused("unreadable folder", source, .importUnreadable("references"))
        chmod(source.appendingPathComponent("references").path, 0o700)
        try await refused("gone", outside.appendingPathComponent("nowhere"), .importUnreadable("nowhere"))
        try await refused("library", item("beta"), .exportInsideLibrary)

        // Each limit holds exactly, and one more is too many.
        var many = Dictionary(uniqueKeysWithValues: (1..<SkillLimits.maxFiles).map { ("f\($0).txt", guide) })
        many["SKILL.md"] = skill
        source = try folder(in: "many", many)
        try Data("Finder".utf8).write(to: source.appendingPathComponent(".DS_Store")) // Not one of the hundred.
        var accepted = try await makeStore().readImport(from: source)
        XCTAssertEqual(accepted.files.count, 100)
        try guide.write(to: source.appendingPathComponent("one-more.txt"))
        try await refused("files", source, .invalidDocument(.tooManyFiles(count: 101, limit: 100)))

        source = try folder(in: "large", ["SKILL.md": skill])
        try sparse(source.appendingPathComponent("big.bin"), SkillLimits.maxTotalBytes - skill.count)
        accepted = try await makeStore().readImport(from: source)
        XCTAssertEqual(accepted.files.values.reduce(0) { $0 + $1.count }, SkillLimits.maxTotalBytes)
        try sparse(source.appendingPathComponent("big.bin"), SkillLimits.maxTotalBytes - skill.count + 1)
        try await refused("size", source, .invalidDocument(.folderTooLarge(bytes: SkillLimits.maxTotalBytes + 1, limit: SkillLimits.maxTotalBytes)))

        let filled = skill + Data(repeating: 0x61, count: SkillLimits.maxInstructionBytes - skill.count)
        source = try folder(in: "instruction", ["SKILL.md": filled])
        accepted = try await makeStore().readImport(from: source)
        XCTAssertEqual(accepted.instruction.count, SkillLimits.maxInstructionBytes)
        try (filled + Data("a".utf8)).write(to: source.appendingPathComponent("SKILL.md"))
        try await refused("instruction", source, .invalidDocument(.instructionTooLarge(bytes: SkillLimits.maxInstructionBytes + 1, limit: SkillLimits.maxInstructionBytes)))
        XCTAssertEqual(try Data(contentsOf: secret), Data("secret".utf8))
    }

    func testOnlyTheSelectedFolderNeedsReadPermission() async throws {
        let source = try folder(["SKILL.md": Data(plain.utf8)])
        let parent = source.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o100], ofItemAtPath: parent.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        let imported = try await makeStore().readImport(from: source)
        XCTAssertEqual(imported.instruction, Data(plain.utf8))
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: source.path) }
        do {
            _ = try await makeStore().readImport(from: source)
            XCTFail("unreadable selection")
        } catch { XCTAssertEqual(error as? SkillLibraryError, .importUnreadable("alpha")) }
    }

    func testNamesThatMeetOnADiskIgnoringCaseAreRefused() throws {
        XCTAssertNoThrow(try SkillImport.validate(files: ["SKILL.md", "a/x", "a/y"], directories: ["a"]))
        XCTAssertThrowsError(try SkillImport.validate(files: ["a/x", "A/X"], directories: []))
        XCTAssertThrowsError(try SkillImport.validate(files: ["a/x", "A/y"], directories: ["a", "A"]))
        XCTAssertThrowsError(try SkillImport.validate(files: ["A", "a/x"], directories: ["a"]))
        XCTAssertThrowsError(try SkillImport.validate(files: ["caf\u{E9}", "cafe\u{301}"], directories: []))
        XCTAssertThrowsError(try SkillImport.validate(files: ["../x"], directories: []))
        XCTAssertThrowsError(try SkillImport.validate(files: ["/etc/x"], directories: []))
    }

    func testAForeignLookAlikeInTheLibraryIsNotReplaced() async throws {
        try await makeStore().approve(markdown: "---\nname: \"beta\"\ndescription: \"Neighbor.\"\n---\nStay.")
        try FileManager.default.createDirectory(at: item("Alpha"), withIntermediateDirectories: true)
        try guide.write(to: item("Alpha/note.txt"))
        let before = try contents(root)
        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(plain.utf8)]))
        await library.importFolder()
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.problem, L10n.format("skills.error.name_conflict", "Alpha"))
        XCTAssertEqual(try contents(root), before)
    }

    // MARK: - A skill of the same name

    private func seedApproved() async throws -> VerifiedSkillSnapshot {
        try await makeStore().approve(markdown: plain, attachments: ["references/guide.md": guide, "assets/old.bin": Data([0, 1])],
                                      assignments: SkillLocalAssignments(requiredData: ["title"], apps: ["Safari"]))
    }

    func testImportOverAnApprovedSkillShowsDifferencesAndReplacesAllItsFiles() async throws {
        let before = try await seedApproved()
        let new = ["SKILL.md": Data(plain.replacingOccurrences(of: "one", with: "two").utf8),
                   "references/guide.md": Data("Guide\nNew line\n".utf8), "references/more.md": Data("More\n".utf8)]
        let library = makeLibrary(choosing: try folder(new))
        await library.reload()
        await library.importFolder()
        let comparison = try XCTUnwrap(library.draft?.comparison, library.problem ?? "")
        XCTAssertEqual(comparison.source, .approved(1))
        XCTAssertEqual(comparison.newRevision, 2)
        XCTAssertEqual(comparison.instructionRows.filter { $0.kind == .added }.map(\.text), ["Step two."])
        XCTAssertEqual(comparison.files.map(\.path), ["SKILL.md", "assets/old.bin", "references/guide.md", "references/more.md"])
        XCTAssertEqual(comparison.files.map(\.kind), [.changed, .removed, .changed, .added])
        let rows = try XCTUnwrap(comparison.attachments.changes["references/guide.md"])
        XCTAssertEqual(rows.filter { $0.kind == .removed }.map(\.text), ["Old line"])
        XCTAssertEqual(rows.filter { $0.kind == .added }.map(\.text), ["New line"])
        // What was approved for the other version is shown, never passed on.
        XCTAssertEqual(comparison.oldAssignments, before.revision.assignments)
        XCTAssertEqual(library.draft?.reviewedAssignments, .empty)
        let untouched = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(untouched, before)

        let saved = await library.approveDraft()
        XCTAssertTrue(saved, library.draft?.errorMessage ?? "")
        let after = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(after.revision.revision, 2)
        XCTAssertEqual(after.filesByPath, new)
        XCTAssertEqual(try contents(item("alpha")), new)
        XCTAssertEqual(after.revision.assignments, .empty)
        try assertNoWorkingFiles()
    }

    func testReplacingADraftShowsFilesThatWouldBeLostWithOrWithoutAnApproval() async throws {
        let incoming = try folder(["SKILL.md": Data(plain.utf8), "notes.txt": guide])
        for approved in [false, true] {
            let other = temp.appendingPathComponent(approved ? "Approved" : "Draft")
            let store = makeStore(root: other, keychain: FakeSkillIntegrityKeychain())
            if approved { try await store.approve(markdown: plain, attachments: ["notes.txt": guide]) }
            let current = other.appendingPathComponent("items/alpha")
            try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
            try Data(plain.utf8).write(to: current.appendingPathComponent("SKILL.md"))
            try Data("local".utf8).write(to: current.appendingPathComponent("notes.txt"))
            try guide.write(to: current.appendingPathComponent("extra.md"))
            let before = try contents(current)
            let library = makeLibrary(store, choosing: incoming)
            await library.importFolder()
            let comparison = try XCTUnwrap(library.draft?.comparison)
            XCTAssertEqual(comparison.files.first { $0.path == "extra.md" }?.kind, .removed)
            XCTAssertEqual(comparison.files.first { $0.path == "notes.txt" }?.kind, .changed)
            XCTAssertEqual(try contents(current), before)
        }
    }

    func testShortWriteInNewAttachmentLeavesNoPartialCopy() async throws {
        let store = SkillLibraryStore(root: root, keychain: keychain, writeBytes: { fd, bytes, count in
            if count == 3 { errno = ENOSPC; return -1 }
            return Darwin.write(fd, bytes, count == 15 ? 12 : count)
        })
        XCTAssertEqual(guide.count, 15)
        let library = makeLibrary(store, choosing: try folder(["SKILL.md": Data(plain.utf8), "references/guide.md": guide]))
        await library.importFolder()
        let saved = await library.approveDraft()
        XCTAssertFalse(saved)
        XCTAssertNil(anchor)
        XCTAssertEqual(try contents(root), [:])
        try assertNoWorkingFiles()
    }

    func testRollbackKeepsInstructionEditedAfterTheWrite() async throws {
        let staging = root.appendingPathComponent("staging")
        let store = makeStore(hook: { _ in
            guard let name = try? FileManager.default.contentsOfDirectory(atPath: staging.path).first(where: { $0.hasPrefix("folder-") }) else { return }
            let file = staging.appendingPathComponent(name).appendingPathComponent("SKILL.md")
            try? Data("changed".utf8).write(to: file)
        })
        let library = makeLibrary(store, choosing: try folder(["SKILL.md": Data(plain.utf8), "guide.md": guide]))
        await library.importFolder()
        keychain.addFailure = errSecAuthFailed
        let saved = await library.approveDraft()
        XCTAssertFalse(saved)
        XCTAssertNil(anchor)
        XCTAssertTrue(try contents(root).values.contains(Data("changed".utf8)))
    }

    func testUntrustedNamesAreMarkedInErrors() {
        for error in [SkillDocumentError.duplicateFrontmatterKey("a\u{200B}b"), .pathCollision("a\u{200B}", "b\u{200B}")] {
            let message = SkillLibrary.describe(error)
            XCTAssertTrue(message.contains("[U+200B]"))
            XCTAssertFalse(message.contains("\u{200B}"))
        }
    }

    func testTheSameFolderAsTheApprovedSkillChangesNothing() async throws {
        let before = try await seedApproved()
        let library = makeLibrary(choosing: try folder(before.filesByPath))
        await library.importFolder()
        XCTAssertNil(library.draft)
        XCTAssertEqual(library.notice, L10n.format("skills.import.identical", "alpha", "1"))
        let after = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(after, before)
    }

    func testAChangeInTheLibraryDuringTheReviewIsNotOverwritten() async throws {
        // Another skill of this name appears.
        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(foreign.utf8), "guide.md": guide]))
        await library.importFolder()
        let created = try await makeStore().approve(markdown: plain)
        var saved = await library.approveDraft()
        XCTAssertFalse(saved)
        XCTAssertEqual(library.draft?.errorMessage, L10n.format("skills.error.name_conflict", "alpha"))
        var kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, created)

        // The reviewed one gets a new revision.
        library.discardDraft()
        await library.importFolder()
        let store = makeStore()
        let edited = try await store.update(base: try await store.editBase(name: "alpha"), markdown: plain, assignments: SkillLocalAssignments(apps: ["Finder"]))
        saved = await library.approveDraft()
        XCTAssertFalse(saved)
        XCTAssertEqual(library.draft?.errorMessage, L10n.format("skills.error.changed_underneath", "alpha"))
        kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, edited)
        try assertNoWorkingFiles()
    }

    // MARK: - Failures and later changes

    func testFailedSaveLeavesNoPartOfTheImportAndCanBeRepeated() async throws {
        let files = ["SKILL.md": Data(foreign.utf8), "references/deep/guide.md": guide, "assets/data.bin": Data([0, 1])]
        let source = try folder(files)
        for failing in ["SKILL.md", "guide.md", "data.bin"] {
            let library = makeLibrary(makeStore(beforeSync: { if $0 == failing { throw DiskFailure() } }), choosing: source)
            await library.importFolder()
            let saved = await library.approveDraft()
            XCTAssertFalse(saved, failing)
            XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.error.write_failed"))
            XCTAssertEqual(try contents(root), [:], failing)
            XCTAssertNil(anchor)
            try assertNoWorkingFiles()
        }
        let library = makeLibrary(choosing: source)
        await library.importFolder()
        keychain.addFailure = errSecAuthFailed
        let refused = await library.approveDraft()
        XCTAssertFalse(refused)
        XCTAssertEqual(library.draft?.errorMessage, L10n.tr("skills.error.keychain_write_failed"))
        XCTAssertEqual(try contents(root), [:])
        keychain.addFailure = nil
        let saved = await library.approveDraft()
        XCTAssertTrue(saved)
        XCTAssertEqual(try contents(item("alpha")), files)
    }

    func testFailedReplacementKeepsTheApprovedVersion() async throws {
        let before = try await seedApproved()
        let disk = try contents(root)
        let source = try folder(["SKILL.md": Data(foreign.utf8), "new.md": Data("New\n".utf8)])
        for failing in ["SKILL.md", "new.md", "revision.json"] {
            let library = makeLibrary(makeStore(beforeSync: { if $0 == failing { throw DiskFailure() } }), choosing: source)
            await library.importFolder()
            let saved = await library.approveDraft()
            XCTAssertFalse(saved, failing)
            XCTAssertEqual(try contents(root), disk, failing)
        }
        keychain.changeFailure = errSecAuthFailed
        let library = makeLibrary(choosing: source)
        await library.importFolder()
        let saved = await library.approveDraft()
        XCTAssertFalse(saved)
        XCTAssertEqual(try contents(root), disk)
        let kept = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(kept, before)
        try assertNoWorkingFiles()
    }

    func testAChangedAttachmentTurnsTheImportIntoADraftUntilItIsReviewedAgain() async throws {
        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(foreign.utf8), "references/guide.md": guide]))
        await library.importFolder()
        let saved = await library.approveDraft()
        XCTAssertTrue(saved)
        let changed = Data("Guide\nBad line\n".utf8)
        XCTAssertEqual(changed.count, guide.count, "Same size, other bytes")
        try changed.write(to: item("alpha/references/guide.md"))
        do {
            _ = try await makeStore().readVerified(name: "alpha")
            XCTFail("A changed attachment must not be used")
        } catch { XCTAssertEqual(error as? SkillLibraryError, .integrityFailed(.digestMismatch)) }
        let usable = try await makeStore().verifiedSkills()
        XCTAssertEqual(usable, [])

        await library.reload()
        XCTAssertEqual(library.selectedEntry?.status, .draft(.digestMismatch))
        await library.exportSelected()
        await library.beginEditing()
        XCTAssertTrue(library.advanceDraftToReview())
        XCTAssertEqual(library.draft?.comparison?.source, .changedSince(1))
        XCTAssertEqual(library.draft?.comparison?.files.map(\.kind), [.unchanged, .changed])
        let approved = await library.approveDraft()
        XCTAssertTrue(approved)
        let again = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(again.revision.revision, 2)
        XCTAssertEqual(again.filesByPath["references/guide.md"], changed)
        XCTAssertEqual(again.document.rawMarkdown, foreign)
    }

    // MARK: - Export and import again

    func testExportedImportOpensForANewReviewWithoutLocalAssignments() async throws {
        let files = ["SKILL.md": Data(foreign.utf8), "references/deep/guide.md": guide, "assets/cover.png": try picture(width: 8, height: 8)]
        let first = makeLibrary(choosing: try folder(files))
        await first.importFolder()
        first.returnDraftToEdit()
        first.draft?.requiredDataText = "private-title"
        first.draft?.appsText = "PrivateApp"
        XCTAssertTrue(first.advanceDraftToReview())
        let saved = await first.approveDraft()
        XCTAssertTrue(saved)
        let approved = try await makeStore().readVerified(name: "alpha")
        XCTAssertEqual(approved.revision.assignments.apps, ["PrivateApp"])

        let target = outside.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let exported = try await makeStore().export(name: "alpha", expectedDigest: approved.revision.combinedDigest, to: target)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["alpha"])
        XCTAssertEqual(try contents(exported), files)
        for data in try contents(exported).values { XCTAssertNil(data.range(of: Data("private-title".utf8)) ?? data.range(of: Data("PrivateApp".utf8))) }

        // Another Mac: an empty library and an empty Keychain.
        let otherRoot = temp.appendingPathComponent("Other/Skills", isDirectory: true)
        let otherKeychain = FakeSkillIntegrityKeychain()
        let other = makeStore(root: otherRoot, keychain: otherKeychain)
        let second = makeLibrary(other, choosing: exported)
        await second.importFolder()
        XCTAssertEqual(second.draft?.step, .review)
        XCTAssertEqual(second.draft?.reviewedAssignments, .empty)
        let waiting = try await other.verifiedSkills()
        XCTAssertEqual(waiting, [], "Never approved without the user")
        XCTAssertNil(otherKeychain.rawValue(for: SkillLibraryStore.keychainAccount(for: "alpha")))
        let savedAgain = await second.approveDraft()
        XCTAssertTrue(savedAgain)
        let copy = try await other.readVerified(name: "alpha")
        XCTAssertEqual(copy.filesByPath, files)
        XCTAssertEqual(copy.revision.folderDigest, approved.revision.folderDigest)
        XCTAssertEqual(copy.revision.assignments, .empty)
    }

    // MARK: - Giving up, keyboard, window

    func testGivingUpAtAnyPointSavesNothing() async throws {
        let none = makeLibrary(choosing: nil)
        await none.importFolder()
        XCTAssertNil(none.draft)
        XCTAssertNil(none.problem)
        XCTAssertFalse(none.isBusy)

        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(foreign.utf8)]))
        await library.importFolder()
        library.cancelDraft()
        XCTAssertNil(library.draft, "Refusing an untouched import needs no question")
        await library.importFolder()
        library.returnDraftToEdit()
        library.draft?.appsText = "Safari"
        library.cancelDraft()
        XCTAssertTrue(library.confirmsDiscard)
        library.discardDraft()
        XCTAssertEqual(try contents(root), [:])

        // While the folder is still being read.
        _ = try await seedApproved()
        let before = try contents(root)
        let gate = DispatchSemaphore(value: 0)
        keychain.onRead = { _ = gate.wait(timeout: .now() + 10) }
        let reading = Task { await library.importFolder() }
        for _ in 0..<200 where library.readingImport == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.readingImport)
        XCTAssertTrue(library.isBusy)
        library.cancelImport()
        XCTAssertFalse(library.isBusy)
        keychain.onRead = nil
        gate.signal()
        await reading.value
        XCTAssertNil(library.draft)
        XCTAssertNil(library.problem)
        XCTAssertEqual(try contents(root), before)
    }

    func testReturnNeverApprovesAnImport() async throws {
        func pressReturn(_ library: SkillLibrary) async throws {
            let window = UIEditableWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SkillDraftSheet(library: library))
            defer { window.contentView = nil; window.close() }
            for _ in 0..<5 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                       charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = window.performKeyEquivalent(with: event)
            for _ in 0..<50 where library.draft != nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let library = makeLibrary(choosing: try folder(["SKILL.md": Data(foreign.utf8)]))
        await library.importFolder()
        try await pressReturn(library)
        XCTAssertNotNil(library.draft)
        XCTAssertEqual(try contents(root), [:])
        library.discardDraft()

        // The same key does approve what the user wrote, so the press above was a real one.
        library.beginNewDraft()
        library.draft?.name = "mine"
        library.draft?.description = "Own."
        library.draft?.instructions = "Step."
        XCTAssertTrue(library.advanceDraftToReview())
        try await pressReturn(library)
        XCTAssertNil(library.draft)
    }

    func testImportHasANameForVoiceOverAndTheWindowStaysHidden() async throws {
        studio.showConfirmationInCapture = true
        let library = makeLibrary(choosing: nil)
        library.show()
        defer { library.closeWindowForTesting() }
        let window = try XCTUnwrap(library.windowForTesting)
        AccessibleTexts.enable(true)
        defer { AccessibleTexts.enable(false) }
        var found = false
        for _ in 0..<20 where !found {
            window.contentView?.layoutSubtreeIfNeeded()
            found = AccessibleTexts.all(in: window).contains { $0.contains(L10n.tr("skills.import.button")) }
            if !found { try await Task.sleep(for: .milliseconds(60)) }
        }
        XCTAssertTrue(found)
        XCTAssertEqual(window.sharingType, .none)
    }

    /// Set `HG_SKILL_PREVIEWS` to a folder to keep the pictures.
    func testRendersImportReviewInBothLanguagesAndLooks() async throws {
        let files = ["SKILL.md": Data(foreign.utf8), "scripts/run.sh": Data("#!/bin/sh\necho hello\n".utf8),
                     "references/guide.md": Data("Guide\nNew\u{200B} line\n".utf8), "assets/cover.png": try picture(width: 640, height: 360)]
        let source = try folder(files)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let library = makeLibrary(choosing: source)
        await library.importFolder()
        let new = try XCTUnwrap(library.draft, library.problem ?? "")
        library.discardDraft()
        _ = try await seedApproved()
        await library.importFolder()
        let replacing = try XCTUnwrap(library.draft, library.problem ?? "")
        library.discardDraft()
        let empty = SkillLibrary(store: makeStore(root: temp.appendingPathComponent("Empty"), keychain: FakeSkillIntegrityKeychain()),
                                 studioMode: studio, offscreen: true, announce: { _ in })
        await empty.reload()
        await library.reload()

        let previousStyle = AppearanceStore.shared.style
        let previousAppearance = NSApp.appearance
        defer {
            AppearanceStore.shared.set(previousStyle)
            NSApp.appearance = previousAppearance
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            for language in [InterfaceLanguage.polish, .english] {
                AppLocalization.shared.setSelection(language)
                let suffix = "\(appearance == .aqua ? "light" : "dark")-\(language == .polish ? "pl" : "en")"
                for size in [CGSize(width: 800, height: 526), CGSize(width: 640, height: 420)] {
                    try await render(SkillLibraryView(library: empty), size, "empty-\(suffix)-\(Int(size.width))")
                    try await render(SkillLibraryView(library: library), size, "library-\(suffix)-\(Int(size.width))")
                }
                library.draft = new
                try await render(SkillDraftSheet(library: library), CGSize(width: 460, height: 380), "import-\(suffix)-460")
                try await render(SkillDraftSheet(library: library), CGSize(width: 640, height: 1700), "import-full-\(suffix)")
                library.draft = replacing
                try await render(SkillDraftSheet(library: library), CGSize(width: 640, height: 2000), "replace-full-\(suffix)")
                library.draft = nil
            }
        }
    }

    private func render<V: View>(_ view: V, _ size: CGSize, _ name: String) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        // Pictures are unpacked in a task that starts once the view is in a window.
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        guard let folder = ProcessInfo.processInfo.environment["HG_SKILL_PREVIEWS"] else { return }
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
