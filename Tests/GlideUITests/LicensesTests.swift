import AppKit
import GlideCore
import GlideTestSupport
import XCTest
@testable import Glide

@MainActor
final class LicensesTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        usePolishInterface()
    }

    override func tearDown() {
        for suite in suites { InMemoryDefaults().removePersistentDomain(forName: suite) }
        suites = []
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "app.glide.tests.licenses-\(UUID().uuidString)"
        suites.append(suite)
        return InMemoryDefaults(suiteName: suite)!
    }

    private func makeTempBundle(withFiles: Bool) throws -> Bundle {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-licenses-bundle-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = root.appendingPathComponent("TestApp.bundle", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        tempDirs.append(root)

        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "app.glide.tests.bundle",
            "CFBundleName": "TestApp",
            "CFBundlePackageType": "BNDL",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        if withFiles {
            try "MIT License\nTest copyright".write(
                to: resourcesURL.appendingPathComponent("LICENSE"),
                atomically: true,
                encoding: .utf8
            )
            try "# Third-party notices\nFluidAudio Apache-2.0".write(
                to: resourcesURL.appendingPathComponent("THIRD_PARTY_NOTICES.md"),
                atomically: true,
                encoding: .utf8
            )
        }

        return try XCTUnwrap(Bundle(url: bundleURL))
    }

    func testStatusItemMenuHasLicencjeItemAndTriggersHandler() throws {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        var licensesTapped = 0

        let controller = StatusItemController(
            settings: settings,
            hotKeyName: "⌥Space",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onLicenses: { licensesTapped += 1 },
            onQuit: {},
            studioMode: GlideStudioMode(defaults: defaults)
        )
        addTeardownBlock {
            MainActor.assumeIsolated { controller.removeStatusItemForTesting() }
        }

        let menu = try XCTUnwrap(controller.menuForTesting)
        let item = try XCTUnwrap(menu.items.first { $0.title == "Licencje" })
        let action = try XCTUnwrap(item.action)
        let target = try XCTUnwrap(item.target)

        _ = (target as AnyObject).perform(action, with: item)
        XCTAssertEqual(licensesTapped, 1)
    }

    func testSettingsWindowHasLicencjeButtonAndSharesHandlerWithStatusMenu() async throws {
        APIKeyStore.shared.usesKeychain = false
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults, preferredLanguages: ["pl-PL"])
        var openCount = 0
        let openLicenses: () -> Void = { openCount += 1 }

        let statusController = StatusItemController(
            settings: settings,
            hotKeyName: "⌥Space",
            onShowPanel: {},
            onStopTask: {},
            onNewConversation: {},
            onSettings: {},
            onSetup: {},
            onLicenses: openLicenses,
            onQuit: {},
            studioMode: GlideStudioMode(defaults: defaults)
        )
        addTeardownBlock {
            MainActor.assumeIsolated { statusController.removeStatusItemForTesting() }
        }

        let settingsController = SettingsWindowController(
            settings: settings,
            claudeStatus: { ClaudeStatus() },
            permissions: LicensesTestPermissions(),
            shortcuts: ShortcutCenter(settings: settings, registrar: LicensesTestRegistrar()),
            onLicenses: openLicenses,
            autosavesFrame: false
        )
        let mirrorWindow = Mirror(reflecting: settingsController).children.first { $0.label == "window" }?.value as? NSWindow
        let window = try XCTUnwrap(mirrorWindow)
        window.alphaValue = 0
        window.ignoresMouseEvents = true

        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: true),
            with: "AXEnhancedUserInterface"
        )
        defer {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                with: NSNumber(value: false),
                with: "AXEnhancedUserInterface"
            )
        }

        window.contentView?.layoutSubtreeIfNeeded()
        try await eventually { findAccessibilityButton(titled: "Licencje", in: window) != nil }

        let button = try XCTUnwrap(findAccessibilityButton(titled: "Licencje", in: window),
                                  "Settings window must expose a visible Licencje button")
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(openCount, 1)

        let menu = try XCTUnwrap(statusController.menuForTesting)
        let item = try XCTUnwrap(menu.items.first { $0.title == "Licencje" })
        let action = try XCTUnwrap(item.action)
        let target = try XCTUnwrap(item.target)
        _ = (target as AnyObject).perform(action, with: item)
        XCTAssertEqual(openCount, 2)
    }

    private func findAccessibilityButton(titled title: String, in window: NSWindow) -> NSObject? {
        guard let content = window.contentView else { return nil }
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ name: String) -> Any? {
                object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil
            }
            let role = read("accessibilityRole") as? String
            let labels = ["accessibilityLabel", "accessibilityTitle"].compactMap { key -> String? in
                let value = read(key)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
            if role == "AXButton", labels.contains(title) {
                return object
            }
            if let children = read("accessibilityChildren") as? [Any] {
                for case let child as NSObject in children {
                    if let match = visit(child) { return match }
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews {
                    if let match = visit(subview) { return match }
                }
            }
            return nil
        }
        return visit(content)
    }

    func testBundleLicensesLoadsDocumentsFromBundleResources() throws {
        let populatedBundle = try makeTempBundle(withFiles: true)
        let docs = BundleLicenses.load(from: populatedBundle)
        XCTAssertEqual(docs.count, 2)
        XCTAssertEqual(docs[0].fileName, "LICENSE")
        XCTAssertEqual(docs[0].contents, "MIT License\nTest copyright")
        XCTAssertNotNil(docs[0].url)
        XCTAssertEqual(docs[1].fileName, "THIRD_PARTY_NOTICES.md")
        XCTAssertEqual(docs[1].contents, "# Third-party notices\nFluidAudio Apache-2.0")
        XCTAssertNotNil(docs[1].url)
        XCTAssertEqual(BundleLicenses.availableURLs(in: populatedBundle).count, 2)

        let emptyBundle = try makeTempBundle(withFiles: false)
        let missingDocs = BundleLicenses.load(from: emptyBundle)
        XCTAssertEqual(missingDocs.count, 2)
        XCTAssertNil(missingDocs[0].url)
        XCTAssertNil(missingDocs[0].contents)
        XCTAssertNil(missingDocs[1].url)
        XCTAssertNil(missingDocs[1].contents)
        XCTAssertTrue(BundleLicenses.availableURLs(in: emptyBundle).isEmpty)
    }

    func testLicensesWindowControllerRendersDarkOffscreen() throws {
        let bundle = try makeTempBundle(withFiles: true)
        let controller = LicensesWindowController(bundle: bundle, revealInFinder: { _ in })
        let mirrorWindow = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value as? UIEditableWindow
        let window = try XCTUnwrap(mirrorWindow)
        window.alphaValue = 0

        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(window.title, "Licencje")

        let tempPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-licenses-snapshot-\(UUID().uuidString).png")
        tempDirs.append(tempPNG)
        let report = controller.debugSnapshot(to: tempPNG)
        XCTAssertTrue(report.hasPrefix("window "), "Unexpected snapshot result: \(report)")
        let data = try Data(contentsOf: tempPNG)
        XCTAssertGreaterThan(data.count, 1_000)
    }
}

@MainActor
private final class LicensesTestPermissions: PermissionsProviding {
    func state(_ kind: PermissionKind) -> PermissionState { .notDetermined }
    func request(_ kind: PermissionKind) async -> PermissionState { .notDetermined }
    func openSystemSettings(_ kind: PermissionKind) {}
}

@MainActor
private final class LicensesTestRegistrar: HotKeyRegistrar {
    private final class Registration: HotKeyRegistration { func unregister() {} }
    func register(_ combo: HotKeyCombo, onPress: @escaping @MainActor () -> Void,
                  onRelease: @escaping @MainActor () -> Void) -> HotKeyRegistration? { Registration() }
}
