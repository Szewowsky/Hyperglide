import AppKit
import ApplicationServices
import XCTest
@testable import Glide

/// The app in front and its real process, also when macOS reports -1. No real app is asked.
@MainActor
final class FrontAppTests: XCTestCase {
    private var desktop: FakeDesktop!

    override func setUp() async throws { desktop = FakeDesktop() }

    func testReportedProcessIsKeptWithoutAskingForWindows() {
        desktop.front = FrontApp(pid: 7, bundleID: "com.apple.Notes")
        var probe = desktop.probe
        probe.frontWindowOwner = { XCTFail("not needed"); return 8 }
        XCTAssertEqual(FrontApp.pid(probe), 7)
        desktop.front = nil
        XCTAssertNil(FrontApp.pid(probe))
    }

    func testMissingProcessComesFromTheFrontWindow() {
        for reported in [-1, 0] as [pid_t] {
            desktop.show(desktop.launch("com.hnc.Discord", process: 71, reported: reported), window: 71)
            XCTAssertEqual(FrontApp.current(desktop.probe)?.pid, 71)
            XCTAssertEqual(FrontApp.current(desktop.probe)?.bundleID, "com.hnc.Discord")
        }
    }

    /// Equal objects, the bundle and the launch date all have to agree.
    func testTheWindowsOwnerHasToBeTheSameApp() {
        let changes: [(String, (inout FrontApp) -> Void)] = [
            ("another object, as a helper of the same bundle", { $0.object = NSObject() }),
            ("no object", { $0.object = nil }),
            ("launch date unknown", { $0.launchDate = nil }),
            ("another launch", { $0.launchDate = .distantPast }),
            ("bundle unknown", { $0.bundleID = nil }),
        ]
        for (label, change) in changes {
            desktop = FakeDesktop()
            desktop.show(desktop.launch("com.hnc.Discord", process: 71), window: 71)
            XCTAssertEqual(FrontApp.pid(desktop.probe), 71, label)
            change(&desktop.running[71]!)
            XCTAssertNil(FrontApp.pid(desktop.probe), label)
            change(&desktop.front!) // Two unknowns are not a match.
            if desktop.front?.object == nil || desktop.front?.launchDate == nil || desktop.front?.bundleID == nil {
                XCTAssertNil(FrontApp.pid(desktop.probe), "\(label) on both sides")
            }
        }
    }

    /// Even if macOS called two apps without a process equal.
    func testEqualObjectsOfDifferentBundlesAreNotTheSameApp() {
        let discord = desktop.launch("com.hnc.Discord", process: 71)
        _ = desktop.launch("com.valvesoftware.steam", process: 72)
        desktop.running[72]?.object = discord.object
        desktop.show(discord, window: 72)
        XCTAssertNil(FrontApp.pid(desktop.probe))
    }

    func testAnyDoubtGivesNoProcess() {
        let doubts: [(String, (FakeDesktop) -> Void)] = [
            ("no window", { $0.windowOwner = nil }),
            ("another app's window in front", { _ = $0.launch("com.apple.Notes", process: 72, reported: 72); $0.windowOwner = 72 }),
            ("window without a process", { $0.windowOwner = -1 }),
            ("unknown owner", { $0.windowOwner = 99 }),
            ("own window", { $0.ownPID = 71 }),
            ("terminated", { $0.front?.isTerminated = true }),
            ("terminated owner", { $0.running[71]?.isTerminated = true }),
        ]
        for (label, doubt) in doubts {
            desktop = FakeDesktop()
            desktop.show(desktop.launch("com.hnc.Discord", process: 71), window: 71)
            XCTAssertEqual(FrontApp.pid(desktop.probe), 71, label)
            doubt(desktop)
            XCTAssertNil(FrontApp.pid(desktop.probe), label)
        }
    }

    func testTwoAppsWithoutAProcessAreToldApart() {
        let discord = desktop.launch("com.hnc.Discord", process: 71), steam = desktop.launch("com.valvesoftware.steam", process: 72)
        desktop.show(discord, window: 71)
        XCTAssertEqual(FrontApp.pid(desktop.probe), 71)
        desktop.show(steam, window: 72)
        XCTAssertEqual(FrontApp.pid(desktop.probe), 72)
        desktop.windowOwner = 71 // The windows have not followed yet.
        XCTAssertNil(FrontApp.pid(desktop.probe))
    }

    // MARK: The place of a command

    private let questions = CommandTargetProbe(focusedElement: { AXUIElementCreateApplication($0) }, // Only a handle.
                                               windowNumber: { Int($0) }, selection: { _ in nil })

    func testReadingAsksTheRealProcess() async {
        desktop.show(desktop.launch("com.hnc.Discord", process: 71), window: 71)
        let found = await CommandTargetReader.read(front: desktop.probe, probe: questions)?.value
        XCTAssertEqual(found?.pid, 71)
        XCTAssertEqual(found?.bundleID, "com.hnc.Discord")
        XCTAssertEqual(found?.windowNumber, 71)
        XCTAssertEqual(found?.element.map { CFEqual($0, AXUIElementCreateApplication(71)) }, true)
    }

    /// A reading that finds nothing, unlike none at all: a paste says that the place is unknown.
    func testReadingFindsNothingWithoutACertainProcess() async {
        desktop.show(desktop.launch("com.hnc.Discord", process: 71), window: nil)
        let reading = CommandTargetReader.read(front: desktop.probe, probe: questions)
        XCTAssertNotNil(reading)
        let found = await reading?.value
        XCTAssertNil(found)
    }

    func testNothingInFrontIsNoPlace() {
        XCTAssertNil(CommandTargetReader.read(front: desktop.probe, probe: questions))
    }

    func testHyperglideItselfIsNoPlace() {
        desktop.front = FrontApp(pid: desktop.ownPID, bundleID: "app.hyperglide")
        XCTAssertNil(CommandTargetReader.read(front: desktop.probe, probe: questions))
    }
}

/// Running apps, the one in front and the owner of the front window, for `FrontApp`.
@MainActor
final class FakeDesktop {
    var front: FrontApp?
    var windowOwner: pid_t?
    /// By their real process.
    var running: [pid_t: FrontApp] = [:]
    var ownPID: pid_t = 5

    var probe: FrontAppProbe {
        FrontAppProbe(frontmost: { self.front }, frontWindowOwner: { self.windowOwner }, running: { self.running[$0] },
                      ownPID: ownPID)
    }

    func launch(_ bundleID: String, process: pid_t, reported: pid_t = -1) -> FrontApp {
        let app = FrontApp(pid: reported, bundleID: bundleID, launchDate: Date(timeIntervalSince1970: TimeInterval(process)),
                           object: NSObject())
        running[process] = app
        return app
    }

    func show(_ app: FrontApp, window owner: pid_t?) {
        front = app
        windowOwner = owner
    }
}
