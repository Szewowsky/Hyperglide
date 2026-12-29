import CryptoKit
import XCTest
@testable import GlideCore

/// The registry as build 42 (750bdc8b) reads and writes it: its fields, its check of the seal and nothing about tasks.
private struct Build42Registry: Codable {
    enum Grant: String, Codable { case shelf, skills, recording }
    struct Permanent: Codable {
        let id: UUID
        let name: String
        let isApproved: Bool
        let grants: [Grant]
        var folder: MCPFolder?
        var projects: MCPProjects?
    }
    struct Profile: Codable {
        let id: String
        let name: String?
        let lastGrants: [Grant]
    }
    var revision: Int
    let permanent: [Permanent]
    let profiles: [Profile]

    var isValid: Bool {
        revision > 0 && permanent.allSatisfy { ($0.isApproved || $0.grants.isEmpty) && ($0.folder == nil || $0.grants.contains(.shelf)) }
            && Set(permanent.map(\.id)).count == permanent.count && Set(profiles.map(\.id)).count == profiles.count
    }

    /// nil where build 42 takes every access back for good: nothing readable, or not under its seal.
    static func read(_ storage: MCPTestStorage) -> Build42Registry? {
        guard !storage.isBlocked, let data = storage[.registry], let saved = try? JSONDecoder().decode(Self.self, from: data), saved.isValid,
              storage[.seal] == seal(saved.revision, data) else { return nil }
        return saved
    }

    /// As after any change made in build 42.
    func save(to storage: MCPTestStorage) {
        var next = self
        next.revision += 1
        let data = MCPJSON.line(next)
        storage[.registry] = data
        storage[.seal] = Self.seal(next.revision, data)
    }

    static func seal(_ revision: Int, _ data: Data) -> Data {
        Data("\(revision) \(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())".utf8)
    }
}

