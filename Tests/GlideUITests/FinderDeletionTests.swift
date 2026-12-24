import GlideCore
import XCTest
@testable import Glide

/// What a question about ⌘⌫ in Finder is bound to: the selected files, not the window around them.
final class FinderDeletionTests: XCTestCase {
    private let file = URL(fileURLWithPath: "/Users/someone/Desktop/a.txt")
    private let other = URL(fileURLWithPath: "/Users/someone/Desktop/b.txt")

    func testARowSaysItsFileItselfAndAnIconOnItsPicture() {
        XCTAssertEqual(ActuationAX.selectedFile(own: file) { XCTFail("not needed"); return [] }, file)
        XCTAssertEqual(ActuationAX.selectedFile(own: nil) { [self.file] }, file)
        XCTAssertEqual(ActuationAX.selectedFile(own: nil) { [self.file, self.file] }, file, "the picture and the name say the same")
    }

    func testAnyDoubtAboutTheFileRefuses() throws {
        let web = try XCTUnwrap(URL(string: "https://example.test/a.txt"))
        XCTAssertNil(ActuationAX.selectedFile(own: nil) { [] })
        XCTAssertNil(ActuationAX.selectedFile(own: nil) { [self.file, self.other] })
        XCTAssertNil(ActuationAX.selectedFile(own: nil) { [web] })
        XCTAssertNil(ActuationAX.selectedFile(own: web) { [self.file] }, "the item itself says something else")
    }

    func testOnlyCommandDeleteAloneMovesToTheTrash() {
        func moves(_ modifiers: String, key: String = "delete") -> Bool { ActuationAX.movesToTrash(payload: "key:\(modifiers)+\(key)|||") }
        XCTAssertTrue(moves("command"))
        XCTAssertFalse(moves("command+shift"), "empties the Trash")
        XCTAssertFalse(moves("command+option+shift"))
        XCTAssertFalse(moves("command+option"), "skips the Trash")
        XCTAssertFalse(moves(""))
        XCTAssertFalse(moves("command", key: "deleteforward"))
    }

    func testTheListOfFilesIsWholeOrMissing() {
        XCTAssertEqual(ActuationAX.filesToDelete([other, file]), [file, other], "the same files in another order are the same")
        XCTAssertNil(ActuationAX.filesToDelete([]))
        XCTAssertNil(ActuationAX.filesToDelete([file, nil]), "one item without a file")
        let many = (0..<120).map { URL(fileURLWithPath: "/tmp/\($0)") as URL? }
        XCTAssertEqual(ActuationAX.filesToDelete(many)?.count, 120)
        XCTAssertNil(ActuationAX.filesToDelete(many + [file]))
        XCTAssertNil(ActuationAX.filesToDelete([URL(fileURLWithPath: "/Users/someone/.Trash/a.txt")]), "⌘⌫ puts it back")
        XCTAssertNil(ActuationAX.filesToDelete([URL(fileURLWithPath: "/Volumes/Disk/.Trashes/501/a.txt")]))
        XCTAssertNil(ActuationAX.filesToDelete([URL(fileURLWithPath: "/")]), "whole root volume")
        XCTAssertNil(ActuationAX.filesToDelete([URL(fileURLWithPath: "/Volumes/Disk")]), "whole external volume")
        XCTAssertNil(ActuationAX.filesToDelete([URL(fileURLWithPath: "/Volumes/Disk/")]))
        let onVolume = URL(fileURLWithPath: "/Volumes/Disk/a.txt")
        XCTAssertEqual(ActuationAX.filesToDelete([onVolume]), [onVolume])
        XCTAssertNil(ActuationAX.filesToDelete([onVolume, URL(fileURLWithPath: "/Volumes/Disk")]))
    }

