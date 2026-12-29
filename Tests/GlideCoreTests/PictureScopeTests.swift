import XCTest
@testable import GlideCore

/// What a picture may show, as decided from the switches and the running apps.
final class PictureScopeTests: XCTestCase {
    private let never: Set<String> = ["app.hyperglide.mac", "com.apple.dock"]
    private let running = [
        RunningApp(processID: 10, bundleID: "com.apple.Notes", isRegular: true),
        RunningApp(processID: 20, bundleID: "com.apple.MobileSMS", isRegular: true),
        RunningApp(processID: 21, bundleID: "com.apple.MobileSMS", isRegular: true), // another copy
        RunningApp(processID: 22, bundleID: "com.apple.mobilesms", isRegular: true),
        RunningApp(processID: 30, bundleID: "com.apple.dock", isRegular: true),
        RunningApp(processID: 31, bundleID: "app.hyperglide.mac", isRegular: true),
        RunningApp(processID: 32, bundleID: "pl.menubar", isRegular: false),
        RunningApp(processID: 33, bundleID: nil, isRegular: true),
        RunningApp(processID: 34, bundleID: "", isRegular: true),
        RunningApp(processID: -1, bundleID: "com.hnc.Discord", isRegular: true),
    ]

    private func list(_ ids: String...) -> AppsWithoutScreenshots {
        var list = AppsWithoutScreenshots()
        for id in ids { list.set(true, id, name: id) }
        return list
    }

    func testWithoutASwitchNobodyIsAsked() {
        var asked = 0
        func running() -> [RunningApp] { asked += 1; return self.running }
        var switchedBack = list("com.apple.Notes")
        switchedBack.set(false, "COM.APPLE.NOTES", name: "")
        for list in [AppsWithoutScreenshots(), AppsWithoutScreenshots(saved: nil), AppsWithoutScreenshots(saved: [String: String]()), switchedBack] {
            let scope = PictureScope(list, running: running(), never: never)
            XCTAssertEqual(scope, .everythingButHyperglide)
            XCTAssertTrue(scope.shows(processID: 32, bundleID: nil))
        }
        XCTAssertEqual(asked, 0)
    }

    func testOnlyOrdinaryAppsWithoutTheSwitch() {
        let scope = PictureScope(list("com.apple.mobileSMS"), running: running, never: never)
        XCTAssertEqual(scope, .only([.init(processID: 10, bundleID: "com.apple.Notes"), .init(processID: -1, bundleID: "com.hnc.Discord")]))
        for (process, id, isShown) in [(10, "com.apple.notes", true), (Int32(20), "com.apple.MobileSMS", false), (21, "com.apple.MobileSMS", false),
                                       (99, "com.apple.MobileSMS", false), (30, "com.apple.dock", false), (31, "app.hyperglide.mac", false),
                                       (32, "pl.menubar", false), (33, "", false), (77, "com.hnc.Discord", true),
                                       // A process or an identifier alone is not enough.
                                       (11, "com.apple.Notes", false), (10, "com.apple.MobileSMS", false), (10, "", false)] {
            XCTAssertEqual(scope.shows(processID: process, bundleID: id), isShown, "\(process) \(id)")
        }
        XCTAssertFalse(scope.shows(processID: 10, bundleID: nil))
        let listed: [(Int32, String)] = [(10, "com.apple.Notes"), (20, "com.apple.MobileSMS"), (32, "pl.menubar"), (0, ""), (77, "com.hnc.Discord")]
        XCTAssertEqual(scope.picked(from: listed, processID: \.0, bundleID: \.1)?.map(\.0), [10, 77])
    }

    func testAnEmptyListIsNoPicture() {
        let alone = [running[1], running[4], running[5], running[6]]
        for (list, running) in [(list("com.apple.MobileSMS"), alone), (list("com.apple.MobileSMS"), []), (AppsWithoutScreenshots(saved: 5), running)] {
            let scope = PictureScope(list, running: running, never: never)
            XCTAssertEqual(scope, .nothing)
            XCTAssertFalse(scope.shows(processID: 10, bundleID: "com.apple.Notes"))
            XCTAssertNil(scope.picked(from: [Int32(10)], processID: { $0 }, bundleID: { _ in "com.apple.Notes" }))
        }
        // The apps run, and ScreenCaptureKit lists none of them.
        let scope = PictureScope(list("com.apple.MobileSMS"), running: running, never: never)
        XCTAssertNil(scope.picked(from: [Int32(20), 32], processID: { $0 }, bundleID: { $0 == 20 ? "com.apple.MobileSMS" : "pl.menubar" }))
        XCTAssertNil(scope.picked(from: [Int32](), processID: { $0 }, bundleID: { _ in "" }))
    }

    func testWhatWasSavedAndCannotBeReadIsNoEmptyList() {
        for damaged in [AppsWithoutScreenshots.unknown, "", 5, ["com.apple.Notes"], Data([1]), true] as [Any] {
            var list = AppsWithoutScreenshots(saved: damaged)
            XCTAssertTrue(list.isUnreadable, "\(damaged)")
            list.set(true, "com.apple.mail", name: "Mail")
            XCTAssertTrue(list.isUnreadable, "choosing is not confirming")
            list.confirm()
            XCTAssertEqual(list.names, ["com.apple.mail": "Mail"])
            XCTAssertFalse(list.isUnreadable)
        }
        let partly = AppsWithoutScreenshots(saved: ["": "", "com.apple.Notes": "Notatki"])
        XCTAssertTrue(partly.isUnreadable)
        XCTAssertEqual(partly.names, ["com.apple.notes": "Notatki"], "what is known stays")
        XCTAssertFalse(AppsWithoutScreenshots(saved: ["PL.Hasla": "Hasła"]).isUnreadable)
        // One entry that isn't an identifier with a name, for example from a later version: what else it says is unknown.
        for (strange, known) in [(["version": 2, "apps": ["com.apple.mail"]], []), (["com.apple.Notes": 7, "PL.Hasla": "Hasła"], ["pl.hasla"]),
                                 (["  ": "Mail", "PL.Hasla": "Hasła"], ["pl.hasla"]), (["com.apple mail": "Mail"], []), (["com.apple.mail\n": "Mail"], [])] as [([String: Any], [String])] {
            let list = AppsWithoutScreenshots(saved: strange)
            XCTAssertTrue(list.isUnreadable, "\(strange)")
            XCTAssertEqual(list.names.keys.sorted(), known, "\(strange)")
            XCTAssertEqual(PictureScope(list, running: running, never: never), .nothing)
            XCTAssertEqual(AppsWithoutScreenshots(saved: list.saved), list, "and stays so after it is saved")
        }
        // An app that can't have the switch can't be in a picture while another one has it.
        var list = AppsWithoutScreenshots(saved: ["PL.Hasla": "Hasła"])
        list.set(true, "pl.zla nazwa", name: "Zła")
        XCTAssertEqual(list.names.keys.sorted(), ["pl.hasla"])
        XCTAssertEqual(PictureScope(list, running: [RunningApp(processID: 5, bundleID: "pl.zla nazwa", isRegular: true)], never: never), .nothing)
    }
}