/// The consents themselves: what they allow, and what is left of them when a store fails or the app is killed.
final class MCPAccessTests: XCTestCase {
    private static let combinations: [Set<MCPGrant>] = (0..<8).map { bits in
        Set(MCPGrant.ordinary.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element))
    }

    private func open(_ access: MCPAccess, id: String? = "wspolne-id", secret: String? = nil) -> UUID {
        let channel = UUID()
        access.open(channel, name: "Klient testowy", connectionID: id, secret: secret)
        return channel
    }

    /// An approved permanent connection and an open channel of it.
    private func permanent(_ access: MCPAccess, _ grants: Set<MCPGrant>,
                           name: String = "T3 Code", projects: MCPProjects? = nil) throws -> (id: UUID, secret: String, channel: UUID) {
        let made = try XCTUnwrap(access.addPermanent(name: name, projects: projects))
        let channel = open(access, id: made.id.uuidString, secret: made.secret)
        XCTAssertEqual(access.standing(of: channel), .unpaired, "a secret alone is no consent")
        XCTAssertTrue(access.approve(channel, grants: grants))
        return (made.id, made.secret, channel)
    }

    private func allowed(_ access: MCPAccess, _ channel: UUID) -> Set<MCPGrant> {
        Set(MCPGrant.allCases.filter { access.ticket(for: [$0], on: channel) != nil })
    }

    // MARK: In memory

    func testEveryCombinationAllowsExactlyItselfAndNothingIsOnByDefault() throws {
        for grants in Self.combinations {
            let access = MCPAccess(storage: MCPTestStorage())
            let once = open(access), other = open(access)
            XCTAssertEqual(allowed(access, once), [])
            XCTAssertNil(access.ticket(for: [], on: once), "not even paired")
            XCTAssertTrue(access.approve(once, grants: grants))
            let always = try permanent(access, grants).channel
            for channel in [once, always] {
                XCTAssertEqual(allowed(access, channel), grants)
                XCTAssertNotNil(access.ticket(for: grants, on: channel))
                for more in Self.combinations where !more.isSubset(of: grants) { XCTAssertNil(access.ticket(for: more, on: channel)) }
            }
            XCTAssertEqual(access.standing(of: other), .unpaired, "the same name and id")
            XCTAssertEqual(allowed(access, other), [])
        }
    }

    func testTakingOneBackWorksAtOnceAndGivingItAgainIsAnotherConsent() throws {
        let access = MCPAccess(storage: MCPTestStorage())
        let once = open(access)
        XCTAssertTrue(access.approve(once, grants: Set(MCPGrant.ordinary)))
        let always = try permanent(access, Set(MCPGrant.ordinary))
        for (channel, id) in [(once, MCPConnection.ID.channel(once)), (always.channel, .permanent(always.id))] {
            let shelf = try XCTUnwrap(access.ticket(for: [.shelf], on: channel)), both = try XCTUnwrap(access.ticket(for: [.shelf, .skills], on: channel))
            let skills = try XCTUnwrap(access.ticket(for: [.skills], on: channel))
            XCTAssertTrue(access.set(.shelf, false, for: id))
            XCTAssertFalse(access.isValid(shelf))
            XCTAssertFalse(access.isValid(both))
            XCTAssertTrue(access.isValid(skills), "the others stay")
            XCTAssertEqual(allowed(access, channel), [.skills, .recording])
            XCTAssertTrue(access.set(.shelf, true, for: id))
            XCTAssertEqual(allowed(access, channel), Set(MCPGrant.ordinary))
            XCTAssertFalse(access.isValid(shelf), "work from before doesn't go on")
            XCTAssertTrue(access.disconnect(id))
            XCTAssertFalse(access.isValid(skills))
            XCTAssertEqual(access.standing(of: channel), .disconnected)
            XCTAssertFalse(access.approve(channel, grants: [.shelf]), "final for this channel")
        }
        XCTAssertTrue(access.connections.isEmpty)
    }

    func testAnUnapprovedConnectionCannotBeSwitchedOnFromTheList() throws {
        let access = MCPAccess(storage: MCPTestStorage())
        let waiting = open(access)
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code"))
        let channel = open(access, id: made.id.uuidString, secret: made.secret)
        access.set(.shelf, true, for: .channel(waiting))
        access.set(.shelf, true, for: .permanent(made.id))
        XCTAssertEqual(allowed(access, waiting), [])
        XCTAssertEqual(allowed(access, channel), [])
    }

    /// The rule belongs to the consents, not to the windows: it holds when giving, when loading and on every call.
    func testTasksAreOnlyForTheConnectionWithT3AlsoWhenTheRegistrySaysOtherwise() throws {
        let storage = MCPTestStorage()
        let access = MCPAccess(storage: storage)
        let once = open(access)
        XCTAssertTrue(access.approve(once, grants: [.shelf, .tasks]))
        XCTAssertFalse(access.set(.tasks, true, for: .channel(once)))
        XCTAssertEqual(allowed(access, once), [.shelf])
        for (name, projects) in [("T3 Code", nil), ("Codex", .all), ("Inny", nil)] as [(String, MCPProjects?)] {
            let other = try permanent(access, [.shelf, .tasks], name: name, projects: projects)
            XCTAssertFalse(access.set(.tasks, true, for: .permanent(other.id)), name)
            XCTAssertEqual(allowed(access, other.channel), [.shelf], name)
            XCTAssertTrue(access.disconnect(.permanent(other.id)))
        }
        let t3 = try permanent(access, [.tasks], projects: .all)
        XCTAssertEqual(allowed(access, t3.channel), [.tasks])

        // A valid seal under another name.
        let edited = Data(storage.registry.replacingOccurrences(of: "T3 Code", with: "Codex").utf8)
        let revision = try XCTUnwrap(storage[.seal].map { String(decoding: $0, as: UTF8.self) }?.split(separator: " ").first)
        storage[.registry] = edited
        storage[.seal] = Build42Registry.seal(try XCTUnwrap(Int(revision)), edited)
        let later = MCPAccess(storage: storage)
        XCTAssertNil(later.problem)
        XCTAssertEqual(later.connections.first { $0.id == .permanent(t3.id) }?.name, "Codex")
        XCTAssertEqual(later.connections.first { $0.id == .permanent(t3.id) }?.grants, [])
        XCTAssertEqual(allowed(later, open(later, id: t3.id.uuidString, secret: t3.secret)), [])
    }

    /// 42, this version, 42 and this version again. The older one must be able to read everything, or it blocks every connection.
    func testGoingBackToBuild42LosesOnlyTasksAndOnlyOnceItSaves() throws {
        let storage = MCPTestStorage()
        var access = MCPAccess(storage: storage)
        let t3 = try permanent(access, [.shelf, .skills], projects: .all), codex = try permanent(access, [.shelf], name: "Codex")
        let once = open(access)
        XCTAssertTrue(access.approve(once, grants: [.skills]))
        access.close(once)
        try XCTUnwrap(Build42Registry.read(storage)).save(to: storage)

        func start(_ expected: Set<MCPGrant>, _ step: String) throws {
            access = MCPAccess(storage: storage)
            XCTAssertNil(access.problem, step)
            XCTAssertFalse(storage.isBlocked, step)
            XCTAssertEqual(access.connections.count, 3, step)
            XCTAssertEqual(allowed(access, open(access, id: t3.id.uuidString, secret: t3.secret)), expected, step)
            XCTAssertEqual(allowed(access, open(access, id: codex.id.uuidString, secret: codex.secret)), [.shelf], step)
            XCTAssertEqual(access.lastGrants(of: open(access)), [.skills], step)
        }
        func older(_ step: String) throws -> Build42Registry {
            let old = try XCTUnwrap(Build42Registry.read(storage), step)
            XCTAssertEqual(old.permanent.first { $0.id == t3.id }?.grants, [.shelf, .skills], step)
            XCTAssertEqual(old.permanent.first { $0.id == codex.id }?.grants, [.shelf], step)
            XCTAssertEqual(old.permanent.filter(\.isApproved).count, 2, step)
            XCTAssertEqual(old.profiles.map(\.lastGrants), [[.skills]], step)
            return old
        }
        try start([.shelf, .skills], "after 42")
        for round in 1...2 {
            XCTAssertTrue(access.set(.tasks, true, for: .permanent(t3.id)))
            _ = try older("42 only started, \(round)")
            try start([.shelf, .skills, .tasks], "42 saved nothing, \(round)")
            try older("42 saves, \(round)").save(to: storage)
            try start([.shelf, .skills], "42 saved, \(round)")
        }
        // Turned off, there is no trace of it, and one in the old place counts for nothing.
        XCTAssertFalse(storage.registry.contains("tasks"))
        let edited = Data(storage.registry.replacingOccurrences(of: #"["shelf","skills"]"#, with: #"["shelf","skills","tasks"]"#).utf8)
        let revision = try XCTUnwrap(Build42Registry.read(storage)).revision
        storage[.registry] = edited
        storage[.seal] = Build42Registry.seal(revision, edited)
        try start([.shelf, .skills], "among the others")
    }

    /// Going back with an older copy of the data: the Keychain isn't in the copy, and its seal is of the registry of today.
    func testBuild42ReadsTheRegistryOfTodayAndNotAnOlderCopy() throws {
        let storage = MCPTestStorage(), access = MCPAccess(storage: storage)
        let t3 = try permanent(access, [.shelf], projects: .all)
        let copy = try XCTUnwrap(storage[.registry])
        XCTAssertNotNil(Build42Registry.read(storage))
        XCTAssertTrue(access.set(.tasks, true, for: .permanent(t3.id)))
        let today = try XCTUnwrap(storage[.registry])
        XCTAssertEqual(Build42Registry.read(storage)?.permanent.map(\.grants), [[.shelf]])
        storage[.registry] = copy
        XCTAssertNil(Build42Registry.read(storage), "every connection would have to be made again")
        storage[.registry] = today
        XCTAssertNotNil(Build42Registry.read(storage))
    }

    // MARK: Restart

    func testAProfileAndMarkersFromElsewhereCannotEstablishAccess() throws {
        let original = MCPTestStorage()
        let access = MCPAccess(storage: original)
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .all))
        XCTAssertTrue(access.approve(open(access, id: made.id.uuidString, secret: made.secret), grants: [.skills]))
        for blocked in [true, false] {
            let other = MCPTestStorage()
            other.setBlocked(blocked)
            other[.registry] = original[.registry]
            let fresh = MCPAccess(storage: other)
            XCTAssertEqual(fresh.standing(of: open(fresh, id: made.id.uuidString, secret: made.secret)), .disconnected)
            XCTAssertEqual(fresh.standing(of: open(fresh, id: made.id.uuidString)), .unpaired)
            XCTAssertTrue(fresh.connections.isEmpty)
        }
    }

    func testAOneTimeConnectionLeavesOnlyAReminder() throws {
        let storage = MCPTestStorage()
        var access = MCPAccess(storage: storage)
        let channel = open(access)
        XCTAssertEqual(access.lastGrants(of: channel), [])
        XCTAssertTrue(access.approve(channel, grants: [.shelf, .skills]))
        XCTAssertTrue(access.set(.skills, false, for: .channel(channel)))
        access.close(channel)
        XCTAssertNil(access.ticket(for: [], on: channel))

        for _ in 0..<2 {
            let next = open(access)
            XCTAssertEqual(access.standing(of: next), .unpaired)
            XCTAssertEqual(access.lastGrants(of: next), [.shelf], "what was taken back isn't even suggested")
            XCTAssertEqual(access.connections.map(\.id), [.profile("wspolne-id")])
            XCTAssertEqual(access.connections.first?.isApproved, false)
            XCTAssertEqual(access.connections.first?.grants, [])
            access.close(next)
            access = MCPAccess(storage: storage)
            XCTAssertNil(access.problem)
        }
        XCTAssertTrue(access.disconnect(.profile("wspolne-id")))
        XCTAssertFalse(storage.registry.contains("wspolne-id"))
    }

    func testClosingTheRemainingSessionKeepsItsProfileAfterDisconnectingACopy() throws {
        let storage = MCPTestStorage(), access = MCPAccess(storage: storage)
        let first = open(access), copy = open(access)
        XCTAssertTrue(access.approve(first, grants: [.shelf]))
        XCTAssertTrue(access.approve(copy, grants: []))
        XCTAssertTrue(access.disconnect(.channel(copy)))
        XCTAssertEqual(allowed(access, first), [.shelf])
        access.close(first)
        let restarted = MCPAccess(storage: storage)
        XCTAssertEqual(restarted.connections.map(\.id), [.profile("wspolne-id")])
        let next = open(restarted)
        XCTAssertEqual(restarted.lastGrants(of: next), [.shelf])
        XCTAssertEqual(restarted.standing(of: next), .unpaired)
    }

    func testPermanentIDCutsOffOnlyItsOwnChannelsIncludingThoseOpenedDuringSave() throws {
        let storage = MCPTestStorage(), access = MCPAccess(storage: storage)
        let id = UUID(), old = open(access, id: id.uuidString.lowercased())
        let anonymous = open(access, id: nil), other = open(access, id: UUID().uuidString)
        for channel in [anonymous, other] { XCTAssertTrue(access.approve(channel, grants: [.shelf])) }

        // The user answers just before the registry save. Another channel opens between registry and seal.
        let during = UUID()
        storage.onWrite = {
            storage.onWrite = nil
            XCTAssertTrue(access.approve(old, grants: [.skills]))
            storage.onWrite = {
                if storage[.registry] != nil && storage.registry.contains(id.uuidString) {
                    storage.onWrite = nil
                    XCTAssertTrue(access.open(during, name: nil, connectionID: id.uuidString, secret: nil))
                }
            }
        }
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", id: id, projects: .all))
        storage.onWrite = nil
        for channel in [old, during] {
            XCTAssertEqual(access.standing(of: channel), .disconnected)
            XCTAssertFalse(access.approve(channel, grants: [.shelf]))
        }
        XCTAssertEqual(access.connections.count, 3)
        let authenticated = open(access, id: id.uuidString, secret: made.secret)
        let missing = open(access, id: id.uuidString)
        XCTAssertEqual(access.standing(of: missing), .missingSecret)
        XCTAssertTrue(access.approve(authenticated, grants: [.skills]))
        XCTAssertTrue(access.disconnect(.permanent(id)))
        for channel in [old, during, authenticated, missing] {
            XCTAssertEqual(access.standing(of: channel), .disconnected)
        }
        for channel in [anonymous, other] { XCTAssertEqual(allowed(access, channel), [.shelf]) }
    }

    func testFailedPermanentSaveDoesNotPromoteOneTimeAccess() throws {
        for failure in [MCPTestStorage.Store.secret, .registry, .seal] {
            let storage = MCPTestStorage(), access = MCPAccess(storage: storage)
            let id = UUID(), old = open(access, id: id.uuidString)
            XCTAssertTrue(access.approve(old, grants: [.shelf]))
            let ticket = try XCTUnwrap(access.ticket(for: [.shelf], on: old))
            storage.refuse([failure])
            XCTAssertNil(access.addPermanent(name: "T3 Code", id: id, projects: .all))
            XCTAssertNil(storage[.secret(id)])
            XCTAssertFalse(access.connections.contains { $0.id == .permanent(id) })
            XCTAssertEqual(access.isValid(ticket), failure == .secret)
            XCTAssertEqual(access.problem, failure == .secret ? nil : .notSaved)
        }
    }

    func testAPermanentConnectionComesBackOnlyWithItsSecret() throws {
        let storage = MCPTestStorage()
        var access = MCPAccess(storage: storage)
        let made = try permanent(access, [.shelf, .recording])
        XCTAssertTrue(access.set(.recording, false, for: .permanent(made.id)))
        access = MCPAccess(storage: storage)
        XCTAssertNil(access.problem)
        XCTAssertEqual(allowed(access, open(access, id: made.id.uuidString, secret: made.secret)), [.shelf])
        XCTAssertEqual(access.standing(of: open(access, id: made.id.uuidString)), .missingSecret, "the public id gives nothing")
        for (id, secret) in [(made.id.uuidString, "wrong"), (made.id.uuidString, ""), (UUID().uuidString, made.secret), ("x", made.secret)] {
            XCTAssertEqual(access.standing(of: open(access, id: id, secret: secret)), .disconnected)
        }
        XCTAssertEqual(access.standing(of: open(access, id: nil, secret: made.secret)), .disconnected)
        XCTAssertFalse(storage.registry.contains(made.secret))

        storage.hide([.secret])
        XCTAssertFalse(access.open(UUID(), name: "test", connectionID: made.id.uuidString, secret: made.secret))
        storage.hide([])
        XCTAssertTrue(access.disconnect(.permanent(made.id)))
        XCTAssertNil(storage[.secret(made.id)])
        for access in [access, MCPAccess(storage: storage)] {
            XCTAssertEqual(access.standing(of: open(access, id: made.id.uuidString, secret: made.secret)), .disconnected)
        }
    }

    func testAnUnavailableRegistryOrSealIsRetriedWithoutForgettingConnectionsOrRestoringAccess() throws {
        for projects: MCPProjects? in [nil, .all] {
            for store in [MCPTestStorage.Store.registry, .seal] {
                for restart in [false, true] {
                    let storage = MCPTestStorage()
                    let made = try permanent(MCPAccess(storage: storage), [.shelf], projects: projects)
                    let registry = storage[.registry], seal = storage[.seal], secret = storage[.secret(made.id)]
                    storage.hide([store])
                    var access = MCPAccess(storage: storage)
                    XCTAssertFalse(access.open(UUID(), name: "test", connectionID: made.id.uuidString, secret: made.secret))
                    XCTAssertFalse(access.saveAgain())
                    XCTAssertTrue(access.connections.isEmpty)
                    XCTAssertEqual(storage[.registry], registry)
                    XCTAssertEqual(storage[.seal], seal)
                    storage.hide([])
                    if restart { access = MCPAccess(storage: storage) }
                    XCTAssertTrue(access.saveAgain())
                    let channel = open(access, id: made.id.uuidString, secret: made.secret)
                    XCTAssertEqual(access.standing(of: channel), .unpaired)
                    XCTAssertEqual(access.permanentName(of: channel), "T3 Code")
                    XCTAssertTrue(storage[.secret(made.id)] == secret)
                    XCTAssertTrue(access.approve(channel, grants: [.skills]))
                    XCTAssertEqual(allowed(access, channel), [.skills])
                }
            }
        }
    }

    func testInterruptedT3DisconnectWinsEvenWhenAStoreIsTemporarilyUnavailable() throws {
        for store in [MCPTestStorage.Store.registry, .seal] {
            for steps in 1...5 {
                let storage = MCPTestStorage()
                var access = MCPAccess(storage: storage)
                let made = try permanent(access, [.shelf], projects: .all)
                storage.kill(after: steps)
                access.disconnect(.permanent(made.id))
                storage.kill(after: nil)
                storage.hide([store])
                access = MCPAccess(storage: storage)
                XCTAssertFalse(access.saveAgain())
                storage.hide([])
                if !access.saveAgain() {
                    XCTAssertEqual(access.problem, .unconfirmed)
                    XCTAssertTrue(access.saveAgain())
                }
                for app in [access, MCPAccess(storage: storage)] {
                    XCTAssertEqual(app.standing(of: open(app, id: made.id.uuidString, secret: made.secret)), .disconnected)
                }
            }
        }
    }

    func testT3KeyReadWriteAndDeletionFailures() throws {
        let storage = MCPTestStorage()
        let access = MCPAccess(storage: storage)
        storage.refuse([.secret])
        XCTAssertNil(access.addPermanent(name: "T3 Code", projects: .all))
        XCTAssertTrue(access.connections.isEmpty)
        storage.refuse([])
        let made = try permanent(access, [.shelf], projects: .all)
        storage.hide([.secret])
        XCTAssertFalse(access.open(UUID(), name: "T3", connectionID: made.id.uuidString, secret: made.secret))
        storage.hide([])
        XCTAssertEqual(allowed(access, open(access, id: made.id.uuidString, secret: made.secret)), [.shelf])
        storage.refuse([.secret])
        XCTAssertFalse(access.disconnect(.permanent(made.id)))
        storage.refuse([])
        XCTAssertTrue(access.saveAgain())
        XCTAssertNil(storage[.secret(made.id)])
    }

    func testFullCancellationHistoryStillLetsAnotherRequestStop() throws {
        var ledger = MCPRequestLedger()
        guard case .new(let old) = ledger.register(key: "first", tool: "start", arguments: .null),
              case .new(let next) = ledger.register(key: "second", tool: "start", arguments: .null) else { return XCTFail() }
        ledger.finish(old.id, MCPOutcome(state: .done))
        for i in 0..<MCPRequestLedger.limit {
            guard case .new = ledger.register(key: "cancel-\(i)", tool: "stop", arguments: .null, cancellationOf: old.id) else { return XCTFail() }
        }
        XCTAssertEqual(ledger.register(key: "stop", tool: "stop", arguments: .null, cancellationOf: next.id), .new(next))
    }

    func testFirstStartWritesNothingAndReportsNothing() {
        let storage = MCPTestStorage()
        XCTAssertNil(MCPAccess(storage: storage).problem)
        XCTAssertEqual(storage.log, [])
    }

    // MARK: Stores that fail

    /// Every set of stores that refuse a change, except the one with nowhere left to write.
    private static let failures: [Set<MCPTestStorage.Store>] = (0..<16).map { bits in
        Set(MCPTestStorage.Store.allCases.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element))
    }.filter { !$0.isSuperset(of: [.block, .registry, .seal]) }

    func testWhatIsTakenBackStaysTakenBackWhateverFails() throws {
        for projects: MCPProjects? in [nil, .all] { try whatIsTakenBackStaysTakenBackWhateverFails(projects) }
    }

    private func whatIsTakenBackStaysTakenBackWhateverFails(_ projects: MCPProjects?) throws {
        for failing in Self.failures {
            for disconnects in [false, true] {
                let name = "\(failing.map(\.rawValue).sorted()) \(disconnects ? "disconnect" : "one consent")"
                let storage = MCPTestStorage()
                var access = MCPAccess(storage: storage)
                let made = try permanent(access, [.shelf, .skills], projects: projects), other = try permanent(access, [.shelf], name: "Codex")
                let once = open(access)
                XCTAssertTrue(access.approve(once, grants: [.shelf]))
                let ticket = try XCTUnwrap(access.ticket(for: [.shelf], on: made.channel))

                storage.refuse(failing)
                let isSaved = disconnects ? access.disconnect(.permanent(made.id)) : access.set(.shelf, false, for: .permanent(made.id))
                XCTAssertFalse(access.isValid(ticket), name)
                XCTAssertFalse(allowed(access, made.channel).contains(.shelf), name)
                let mustFail = !failing.isDisjoint(with: disconnects ? [.registry, .seal, .secret] : [.registry, .seal])
                XCTAssertEqual(isSaved, !mustFail, name)
                XCTAssertEqual(access.problem, mustFail ? .notSaved : nil, name)
                // An uncertain save takes everyone's access, of both kinds.
                XCTAssertEqual(allowed(access, other.channel), mustFail ? [] : [.shelf], name)
                XCTAssertEqual(allowed(access, once), mustFail ? [] : [.shelf], name)

                // A secret that is still there opens nothing without its record, so then the block isn't needed.
                let isBlockedLater = mustFail && (!failing.isDisjoint(with: [.registry, .seal]) || !failing.contains(.block))
                // Twice: the first start must not repair anything into an old consent.
                for start in 1...2 {
                    storage.refuse(start == 1 ? failing : [])
                    access = MCPAccess(storage: storage)
                    let again = open(access, id: made.id.uuidString, secret: made.secret)
                    if disconnects, projects == .all { XCTAssertEqual(access.standing(of: again), .disconnected, name) }
                    XCTAssertFalse(allowed(access, again).contains(.shelf), "\(name), start \(start)")
                    XCTAssertEqual(access.standing(of: open(access)), .unpaired, "\(name), start \(start)")
                    if isBlockedLater {
                        XCTAssertEqual(allowed(access, open(access, id: other.id.uuidString, secret: other.secret)), [], "\(name), start \(start)")
                        XCTAssertEqual(access.problem, .unconfirmed, name)
                    }
                }
            }
        }
    }

    // MARK: The shared folder

    /// Two real folders and nothing else on the disk.
    private func folders() throws -> (MCPFolder, MCPFolder) {
        let root = FileManager.default.temporaryDirectory.appending(path: "access-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        func make(_ name: String) throws -> MCPFolder {
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try MCPFolder.choose(folder, home: root.appending(path: "home"), data: root.appending(path: "data"))
        }
        return (try make("obrazy-a"), try make("obrazy-b"))
    }

    private func folder(_ access: MCPAccess, _ channel: UUID) -> MCPFolder? { access.ticket(for: [.shelf], withFolder: true, on: channel)?.folder }

    func testAFolderBelongsToOneConnectionAndToItsShelf() throws {
        let (first, second) = try folders()
        let access = MCPAccess(storage: MCPTestStorage())
        let once = open(access), other = open(access), waiting = open(access)
        XCTAssertTrue(access.approve(once, grants: [.shelf, .skills]))
        XCTAssertTrue(access.approve(other, grants: [.shelf]))
        let always = try permanent(access, [.shelf, .skills])
        XCTAssertFalse(access.share(first, with: .channel(waiting)), "not approved")
        for (channel, id) in [(once, MCPConnection.ID.channel(once)), (always.channel, .permanent(always.id))] {
            XCTAssertNil(folder(access, channel), "nothing is shared by default")
            XCTAssertTrue(access.share(first, with: id))
            XCTAssertEqual(folder(access, channel), first)
            XCTAssertNil(folder(access, other), "the same name and id")
            XCTAssertEqual(access.connections.first { $0.id == id }?.folder, first)

            let list = try XCTUnwrap(access.ticket(for: [.shelf], withFolder: true, on: channel))
            let text = try XCTUnwrap(access.ticket(for: [.shelf], on: channel))
            XCTAssertNil(text.folder, "a call that doesn't need the folder doesn't learn of it")
            XCTAssertTrue(access.share(second, with: id))
            XCTAssertFalse(access.isValid(list), "another folder is another consent")
            XCTAssertTrue(access.lostOnlyFolder(list))
            XCTAssertTrue(access.isValid(text))
            XCTAssertEqual(folder(access, channel), second)
            let again = try XCTUnwrap(access.ticket(for: [.shelf], withFolder: true, on: channel))
            XCTAssertTrue(access.share(second, with: id))
            XCTAssertFalse(access.isValid(again), "also the same folder shared again")
            XCTAssertTrue(access.stopSharingFolder(with: id))
            XCTAssertNil(folder(access, channel))
            XCTAssertTrue(access.isValid(text), "the Shelf stays")

            XCTAssertTrue(access.share(first, with: id))
            XCTAssertTrue(access.set(.skills, false, for: id))
            XCTAssertEqual(folder(access, channel), first)
            XCTAssertTrue(access.set(.shelf, false, for: id))
            XCTAssertFalse(access.share(first, with: id), "needs the Shelf")
            XCTAssertTrue(access.set(.shelf, true, for: id))
            XCTAssertNil(folder(access, channel), "gone with the Shelf, and has to be shared again")
        }
    }

    func testAFolderSurvivesARestartOnlyWithAPermanentConnection() throws {
        let (first, second) = try folders()
        let storage = MCPTestStorage()
        var access = MCPAccess(storage: storage)
        let once = open(access)
        XCTAssertTrue(access.approve(once, grants: [.shelf]))
        XCTAssertTrue(access.share(second, with: .channel(once)))
        XCTAssertFalse(storage.registry.contains("obrazy-b"), "a one-time connection leaves no path")
        let always = try permanent(access, [.shelf])
        XCTAssertTrue(access.share(first, with: .permanent(always.id)))
        access = MCPAccess(storage: storage)
        XCTAssertEqual(folder(access, open(access, id: always.id.uuidString, secret: always.secret)), first)
        XCTAssertNil(folder(access, open(access, id: always.id.uuidString)))

        // Another folder written into the registry by somebody else: nothing in it counts any more.
        storage[.registry] = Data(storage.registry.replacingOccurrences(of: "obrazy-a", with: "obrazy-b").utf8)
        access = MCPAccess(storage: storage)
        XCTAssertNil(folder(access, open(access, id: always.id.uuidString, secret: always.secret)))
        XCTAssertEqual(access.problem, .unconfirmed)
    }

    func testAFolderTakenBackStaysTakenBackWhateverFails() throws {
        for projects: MCPProjects? in [nil, .all] { try aFolderTakenBackStaysTakenBackWhateverFails(projects) }
    }

    private func aFolderTakenBackStaysTakenBackWhateverFails(_ projects: MCPProjects?) throws {
        let (first, second) = try folders()
        for failing in Self.failures {
            for replaces in [false, true] {
                let name = "\(failing.map(\.rawValue).sorted()) \(replaces ? "another folder" : "taken back")"
                let storage = MCPTestStorage()
                var access = MCPAccess(storage: storage)
                let made = try permanent(access, [.shelf], projects: projects)
                XCTAssertTrue(access.share(first, with: .permanent(made.id)))
                storage.refuse(failing)
                let isSaved = replaces ? access.share(second, with: .permanent(made.id)) : access.stopSharingFolder(with: .permanent(made.id))
                let mustFail = !failing.isDisjoint(with: [.registry, .seal])
                XCTAssertEqual(isSaved, !mustFail, name)
                XCTAssertEqual(folder(access, made.channel), replaces && !mustFail ? second : nil, name)
                storage.refuse([])
                for _ in 1...2 {
                    access = MCPAccess(storage: storage)
                    let again = open(access, id: made.id.uuidString, secret: made.secret)
                    XCTAssertNotEqual(folder(access, again), first, name)
                    if mustFail { XCTAssertEqual(allowed(access, again), [], name) }
                }
            }
        }
        for steps in 1...4 {
            let storage = MCPTestStorage()
            var access = MCPAccess(storage: storage)
            let made = try permanent(access, [.shelf], projects: projects)
            XCTAssertTrue(access.share(first, with: .permanent(made.id)))
            storage.kill(after: steps)
            access.stopSharingFolder(with: .permanent(made.id))
            storage.kill(after: nil)
            access = MCPAccess(storage: storage)
            XCTAssertNil(folder(access, open(access, id: made.id.uuidString, secret: made.secret)), "after \(steps) steps")
        }
    }

    func testAOneTimeConsentTakenBackIsGoneWhateverFails() throws {
        for failing in Self.failures {
            let storage = MCPTestStorage()
            var access = MCPAccess(storage: storage)
            let channel = open(access)
            XCTAssertTrue(access.approve(channel, grants: [.shelf]))
            storage.refuse(failing)
            access.set(.shelf, false, for: .channel(channel))
            XCTAssertEqual(allowed(access, channel), [])
            access = MCPAccess(storage: storage)
            let next = open(access)
            XCTAssertEqual(access.standing(of: next), .unpaired)
            XCTAssertEqual(access.lastGrants(of: next), [], "\(failing)")
        }
    }

    /// The block is the first thing written. Killed after any later step, the next start doesn't bring the consent back.
    func testKilledInTheMiddleOfTakingBack() throws {
        for projects: MCPProjects? in [nil, .all] { try killedInTheMiddleOfTakingBack(projects) }
    }

    private func killedInTheMiddleOfTakingBack(_ projects: MCPProjects?) throws {
        for steps in 1...5 {
            for disconnects in [false, true] {
                let storage = MCPTestStorage()
                var access = MCPAccess(storage: storage)
                let made = try permanent(access, [.shelf], projects: projects)
                storage.clearLog()
                storage.kill(after: steps)
                _ = disconnects ? access.disconnect(.permanent(made.id)) : access.set(.shelf, false, for: .permanent(made.id))
                XCTAssertEqual(storage.log.first, "block true")
                storage.kill(after: nil)
                access = MCPAccess(storage: storage)
                XCTAssertEqual(allowed(access, open(access, id: made.id.uuidString, secret: made.secret)), [], "after \(steps) steps")
            }
        }
    }

    func testKilledInTheMiddleOfGiving() throws {
        for projects: MCPProjects? in [nil, .all] { try killedInTheMiddleOfGiving(projects) }
    }

    private func killedInTheMiddleOfGiving(_ projects: MCPProjects?) throws {
        for steps in 0...3 {
            let storage = MCPTestStorage()
            var access = MCPAccess(storage: storage)
            let old = try permanent(access, [.shelf], projects: projects), new = try XCTUnwrap(access.addPermanent(name: "Codex"))
            let channel = open(access, id: new.id.uuidString, secret: new.secret)
            storage.kill(after: steps)
            _ = access.approve(channel, grants: [.skills])
            storage.kill(after: nil)
            access = MCPAccess(storage: storage)
            XCTAssertEqual(allowed(access, open(access, id: new.id.uuidString, secret: new.secret)), [], "after \(steps) steps")
            // Nothing was written: the old state. Later: nothing counts until it is given again.
            XCTAssertEqual(allowed(access, open(access, id: old.id.uuidString, secret: old.secret)), steps == 0 ? [.shelf] : [])
        }
    }

    func testAConsentThatCannotBeSavedIsNotGiven() throws {
        for failing in [MCPTestStorage.Store.registry, .seal] {
            let storage = MCPTestStorage()
            let access = MCPAccess(storage: storage)
            let old = try permanent(access, [.shelf])
            let channel = open(access)
            storage.refuse([failing])
            XCTAssertFalse(access.approve(channel, grants: [.skills]))
            XCTAssertEqual(access.standing(of: channel), .unpaired)
            XCTAssertEqual(access.standing(of: old.channel), .unpaired)
            XCTAssertEqual(access.problem, .notSaved)
            // The stores work again: a new consent brings back only itself.
            storage.refuse([])
            XCTAssertTrue(access.approve(channel, grants: [.skills]))
            XCTAssertNil(access.problem)
            XCTAssertFalse(storage.isBlocked)
            XCTAssertEqual(allowed(access, channel), [.skills])
            XCTAssertEqual(allowed(access, old.channel), [])
        }
    }

    func testStoresThatDoNotAgreeAllowNothing() throws {
        for projects: MCPProjects? in [nil, .all] { try storesThatDoNotAgreeAllowNothing(projects) }
    }

    private func storesThatDoNotAgreeAllowNothing(_ projects: MCPProjects?) throws {
        typealias Damage = (name: String, apply: (MCPTestStorage, Data) -> Void)
        let damages: [Damage] = [
            ("no registry", { storage, _ in storage[.registry] = nil }),
            ("no seal", { storage, _ in storage[.seal] = nil }),
            ("older registry", { storage, older in storage[.registry] = older }),
            ("damaged registry", { storage, _ in storage[.registry] = Data("{".utf8) }),
            ("empty registry", { storage, _ in storage[.registry] = Data() }),
            ("damaged seal", { storage, _ in storage[.seal] = Data("7".utf8) }),
            ("edited registry", { storage, _ in
                storage[.registry] = Data(storage.registry.replacingOccurrences(of: #"["shelf"]"#, with: #"["shelf","skills"]"#).utf8)
            }),
            ("block", { storage, _ in storage.setBlocked(true) }),
        ]
        for damage in damages {
            let storage = MCPTestStorage()
            var access = MCPAccess(storage: storage)
            let made = try permanent(access, [.shelf, .skills], projects: projects)
            let older = try XCTUnwrap(storage[.registry])
            XCTAssertTrue(access.set(.skills, false, for: .permanent(made.id)))
            damage.apply(storage, older)
            for start in 1...2 {
                access = MCPAccess(storage: storage)
                XCTAssertEqual(allowed(access, open(access, id: made.id.uuidString, secret: made.secret)), [], "\(damage.name), start \(start)")
                XCTAssertEqual(access.problem, .unconfirmed, damage.name)
                XCTAssertTrue(storage.isBlocked, damage.name)
                if projects == .all {
                    XCTAssertEqual(access.standing(of: open(access, id: made.id.uuidString, secret: made.secret)), .disconnected)
                }
            }
            XCTAssertTrue(access.saveAgain())
            access = MCPAccess(storage: storage)
            XCTAssertNil(access.problem, damage.name)
            XCTAssertEqual(allowed(access, open(access, id: made.id.uuidString, secret: made.secret)), [], damage.name)
            // And a new consent works as usual.
            let channel = open(access)
            XCTAssertTrue(access.approve(channel, grants: [.recording]))
            XCTAssertEqual(allowed(access, channel), [.recording])
        }
    }

    func testASecretThatCannotBeDeletedIsDeletedWithTheNextSave() throws {
        let storage = MCPTestStorage()
        let access = MCPAccess(storage: storage)
        let made = try permanent(access, [.shelf])
        storage.refuse([.secret])
        XCTAssertFalse(access.disconnect(.permanent(made.id)))
        XCTAssertNotNil(storage[.secret(made.id)])
        XCTAssertEqual(access.standing(of: open(access, id: made.id.uuidString, secret: made.secret)), .disconnected)
        storage.refuse([])
        XCTAssertTrue(access.saveAgain())
        XCTAssertNil(storage[.secret(made.id)])
    }

    // MARK: What is kept

    func testLastUseIsShownAndGoesWithTheConnection() throws {
        let storage = MCPTestStorage()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var access = MCPAccess(storage: storage, now: { date })
        let made = try permanent(access, [.shelf])
        XCTAssertNil(access.connections.first?.lastUsed)
        access.markUsed(made.channel)
        access.close(made.channel)
        access = MCPAccess(storage: storage, now: { date })
        XCTAssertEqual(access.connections.first?.lastUsed, date)
        access.disconnect(.permanent(made.id))
        XCTAssertFalse(String(decoding: try XCTUnwrap(storage[.lastUsed]), as: UTF8.self).contains(made.id.uuidString))
    }

    func testTheLedgerKeepsStatesAndIdentifiersOnly() {
        var ledger = MCPRequestLedger()
        let arguments = MCPJSON.object(["text": .string("TREŚĆ"), "request_key": .string("KLUCZ-Z-TREŚCIĄ")])
        guard case .new(let request) = ledger.register(key: "KLUCZ-Z-TREŚCIĄ", tool: "t", arguments: arguments, needs: [.shelf]) else { return XCTFail() }
        var text = ""
        dump(ledger, to: &text)
        XCTAssertFalse(text.contains("TREŚ") || text.contains("KLUCZ"), text)

        XCTAssertEqual(ledger.register(key: "KLUCZ-Z-TREŚCIĄ", tool: "t", arguments: arguments), .known(request))
        XCTAssertEqual(ledger.register(key: "KLUCZ-Z-TREŚCIĄ", tool: "u", arguments: arguments), .conflict)
        XCTAssertEqual(ledger.register(key: "KLUCZ-Z-TREŚCIĄ", tool: "t", arguments: .null), .conflict)

        // Interrupted, but its last effect had already happened: said so, once.
        let made = UUID()
        ledger.requestCancellation(request.id)
        XCTAssertEqual(ledger[request.id]?.state, .running)
        XCTAssertEqual(ledger[request.id]?.cancelling, true)
        ledger.finish(request.id, MCPOutcome(state: .done, ids: [made]))
        ledger.requestCancellation(request.id)
        ledger.finish(request.id, MCPOutcome(state: .failed))
        XCTAssertEqual(ledger[request.id]?.state, .done)
        XCTAssertEqual(ledger[request.id]?.ids, [made])
        XCTAssertEqual(ledger[request.id]?.cancelling, false)
        for state in [MCPRequestState.yourTurn, .interrupted, .failed] {
            guard case .new(let next) = ledger.register(key: state.rawValue, tool: "t", arguments: .null) else { return XCTFail() }
            ledger.progress(next.id, .waiting)
            XCTAssertEqual(ledger[next.id]?.state, .waiting)
            ledger.requestCancellation(next.id)
            ledger.progress(next.id, .inReview)
            XCTAssertEqual(ledger[next.id]?.state, .running)
            ledger.finish(next.id, MCPOutcome(state: state, ids: [made]))
            XCTAssertEqual(ledger[next.id]?.ids, [made])
            XCTAssertEqual(ledger[next.id]?.state, state)
        }
    }
}