    func testOnlyIconsThatAllFitAndHaveNoGroupsAreAWholeSelection() {
        let area = CGSize(width: 600, height: 400)
        func whole(_ list: CGSize?, in visible: CGSize?, hasGroups: Bool? = false) -> Bool {
            ActuationAX.showsAllIcons(list: list, visible: visible, hasGroups: hasGroups)
        }
        XCTAssertTrue(whole(area, in: area))
        XCTAssertTrue(whole(CGSize(width: 600, height: 120), in: area))
        XCTAssertFalse(whole(CGSize(width: 600, height: 13740), in: area))
        XCTAssertFalse(whole(CGSize(width: 900, height: 400), in: area))
        XCTAssertFalse(whole(area, in: area, hasGroups: true))
        XCTAssertFalse(whole(area, in: area, hasGroups: nil))
        XCTAssertFalse(whole(nil, in: area))
        XCTAssertFalse(whole(area, in: nil))
        XCTAssertFalse(whole(.zero, in: area))
    }

    func testFinderIsAskedWhenSomethingMayBeMissing() {
        func files(_ seen: [URL], whole: Bool = false, _ finder: FinderSelection.Answer) -> FinderSelection.Answer {
            FinderSelection.files(seen: seen, isWhole: whole) { finder }
        }
        XCTAssertEqual(FinderSelection.files(seen: [file], isWhole: true) { XCTFail("not needed"); return .notAllowed }, .files([file]))
        XCTAssertEqual(files([file], .files([file, other])), .files([file, other]), "the question names what was off screen, too")
        XCTAssertEqual(files([file], .files([other])), .unreadable, "Finder speaks of another window")
        XCTAssertEqual(files([file], .notAllowed), .notAllowed)
        XCTAssertEqual(files([file], .unreadable), .unreadable)
        XCTAssertEqual(files([], .files([file])), .unreadable, "nothing ties it to the focused window")
        XCTAssertTrue(ConsentGuard.isConsentStop(ConsentStopReason.finder.safeMessage), "the agent doesn't try again")
    }

    func testAnOrdinaryStepIsBoundToThePageOrFolderInTheWindow() {
        let salt = ConsentGuard.newSalt()
        func snapshot(_ title: String, compares: Bool = true) -> ConsentSnapshot {
            ConsentSnapshot(operation: .click, target: ConsentTargetIdentity(
                appName: "Finder", bundleID: "com.apple.finder", pid: 7, windowTitle: title, windowIdentity: "7:1:", elementRole: "AXImage",
                elementID: nil, elementLabel: "a", elementIdentifier: nil, elementIdentityKey: "7:2:"
            ), salt: salt, isRisky: false, leavesWindowUnread: true, comparesTitle: compares)
        }
        XCTAssertTrue(snapshot("Desktop").matches(snapshot("Desktop")))
        XCTAssertFalse(snapshot("Desktop").matches(snapshot("Documents")))
        XCTAssertTrue(snapshot("Inbox").matches(snapshot("(2) Inbox")), "only the unread count")
        XCTAssertTrue(snapshot("zsh", compares: false).matches(snapshot("ls", compares: false)), "a terminal's title names its command")
        func compares(skips: Bool = true, risky: Bool = false, unread: Bool = false, bundle: String? = "com.apple.finder") -> Bool {
            ActuationAX.comparesWindowTitle(skipsContents: skips, isRisky: risky, leavesWindowUnread: unread, bundleID: bundle)
        }
        XCTAssertTrue(compares())
        XCTAssertTrue(compares(bundle: nil))
        XCTAssertFalse(compares(bundle: "com.apple.Terminal"))
        XCTAssertFalse(compares(unread: true))
        XCTAssertFalse(compares(risky: true))
        XCTAssertFalse(compares(skips: false))
    }

    func testOnlyCommandDeleteInFinderLeavesTheWindowAside() {
        func deletes(_ operation: ConsentOperation = .delete, key: Bool = true, name: String? = "delete", app: String? = "com.apple.finder") -> Bool {
            ActuationAX.deletesFinderFiles(operation: operation, isKeyAction: key, keyName: name, bundleID: app)
        }
        XCTAssertTrue(deletes())
        XCTAssertTrue(deletes(app: "com.apple.Finder"))
        XCTAssertFalse(deletes(.send))
        XCTAssertFalse(deletes(key: false), "a click on Move to Trash")
        XCTAssertFalse(deletes(name: "return"))
        XCTAssertFalse(deletes(app: "com.apple.mail"))
        XCTAssertFalse(deletes(app: nil))
    }

