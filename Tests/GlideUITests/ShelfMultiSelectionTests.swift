import AppKit
import SwiftUI
import XCTest
import GlideCore
@testable import Glide

/// Selecting several Shelf entries and moving them to the Trash with one question (ticket 49). Synthetic archive; the Trash
/// is a folder next to it.
@MainActor
final class ShelfMultiSelectionTests: XCTestCase {
    /// Entries whose move to the Trash fails.
    private final class Refusals: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        func set(_ notes: [ClipNote]) { lock.withLock { ids = Set(notes.map(\.id.uuidString)) } }
        func contains(_ name: String) -> Bool { lock.withLock { ids.contains(name) } }
    }

    private var root: URL!
    private var trash: URL!
    private var archive: NoteArchive!
    private var shelf: NoteShelf!
    private var refusals: Refusals!
    /// From the newest, as on the list: screen, text, screen, text, screen.
    private var notes: [ClipNote] = []

    override func setUp() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glide-multi-\(UUID().uuidString)")
        root = folder.appendingPathComponent("notes")
        trash = folder.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let refusals = Refusals(), trash = self.trash!
        self.refusals = refusals
        archive = NoteArchive(root: root, trashItem: { url in
            if refusals.contains(url.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
        notes = (0..<5).map { index in
            let isImage = index % 2 == 0
            return ClipNote(created: Date(timeIntervalSince1970: Double(500 - index)), kind: isImage ? .screen : .text,
                            source: "", caption: index < 3 ? "Kadr \(index)" : "Inny \(index)", hasImage: isImage)
        }
        for note in notes { try await archive.save(note, image: note.hasImage ? Data([1, 2, 3]) : nil) }
        shelf = NoteShelf(archive: archive, offscreen: true) { _ in XCTFail("No capture"); return .init() }
        try await shelf.reload()
    }

    override func tearDown() async throws {
        shelf.closeWindowForTesting()
        shelf = nil
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        L10n.setSelection(.system)
    }

    /// Positions on the full list, from 0.
    private var selected: [Int] { notes.indices.filter { shelf.selection.ids.contains(notes[$0].id) } }

    private func select(_ indices: Int...) {
        shelf.selectedID = notes[indices[0]].id
        for index in indices.dropFirst() { shelf.toggleSelection(of: notes[index].id) }
    }

    private func trashed() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: trash.path))
    }

    // MARK: Selecting

    func testToggleAddsAndTakesAwayButKeepsOne() {
        XCTAssertEqual(selected, [0])
        shelf.toggleSelection(of: notes[2].id)
        XCTAssertEqual(selected, [0, 2])
        XCTAssertNil(shelf.selectedID)
        XCTAssertNil(shelf.selected)
        shelf.toggleSelection(of: notes[0].id)
        XCTAssertEqual(shelf.selectedID, notes[2].id)
        XCTAssertEqual(shelf.selected, notes[2])
        shelf.toggleSelection(of: notes[2].id)
        XCTAssertEqual(shelf.selectedID, notes[2].id)
    }

    func testRangeRunsBothWaysFromTheSameAnchor() {
        select(2)
        shelf.extendSelection(to: notes[4].id)
        XCTAssertEqual(selected, [2, 3, 4])
        shelf.extendSelection(to: notes[1].id)
        XCTAssertEqual(selected, [1, 2])
        select(0, 3)
        shelf.extendSelection(to: notes[4].id)
        XCTAssertEqual(selected, [3, 4], "the range starts at the entry clicked last")
    }

    func testRangeAfterAFilterChangeTakesOnlyVisibleRowsAndStartsFromAVisibleOne() {
        select(0)
        shelf.filter = .images
        shelf.extendSelection(to: notes[4].id)
        XCTAssertEqual(selected, [0, 2, 4])

        // The anchor is hidden: the row shown in its place starts the range.
        shelf.filter = .all
        select(1)
        shelf.filter = .images
        XCTAssertEqual(shelf.selected, notes[0])
        shelf.extendSelection(to: notes[2].id)
        XCTAssertEqual(selected, [0, 2])
    }

    func testSelectAllTakesOnlyWhatFilterAndSearchShow() {
        shelf.selectAllVisible()
        XCTAssertEqual(selected, [0, 1, 2, 3, 4])
        shelf.filter = .images
        XCTAssertEqual(selected, [0, 2, 4], "hidden entries leave the selection")
        shelf.query = "Kadr"
        XCTAssertEqual(selected, [0, 2])
        shelf.query = ""
        XCTAssertEqual(selected, [0, 2], "and don't come back")
        shelf.query = "Kadr"
        shelf.selectAllVisible()
        XCTAssertEqual(selected, [0, 2])
        XCTAssertEqual(shelf.severalSelected, [notes[0].id, notes[2].id])
        shelf.query = "zzz"
        shelf.selectAllVisible()
        XCTAssertTrue(selected.isEmpty)
        XCTAssertTrue(shelf.severalSelected.isEmpty)
        shelf.query = ""
        XCTAssertEqual(shelf.selectedID, notes[0].id)
    }

    func testClearingGoesBackToOneEntryAndThenHasNothingToClear() {
        select(1, 3)
        XCTAssertTrue(shelf.clearSeveralSelected())
        XCTAssertEqual(shelf.selectedID, notes[3].id)
        XCTAssertFalse(shelf.clearSeveralSelected(), "Esc then closes the window")
    }

    func testArrowsMoveAndExtendWithinTheList() {
        XCTAssertEqual(shelf.moveSelection(by: 1, extending: false), notes[1].id)
        XCTAssertEqual(shelf.moveSelection(by: 1, extending: true), notes[2].id)
        XCTAssertEqual(shelf.moveSelection(by: 1, extending: true), notes[3].id)
        XCTAssertEqual(selected, [1, 2, 3])
        XCTAssertEqual(shelf.moveSelection(by: -1, extending: true), notes[2].id)
        XCTAssertEqual(selected, [1, 2])
        XCTAssertEqual(shelf.moveSelection(by: -1, extending: false), notes[1].id)
        XCTAssertEqual(shelf.selectedID, notes[1].id)
        shelf.selectedID = notes[4].id
        XCTAssertEqual(shelf.moveSelection(by: 1, extending: false), notes[4].id)
        shelf.query = "zzz"
        XCTAssertNil(shelf.moveSelection(by: 1, extending: false))
    }

    func testReloadKeepsSeveralSelectedLessTheEntriesThatAreGone() async throws {
        select(1, 2, 4)
        try await shelf.reload()
        XCTAssertEqual(selected, [1, 2, 4])
        _ = try await shelf.perform(.show)
        XCTAssertEqual(selected, [1, 2, 4])
        try FileManager.default.removeItem(at: archive.directory(for: notes[2].id))
        try await shelf.reload()
        XCTAssertEqual(selected, [1, 4])
        try FileManager.default.removeItem(at: archive.directory(for: notes[1].id))
        try await shelf.reload()
        XCTAssertEqual(shelf.selectedID, notes[4].id)
    }

    // MARK: Deleting

    func testDeletingSeveralMovesTheConfirmedSetAndSelectsTheNextEntry() async throws {
        select(1, 2)
        let confirmed = shelf.severalSelected
        // The selection changes while the question is open.
        shelf.selectAllVisible()
        await shelf.remove(confirmed)
        XCTAssertEqual(shelf.notes, [notes[0], notes[3], notes[4]])
        XCTAssertEqual(try trashed(), Set(confirmed.map(\.uuidString)))
        XCTAssertEqual(shelf.selectedID, notes[3].id)
        XCTAssertNil(shelf.problem)
        let left = try await archive.list()
        XCTAssertEqual(left, shelf.notes)

        select(3, 4)
        await shelf.remove(shelf.severalSelected)
        XCTAssertEqual(shelf.selectedID, notes[0].id, "nothing below: the entry above")
    }

    func testDeletingEverythingLeavesAnEmptyShelf() async throws {
        shelf.selectAllVisible()
        await shelf.remove(shelf.severalSelected)
        XCTAssertTrue(shelf.notes.isEmpty)
        XCTAssertNil(shelf.selectedID)
        XCTAssertNil(shelf.problem)
    }

    func testFailedEntriesStaySelectedAndOneMessageCountsThem() async throws {
        L10n.setSelection(.polish)
        refusals.set([notes[0], notes[3]])
        select(0, 1, 3)
        await shelf.remove(shelf.severalSelected)
        XCTAssertEqual(shelf.notes.map(\.id), [0, 2, 3, 4].map { notes[$0].id })
        XCTAssertEqual(selected, [0, 3])
        XCTAssertEqual(shelf.problem, "Nie udało się przenieść do Kosza 2 wpisów. Nadal są zaznaczone.")
        XCTAssertEqual(try trashed(), [notes[1].id.uuidString])
    }

    func testAnEntryRemovedMeanwhileIsNotAFailure() async throws {
        select(1, 2)
        try FileManager.default.removeItem(at: archive.directory(for: notes[1].id))
        await shelf.remove(shelf.severalSelected)
        XCTAssertEqual(shelf.notes, [notes[0], notes[3], notes[4]])
        XCTAssertNil(shelf.problem)
        XCTAssertEqual(shelf.selectedID, notes[3].id)
    }

    // MARK: What stays as it was

    func testOneEntryBehavesAsBefore() async throws {
        XCTAssertTrue(shelf.severalSelected.isEmpty)
        shelf.selectedID = notes[1].id
        shelf.filter = .images
        XCTAssertEqual(shelf.selectedID, notes[1].id, "a hidden single selection is kept")
        XCTAssertEqual(shelf.selected, notes[0])
        shelf.filter = .all
        XCTAssertEqual(shelf.selected, notes[1])
        try await shelf.remove(notes[1])
        XCTAssertEqual(shelf.selectedID, notes[0].id)
        try await shelf.reload(select: notes[3].id)
        XCTAssertEqual(shelf.selectedID, notes[3].id)
        try await shelf.reload()
        XCTAssertEqual(shelf.selectedID, notes[0].id)
    }

    func testCommandsWithoutANumberDoNotPickOneOfSeveral() async throws {
        _ = try await shelf.perform(.show)
        select(1, 2)
        XCTAssertThrowsError(try shelf.draftPosition(nil)) {
            XCTAssertEqual($0 as? NoteError, .severalSelectedEntries)
        }
        let contents = try await shelf.interpretationContents()
        XCTAssertNil(contents.selectedID)
        XCTAssertEqual(try shelf.draftPosition(2, scope: .images), 2, "a number still names its entry")
        _ = try await shelf.perform(.select(2, content: .image, scope: .images))
        XCTAssertEqual(shelf.selectedID, notes[2].id)
        XCTAssertEqual(try shelf.draftPosition(nil), 3)
        // Closed: the latest entry, as before.
        select(1, 2)
        shelf.closeWindowForTesting()
        XCTAssertEqual(try shelf.draftPosition(nil), 1)
    }

    func testCountsUsePolishAndEnglishPluralForms() {
        let polish = [1: "1 wpis", 2: "2 wpisy", 4: "4 wpisy", 5: "5 wpisów", 12: "12 wpisów", 14: "14 wpisów",
                      21: "21 wpisów", 22: "22 wpisy", 112: "112 wpisów"]
        for (count, text) in polish {
            XCTAssertEqual(L10n.plural("notes.alert.trash_several_title", count, language: .polish),
                           "Przenieść \(text) do Kosza?")
            XCTAssertEqual(L10n.plural("notes.selection.count", count, language: .polish), "Zaznaczono \(text)")
        }
        XCTAssertEqual(L10n.plural("notes.selection.count", 1, language: .english), "1 entry selected")
        XCTAssertEqual(L10n.plural("notes.alert.trash_several_title", 3, language: .english), "Move 3 entries to Trash?")
    }

    func testSeveralSelectedRenderTheCountAndActionsAtTheMinimumSize() async throws {
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppLocalization.shared.resetToSystem()
        }
        AppLocalization.shared.setSelection(.polish)
        let host = NSHostingView(rootView: NoteShelfView(shelf: shelf))
        host.frame = NSRect(origin: .zero, size: NoteShelfView.minimumContentSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        shelf.selectAllVisible()
        let expected = ["Zaznaczono 5 wpisów", "Odznacz", "Usuń", "Zaznacz wszystkie"]
        var texts: [String] = []
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            texts = Array(AccessibleTexts.all(in: window))
            if expected.allSatisfy({ texts.contains($0) }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for text in expected { XCTAssertTrue(texts.contains(text), text) }
    }
}
