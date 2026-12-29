import Foundation
import GlideTestSupport
import Security
import XCTest
@testable import Glide
@testable import GlideCore

/// A Keychain in memory. The real one is never asked.
final class AgentKeychain {
    private(set) var items: [String: Data] = [:]
    var refusesChanges = false
    var isLocked = false

    private func key(_ query: CFDictionary) -> String {
        let query = query as! [String: Any]
        return "\(query[kSecAttrService as String] ?? "")/\(query[kSecAttrAccount as String] ?? "")"
    }

    var calls: SecItemCalls {
        SecItemCalls(
            copyMatching: { query, result in
                guard !self.isLocked else { return errSecInteractionNotAllowed }
                guard let data = self.items[self.key(query)] else { return errSecItemNotFound }
                result?.pointee = data as CFData
                return errSecSuccess
            },
            add: { query in
                guard !self.refusesChanges, !self.isLocked else { return errSecInteractionNotAllowed }
                self.items[self.key(query)] = (query as! [String: Any])[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { query, value in
                guard !self.refusesChanges, !self.isLocked else { return errSecInteractionNotAllowed }
                guard self.items[self.key(query)] != nil else { return errSecItemNotFound }
                self.items[self.key(query)] = (value as! [String: Any])[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { query in
                guard !self.refusesChanges, !self.isLocked else { return errSecInteractionNotAllowed }
                return self.items.removeValue(forKey: self.key(query)) == nil ? errSecItemNotFound : errSecSuccess
            })
    }
}

/// The consents of agents in the app's real stores: files, a Keychain in memory, and the settings with their markers.
/// A "restart" reads everything again the way the app does at launch.
@MainActor
final class MCPAccessStoreTests: XCTestCase {
    private struct Launch {
        let access: MCPAccess
        let settings: AppSettings
        let monitor: SettingsSaveMonitor
        let status: SettingsSaveStatus
    }

    private var disk: FakeSettingsDisk!
    private var keychain: AgentKeychain!

    override func setUpWithError() throws {
        usePolishInterface()
        disk = try FakeSettingsDisk()
        keychain = AgentKeychain()
    }

    override func tearDown() { disk.cleanup() }

    private func launch(savesFiles: Bool = true, savesMarkers: Bool = true) -> Launch {
        let real = PrivacyMarkerStore(folder: disk.folder)
        let markers = savesMarkers ? real : PrivacyMarkerStore(folder: disk.folder, writeAtomically: { _, _ in false })
        let result = PrivacyMarkers.applyAtLaunch(store: disk, domain: disk.domain, fileURL: disk.plistURL, markerStore: real)
        let status = SettingsSaveStatus()
        let monitor = SettingsSaveMonitor(domain: disk.domain, plistURL: disk.plistURL, store: disk, markerStore: markers, status: status,
                                          launchResult: result, trackedDefaults: disk.trackedDefaults, clock: FakeSettingsSaveClock())
        disk.trackedDefaults.setWriteHandler { [weak monitor] key, value in MainActor.assumeIsolated { monitor?.recordIntent(key: key, value: value) } }
        let settings = AppSettings(defaults: disk.trackedDefaults, preferredLanguages: ["pl-PL"])
        settings.privacyMarkerHandler = monitor
        let store = MCPAccessStore(folder: disk.folder, settings: settings, calls: keychain.calls,
                                   writeFile: savesFiles ? PrivacyMarkerStore.writeVerified : { _, _ in false })
        return Launch(access: MCPAccess(storage: store), settings: settings, monitor: monitor, status: status)
    }

    /// The process ends. macOS keeps in memory only what reached its file, when `losesSettings`.
    private func end(_ launch: Launch, losesSettings: Bool) throws {
        launch.monitor.stop()
        disk.trackedDefaults.setWriteHandler(nil)
        disk.trackedDefaults.clearAllPrivacyOverlays()
        guard losesSettings else { return }
        disk.defaults.removePersistentDomain(forName: disk.domain)
        for (key, value) in SettingsFile.read(disk.plistURL).values ?? [:] { disk.defaults.set(value, forKey: key) }
    }

    private func open(_ access: MCPAccess, _ made: (id: UUID, secret: String)) -> UUID {
        let channel = UUID()
        access.open(channel, name: "T3", connectionID: made.id.uuidString, secret: made.secret)
        return channel
    }

    private func approved(_ access: MCPAccess, _ grants: Set<MCPGrant>, projects: MCPProjects? = nil) throws -> (id: UUID, secret: String) {
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: projects))
        XCTAssertTrue(access.approve(open(access, made), grants: grants))
        return made
    }

    private func grants(_ access: MCPAccess, _ made: (id: UUID, secret: String)) -> Set<MCPGrant> {
        if case .paired(let grants) = access.standing(of: open(access, made)) { grants } else { [] }
    }

    func testAConsentSurvivesARestartAndLeavesNoBlock() throws {
        let first = launch()
        XCTAssertNil(first.access.problem)
        let made = try approved(first.access, [.shelf])
        XCTAssertFalse(first.settings.mcpAccessBlocked)
        XCTAssertEqual(PrivacyMarkerStore(folder: disk.folder).load(), .missing)
        try end(first, losesSettings: true)
        let second = launch()
        XCTAssertNil(second.access.problem)
        XCTAssertEqual(grants(second.access, made), [.shelf])
        second.monitor.stop()

        let registry = disk.folder.appendingPathComponent(MCPAccessStore.registryName)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: registry.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(try String(contentsOf: registry, encoding: .utf8).contains(made.secret))
        XCTAssertEqual(Set(keychain.items.keys), ["app.hyperglide.mac.mcp/registry", "app.hyperglide.mac.mcp/connection.\(made.id.uuidString)"])
    }

    func testAConsentTakenBackStaysAwayWhicheverStoreFails() throws {
        for projects: MCPProjects? in [nil, .all] { try checkFailures(projects) }
    }

    private func checkFailures(_ projects: MCPProjects?) throws {
        enum Failure: String, CaseIterable { case none, registry, keychain, marker, settings, registryAndMarker, keychainAndMarker, registryAndKeychain, settingsAndMarker }
        for failure in Failure.allCases {
            for losesSettings in [false, true] {
                for disconnects in [false, true] {
                    let name = "\(failure) loses:\(losesSettings) disconnects:\(disconnects)"
                    disk.cleanup()
                    disk = try FakeSettingsDisk()
                    keychain = AgentKeychain()
                    let before = launch()
                    let made = try approved(before.access, [.shelf, .skills], projects: projects)
                    try disk.flushToDisk()
                    try end(before, losesSettings: false)

                    let failsFiles = [.registry, .registryAndMarker, .registryAndKeychain].contains(failure)
                    let failsMarkers = [.marker, .registryAndMarker, .keychainAndMarker, .settingsAndMarker].contains(failure)
                    let now = launch(savesFiles: !failsFiles, savesMarkers: !failsMarkers)
                    let channel = open(now.access, made)
                    XCTAssertNotNil(now.access.ticket(for: [.shelf], on: channel), name)
                    keychain.refusesChanges = [.keychain, .keychainAndMarker, .registryAndKeychain].contains(failure)
                    disk.refusesMemoryWrites = [.settings, .settingsAndMarker].contains(failure)
                    let isSaved = disconnects ? now.access.disconnect(.permanent(made.id)) : now.access.set(.shelf, false, for: .permanent(made.id))
                    XCTAssertNil(now.access.ticket(for: [.shelf], on: channel), "\(name): at once")
                    let mustFail = failsFiles || keychain.refusesChanges
                    XCTAssertEqual(isSaved, !mustFail, name)
                    XCTAssertEqual(now.access.ticket(for: [.skills], on: channel) != nil, !mustFail && !disconnects, name)
                    if mustFail { XCTAssertTrue(now.settings.mcpAccessBlocked, name) }
                    if failsMarkers, mustFail { XCTAssertEqual(now.status.issue, .markerSaveFailed, name) }

                    try end(now, losesSettings: losesSettings)
                    keychain.refusesChanges = false
                    disk.refusesMemoryWrites = false
                    for start in 1...2 {
                        let later = launch()
                        XCTAssertFalse(grants(later.access, made).contains(.shelf), "\(name), start \(start)")
                        if disconnects, projects == .all {
                            XCTAssertEqual(later.access.standing(of: open(later.access, made)), .disconnected, name)
                        }
                        if mustFail {
                            XCTAssertEqual(grants(later.access, made), [], "\(name), start \(start)")
                            XCTAssertEqual(later.access.problem, .unconfirmed, name)
                            XCTAssertTrue(later.settings.mcpAccessBlocked, name)
                        }
                        try end(later, losesSettings: losesSettings)
                    }
                }
            }
        }
    }

    func testADamagedMarkersFileOrALockedKeychainAllowsNothingUntilApprovedAgain() throws {
        let first = launch()
        let made = try approved(first.access, [.shelf])
        try disk.flushToDisk()
        try end(first, losesSettings: false)

        let markers = PrivacyMarkerStore(folder: disk.folder)
        try Data("{".utf8).write(to: markers.url)
        let damaged = launch()
        XCTAssertTrue(damaged.settings.mcpAccessBlocked)
        XCTAssertEqual(damaged.access.problem, .unconfirmed)
        XCTAssertEqual(grants(damaged.access, made), [])
        XCTAssertTrue(damaged.access.approve(open(damaged.access, made), grants: [.skills]))
        XCTAssertFalse(damaged.settings.mcpAccessBlocked)
        guard case .readable(let entries) = markers.load() else { return XCTFail("the other protections were lost") }
        XCTAssertEqual(entries.count, 8)
        XCTAssertFalse(entries.contains { $0.setting == "mcpAccessBlocked" })
        try disk.flushToDisk()
        try end(damaged, losesSettings: true)

        let after = launch()
        XCTAssertEqual(grants(after.access, made), [.skills])
        try end(after, losesSettings: false)

        keychain.isLocked = true
        let locked = launch()
        XCTAssertEqual(locked.access.problem, .unavailable)
        try end(locked, losesSettings: true)
        keychain.isLocked = false
        let unlocked = launch()
        XCTAssertEqual(grants(unlocked.access, made), [], "readable again isn't approved again")
        unlocked.monitor.stop()
    }

    func testEntryReminderOnDiskContainsOnlyPublicIDsAndConfersNothing() throws {
        let first = launch()
        let id = UUID()
        XCTAssertTrue(first.access.saveT3Entries([id], replacing: []))
        let data = try Data(contentsOf: disk.folder.appendingPathComponent("mcp-t3-entries.json"))
        XCTAssertEqual(try JSONDecoder().decode([UUID].self, from: data), [id])
        try end(first, losesSettings: true)
        let next = launch()
        XCTAssertEqual(next.access.t3Entries, [id])
        XCTAssertTrue(next.access.connections.isEmpty)
        XCTAssertTrue(keychain.items.isEmpty)
        XCTAssertTrue(next.access.saveT3Entries([], replacing: [id]))
        try end(next, losesSettings: true)
        let last = launch()
        XCTAssertEqual(last.access.t3Entries, [])
        last.monitor.stop()
    }

    func testT3SurvivesALockedKeychainButNotDamagedMarkers() throws {
        let first = launch()
        let made = try approved(first.access, [.skills], projects: .all)
        try disk.flushToDisk()
        try end(first, losesSettings: false)
        keychain.isLocked = true
        let locked = launch()
        XCTAssertEqual(locked.access.problem, .unavailable)
        XCTAssertFalse(locked.settings.mcpAccessBlocked)
        XCTAssertFalse(locked.access.saveAgain())
        try end(locked, losesSettings: true)
        keychain.isLocked = false
        let retry = launch()
        XCTAssertEqual(retry.access.problem, .reapprove)
        XCTAssertEqual(retry.access.standing(of: open(retry.access, made)), .unpaired)
        XCTAssertTrue(retry.access.approve(open(retry.access, made), grants: [.shelf]))
        try end(retry, losesSettings: true)
        let recovered = launch()
        XCTAssertEqual(grants(recovered.access, made), [.shelf])
        try end(recovered, losesSettings: false)
        try Data("{".utf8).write(to: PrivacyMarkerStore(folder: disk.folder).url)
        let damaged = launch()
        XCTAssertEqual(damaged.access.problem, .unconfirmed)
        XCTAssertEqual(damaged.access.standing(of: open(damaged.access, made)), .disconnected)
        damaged.monitor.stop()
    }

    func testMarkerDamageAfterOpeningAChannelBlocksAllConsents() throws {
        let current = launch()
        let made = try approved(current.access, [.shelf])
        let channel = UUID()
        current.access.open(channel, name: "Test", connectionID: "test", secret: nil)
        try Data("{".utf8).write(to: PrivacyMarkerStore(folder: disk.folder).url)
        XCTAssertFalse(current.access.approve(channel, grants: [.shelf]))
        XCTAssertEqual(grants(current.access, made), [])
        XCTAssertNil(current.access.ticket(for: [], on: channel))
        try end(current, losesSettings: true)
        let next = launch()
        XCTAssertEqual(grants(next.access, made), [])
        next.monitor.stop()
    }

    func testReloadCannotRepairAwayDamageWhileAPairingCardIsOpen() throws {
        let first = launch()
        let made = try approved(first.access, [.shelf])
        try end(first, losesSettings: true)
        keychain.isLocked = true
        let current = launch()
        XCTAssertEqual(current.access.problem, .unavailable)
        keychain.isLocked = false
        let channel = UUID()
        current.access.open(channel, name: "Test", connectionID: "test", secret: nil)
        let markers = PrivacyMarkerStore(folder: disk.folder)
        try Data("{".utf8).write(to: markers.url)
        XCTAssertEqual(markers.load(), .damaged)
        XCTAssertFalse(current.access.approve(channel, grants: [.shelf]))
        XCTAssertNil(current.access.ticket(for: [.shelf], on: channel))
        try end(current, losesSettings: true)
        let next = launch()
        XCTAssertEqual(grants(next.access, made), [])
        next.monitor.stop()
    }

    func testDisconnectWithDamagedMarkersRevokesTheSecretAcrossRestart() throws {
        let current = launch()
        let made = try approved(current.access, [.skills])
        try Data("{".utf8).write(to: PrivacyMarkerStore(folder: disk.folder).url)
        XCTAssertFalse(current.access.disconnect(.permanent(made.id)))
        XCTAssertTrue(current.settings.mcpAccessBlocked)
        XCTAssertNil(keychain.items["app.hyperglide.mac.mcp/connection.\(made.id.uuidString)"])
        try end(current, losesSettings: true)
        let next = launch()
        XCTAssertEqual(next.access.standing(of: open(next.access, made)), .disconnected)
        XCTAssertTrue(next.access.connections.isEmpty)
        next.monitor.stop()
    }

    func testTheBlockIsOneOfTheControlledPrivacySettings() {
        XCTAssertTrue(ControlledSettings.keys.contains("mcpAccessBlocked"))
        XCTAssertEqual(AppSettings.strictPrivacy["mcpAccessBlocked"] as? Bool, true)
        XCTAssertTrue(PrivacyMarkers.isMilderPrivacyValue(key: "mcpAccessBlocked", value: false, diskValues: nil, memoryValues: [:]))
        XCTAssertFalse(PrivacyMarkers.isMilderPrivacyValue(key: "mcpAccessBlocked", value: true, diskValues: nil, memoryValues: [:]))
        let draft = AppSettings(defaults: nil)
        draft.setMCPAccessBlocked(true)
        XCTAssertFalse(draft.mcpAccessBlocked, "a draft in memory changes nothing")
    }
}