    func testHowMuchOfTheWindowIsRead() {
        func reading(container: Bool = true, element: Bool = true, plain: Bool = true, risky: Bool = true, files: Bool = false, unread: Bool = false, missing: Bool = false) -> ActuationAX.WindowReading {
            ActuationAX.windowReading(hasContainer: container, hasElement: element, isPlainWindow: plain, isRisky: risky, deletesFiles: files,
                                      leavesWindowUnread: unread, allowMissingWindow: missing)
        }
        XCTAssertEqual(reading(), .whole)
        XCTAssertEqual(reading(files: true), .identityOnly, "131 elements around three files")
        XCTAssertEqual(reading(plain: false, files: true), .whole, "a dialog or a sheet")
        XCTAssertEqual(reading(container: false, files: true), .identityOnly, "the desktop")
        XCTAssertEqual(reading(container: false, element: false, files: true), .refused)
        XCTAssertEqual(reading(container: false), .refused)
        XCTAssertEqual(reading(container: false, unread: true), .refused)
        XCTAssertEqual(reading(container: false, missing: true), .identityOnly)
        XCTAssertEqual(reading(unread: true), .identityOnly)
        XCTAssertEqual(reading(plain: false, unread: true), .whole)
        XCTAssertEqual(reading(missing: true), .whole)
    }

    func testAnActionAskedAboutOnlyForTheSettingDoesNotNeedTheWholeWindow() {
        func reading(container: Bool = true, element: Bool = true, plain: Bool = true) -> ActuationAX.WindowReading {
            ActuationAX.windowReading(hasContainer: container, hasElement: element, isPlainWindow: plain, isRisky: false, deletesFiles: false,
                                      leavesWindowUnread: false, allowMissingWindow: false)
        }
        XCTAssertEqual(reading(), .identityOnly, "selecting the folder before it is deleted")
        XCTAssertEqual(reading(container: false), .identityOnly, "an icon on the desktop")
        XCTAssertEqual(reading(element: false), .identityOnly, "a key in a window without a focus")
        XCTAssertEqual(reading(container: false, element: false), .refused, "nothing that a yes could be bound to")
        XCTAssertEqual(reading(plain: false), .whole, "a dialog or a sheet")
    }

    /// By hand, read only: `HG_FINDER_LIVE=<number of files selected in the frontmost Finder window>`. Presses nothing.
    func testReadsTheRealSelection() async throws {
        guard let expected = ProcessInfo.processInfo.environment["HG_FINDER_LIVE"].flatMap(Int.init) else { throw XCTSkip("by hand") }
        func read(_ operation: ConsentOperation, key: String, modifiers: String, isRisky: Bool) async -> ConsentReadResult {
            await ActuationAX.captureConsentSnapshot(operation: operation, operationDetail: "⌘⌫", rawOperationPayload: "key:\(modifiers)+\(key)|||",
                                                     isRisky: isRisky, salt: Data([1]), elementID: nil, axElement: nil, point: nil, typedText: nil,
                                                     typedTextIsSensitive: false, isKeyAction: true, keyName: key)
        }
        guard case let .verified(asked) = await read(.delete, key: "delete", modifiers: "command", isRisky: true) else {
            return XCTFail("the selection was refused")
        }
        XCTAssertEqual(asked.fields.count { $0.kind == .file }, expected)
        XCTAssertFalse(asked.isUnverifiable)
        guard case let .verified(again) = await read(.delete, key: "delete", modifiers: "command", isRisky: true) else {
            return XCTFail("the second look was refused")
        }
        XCTAssertTrue(asked.matches(again), "the check right before the key")
        guard case let .verified(step) = await read(.shortcut, key: "down", modifiers: "", isRisky: false) else {
            return XCTFail("an ordinary key was refused")
        }
        XCTAssertFalse(step.isUnverifiable)
        if case .verified = await read(.delete, key: "delete", modifiers: "command+option", isRisky: true) { XCTFail("skips the Trash") }
    }
}
