import CryptoKit
import Foundation

/// What the user can allow a connection, each on its own. Nothing is allowed until the user turns it on.
public enum MCPGrant: String, Codable, CaseIterable, Sendable {
    case shelf, skills, recording
    /// Work in the user's apps. Only for the permanent connection with T3 Code (`MCPConnection.admits`).
    case tasks
}

/// One place where consents are kept. They fail independently, and none alone is enough to give access.
public enum MCPAccessItem: Hashable, Sendable {
    /// The connections and what the user allowed them. A file.
    case registry
    /// Revision and fingerprint of the current registry. In the Keychain.
    case seal
    /// What a permanent connection proves itself with. In the Keychain.
    case secret(UUID)
    /// When each connection was last used. Only shown: it allows nothing.
    case lastUsed
    /// Presence requires a fresh code after a temporary read failure. Never clears a privacy block.
    case recheck
    /// Public IDs only, for reminding the user about entries still in T3.
    case t3Entries
}

public enum MCPStored: Equatable, Sendable {
    case none
    case data(Data)
    case failed
}

public protocol MCPAccessStorage: Sendable {
    /// Saved consents don't count until the user gives one again. Kept with the privacy settings and their markers.
    /// Used only on the main thread.
    var isBlocked: Bool { get }
    var markersDamaged: Bool { get }
    func setBlocked(_ blocked: Bool)
    func read(_ item: MCPAccessItem) -> MCPStored
    /// True only when the new value is certainly there.
    func write(_ data: Data, to item: MCPAccessItem) -> Bool
    /// True also when there was none.
    func delete(_ item: MCPAccessItem) -> Bool
}

/// Where T3 Code offers its connection, as the user declared it here. T3 decides which project gets the helper; the app
/// can't tell from which project a channel comes, so this alone never proves anything.
public enum MCPProjects: String, Codable, CaseIterable, Sendable {
    /// Every project, also a new one, except those switched off in T3.
    case all
    /// Only those switched on in T3. No new project gets it by itself.
    case selected
}

/// A connection as the user sees it.
public struct MCPConnection: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        /// Approved for one open channel only.
        case channel(UUID)
        /// Recognized by its secret, for any number of channels.
        case permanent(UUID)
        /// An earlier one-time connection. Has no access; its name and last choice are only a reminder.
        case profile(String)
    }

    public let id: ID
    public let name: String?
    public let connectionID: String?
    public let openChannels: Int
    /// Of those, how many asked something after the approval and got the answer. Only this means "connected": it is never
    /// saved, so after a restart of either side it starts from none.
    public let liveChannels: Int
    public let isApproved: Bool
    public let grants: Set<MCPGrant>
    /// Where it may look for images to put on the Shelf. The client is told its path.
    public let folder: MCPFolder?
    public let lastUsed: Date?
    /// Only of a permanent connection whose client has projects.
    public var projects: MCPProjects? = nil
}

extension MCPConnection {
    /// Whether the user can allow it this at all. The app may offer it only then, and `MCPAccess` gives it only then.
    public func admits(_ grant: MCPGrant) -> Bool {
        guard grant == .tasks else { return true }
        guard case .permanent = id else { return false }
        return MCPAccess.isT3(name: name, projects: projects)
    }
}

extension [MCPConnection] {
    /// Those with access of their own besides `id`. Their client can use them in any project, whatever T3 is told. Only
    /// what Hyperglide itself registered; a client's own settings aren't read.
    public func independent(of id: MCPConnection.ID?) -> [MCPConnection] {
        filter { $0.id != id && $0.isApproved && !$0.grants.isEmpty }
    }
}

/// Who may do what: the user's consents in memory, which decide, and their saved form, which has to outlive a crash.
///
/// Taking something back works in memory at once and only then is saved. Saving goes marker, registry, seal: whatever
/// step fails or is cut off, the next start finds stores that don't agree and allows nothing.
///
/// What the user does (`approve`, `set`, `disconnect`…) is called on the main thread; the rest from any.
public final class MCPAccess: @unchecked Sendable {
    /// Name of the permanent connection made in “Connect T3 Code”. There is at most one with a name.
    public static let t3Name = "T3 Code"

    fileprivate static func isT3(name: String?, projects: MCPProjects?) -> Bool { name == t3Name && projects == .all }

    public enum Problem: Equatable, Sendable {
        /// A change couldn't be saved for certain. Every access was taken back.
        case notSaved
        /// The saved consents couldn't be confirmed at start. None counts.
        case unconfirmed
        case unavailable
        case reapprove
    }

    enum Standing: Equatable {
        case unpaired
        case missingSecret
        case paired(Set<MCPGrant>)
        /// By the user, or its secret isn't valid. Final for the channel.
        case disconnected
    }

    /// What one call was allowed when it began. A consent taken back and given again is another one.
    struct Ticket: Equatable, Sendable {
        fileprivate let channel: UUID
        fileprivate let consent: UUID
        fileprivate let grants: [MCPGrant: UUID]
        fileprivate let shared: SharedFolder?
        /// Whose consent it is: of this channel alone, or of a permanent connection.
        let connection: MCPConnection.ID

        var folder: MCPFolder? { shared?.folder }
    }

    /// The same folder shared again is another consent.
    fileprivate struct SharedFolder: Equatable {
        let id = UUID()
        let folder: MCPFolder
    }

    private struct Consent {
        let id = UUID()
        var grants: [MCPGrant: UUID] { didSet { if grants[.shelf] == nil { folder = nil } } }
        /// Only together with the Shelf, and gone with it.
        private(set) var folder: SharedFolder?

        init(_ grants: Set<MCPGrant>, folder: MCPFolder? = nil) {
            self.grants = Dictionary(uniqueKeysWithValues: grants.map { ($0, UUID()) })
            share(folder.map { SharedFolder(folder: $0) })
        }

        mutating func share(_ folder: SharedFolder?) { self.folder = grants[.shelf] == nil ? nil : folder }
    }

    private struct Channel {
        let name: String?
        let connectionID: String?
        var permanent: UUID?
        var consent: Consent?
        var isDisconnected = false
        var missingSecret = false
        /// Under which consent it last got an answer.
        var contact: UUID?
        var lastUsed: Date?
    }

    private struct Permanent {
        let name: String
        var projects: MCPProjects?
        var consent: Consent?

        func admits(_ grant: MCPGrant) -> Bool { grant != .tasks || MCPAccess.isT3(name: name, projects: projects) }
    }

    private struct Profile {
        let name: String?
        var lastGrants: Set<MCPGrant>
    }

    private struct State {
        var channels: [UUID: Channel] = [:]
        var permanent: [UUID: Permanent] = [:]
        var profiles: [String: Profile] = [:]

        func consent(of channel: UUID) -> Consent? {
            guard let channel = channels[channel], !channel.isDisconnected else { return nil }
            guard let id = channel.permanent else { return channel.consent }
            return permanent[id]?.consent
        }

        func admits(_ grant: MCPGrant, on channel: UUID) -> Bool {
            guard let id = channels[channel]?.permanent else { return grant != .tasks }
            return permanent[id]?.admits(grant) == true
        }

        mutating func share(_ folder: SharedFolder?, with id: MCPConnection.ID) {
            switch id {
            case .permanent(let permanent): self.permanent[permanent]?.consent?.share(folder)
            case .channel(let channel): channels[channel]?.consent?.share(folder)
            case .profile: break
            }
        }

        func isLive(_ channel: UUID) -> Bool {
            guard let consent = consent(of: channel) else { return false }
            return channels[channel]?.contact == consent.id
        }

        /// A connection for selected projects keeps a consent only while no other connection has the same one: that one
        /// would work in the projects left out as well. True when something was taken back.
        mutating func withdrawUnisolated() -> Bool {
            let holders = permanent.map { (id: Optional($0.key), consent: $0.value.consent) }
                + channels.values.filter { $0.permanent == nil && !$0.isDisconnected }.map { (id: nil, consent: $0.consent) }
            var isChanged = false
            for (id, known) in permanent where known.projects == .selected {
                for grant in (known.consent?.grants ?? [:]).keys where holders.contains(where: { $0.id != id && $0.consent?.grants[grant] != nil }) {
                    permanent[id]?.consent?.grants[grant] = nil
                    isChanged = true
                }
            }
            return isChanged
        }

        mutating func disconnectChannels(for id: UUID) {
            // A channel opened before the key was issued has only the public ID.
            for (channel, known) in channels where known.connectionID.flatMap(UUID.init) == id {
                channels[channel]?.consent = nil
                channels[channel]?.isDisconnected = true
            }
            for key in profiles.keys where UUID(uuidString: key) == id { profiles[key] = nil }
        }

        mutating func withdrawAll() {
            for id in channels.keys { channels[id]?.consent = nil }
            for id in permanent.keys { permanent[id]?.consent = nil }
        }
    }

    /// The registry file. A one-time connection is in it without any consent.
    private struct Registry: Codable {
        struct Permanent: Codable {
            let id: UUID
            let name: String
            let isApproved: Bool
            let grants: [MCPGrant]
            /// Of a permanent connection only. A one-time one leaves no trace of its folder.
            var folder: MCPFolder?
            var projects: MCPProjects?
            /// Apart from `grants`, and only when on: build 42 blocks every connection over a grant it doesn't know, but skips a
            /// field. It drops the field when it saves, so going back takes away only this consent.
            var tasks: Bool?

            init(id: UUID, _ known: MCPAccess.Permanent) {
                let grants = Set((known.consent?.grants ?? [:]).keys)
                self.id = id
                name = known.name
                isApproved = known.consent != nil
                self.grants = grants.subtracting([.tasks]).sorted { $0.rawValue < $1.rawValue }
                folder = known.consent?.folder?.folder
                projects = known.projects
                tasks = grants.contains(.tasks) ? true : nil
            }

            var consents: Set<MCPGrant> { Set(grants).subtracting([.tasks]).union(tasks == true ? [.tasks] : []) }
        }

        struct Profile: Codable {
            let id: String
            let name: String?
            let lastGrants: [MCPGrant]
        }

        let revision: Int
        let permanent: [Permanent]
        let profiles: [Profile]

        var isValid: Bool {
            revision > 0 && permanent.allSatisfy { ($0.isApproved || $0.consents.isEmpty) && ($0.folder == nil || $0.grants.contains(.shelf)) }
                && Set(permanent.map(\.id)).count == permanent.count && Set(profiles.map(\.id)).count == profiles.count
        }
    }

    /// Something was taken back: whoever works must check again. On any thread, and must not wait.
    var onWithdrawal: (@Sendable () -> Void)?
    /// `connections` or `problem` may be different. On any thread, and must not wait.
    public var onChange: (@Sendable () -> Void)?

    private let storage: MCPAccessStorage
    private let supportedProjects: Set<MCPProjects>
    private let now: @Sendable () -> Date
    /// One save at a time, in the order of the revisions.
    private let saving = NSLock()
    private let savingUse = NSLock()
    /// Guards everything below. Held only for a moment, never while saving.
    private let lock = NSLock()
    private var state = State()
    private var revision = 0
    private var needsReload = false
    private var currentProblem: Problem?
    private var lastUsed: [String: Date] = [:]
    private var lastUsedChanged = false
    /// Of disconnected connections. Useless without their record, and deleted with the next save that works.
    private var unwantedSecrets: Set<UUID> = []

    public init(storage: MCPAccessStorage, supportedProjects: Set<MCPProjects> = Set(MCPProjects.allCases),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage
        self.supportedProjects = supportedProjects
        self.now = now
        load()
    }

    private func supports(_ projects: MCPProjects?) -> Bool {
        projects.map(supportedProjects.contains) ?? true
    }

    private func load(retrying: Bool = false) {
        if !retrying, case .data(let data) = storage.read(.lastUsed) {
            lastUsed = (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
        }
        let file = storage.read(.registry), seal = storage.read(.seal)
        let damaged = storage.markersDamaged
        let unavailable = file == .failed || seal == .failed
        if unavailable {
            // A read error must never mask (or look like) an interrupted revocation.
            if damaged || (!storage.isBlocked && !storage.write(Data([1]), to: .recheck)) { storage.setBlocked(true) }
            lock.withLock {
                needsReload = true
                currentProblem = .unavailable
            }
            return
        }
        if file == .none, seal == .none, !damaged {
            lock.withLock { needsReload = false }
            return
        }

        var registry: Registry?
        var isSealed = false
        if case .data(let data) = file, let saved = try? JSONDecoder().decode(Registry.self, from: data), saved.isValid {
            registry = saved
            isSealed = seal == .data(Self.seal(saved.revision, data))
        }
        // Never import a revision counter or a connection name from an unverified registry.
        if !isSealed { registry = nil }
        let invalid = !isSealed || storage.isBlocked || damaged
        let blocked = invalid || retrying || storage.read(.recheck) != .none
        lock.withLock {
            needsReload = false
            revision = registry?.revision ?? 0
            for saved in registry?.permanent ?? [] {
                // A block may be the only surviving write of Disconnect. Never reopen a T3 card with that key.
                if invalid && saved.projects == .all {
                    unwantedSecrets.insert(saved.id)
                    continue
                }
                let approved = saved.isApproved && !blocked && supports(saved.projects)
                var known = Permanent(name: saved.name, projects: saved.projects)
                if approved { known.consent = Consent(saved.consents.filter(known.admits), folder: saved.folder) }
                state.permanent[saved.id] = known
            }
            _ = state.withdrawUnisolated()
            for saved in registry?.profiles ?? [] {
                state.profiles[saved.id] = Profile(name: saved.name, lastGrants: blocked ? [] : Set(saved.lastGrants))
            }
            if blocked { currentProblem = invalid ? .unconfirmed : .reapprove }
        }
        guard invalid else { return }
        // So that a store that is readable again next time doesn't bring them back.
        // Rebuild all strict markers before a new card opens. Damage discovered later invalidates the open card.
        if damaged || !storage.isBlocked { storage.setBlocked(true) }
    }

    private static func seal(_ revision: Int, _ registry: Data) -> Data {
        Data("\(revision) \(SHA256.hash(data: registry).map { String(format: "%02x", $0) }.joined())".utf8)
    }

    // MARK: Channels

    /// A new channel has no access, unless it proves to be a permanent connection the user approved.
    @discardableResult
    func open(_ channel: UUID, name: String?, connectionID: String?, secret: String?) -> Bool {
        var permanent: UUID?
        let id = connectionID.flatMap(UUID.init)
        if id != nil, lock.withLock({ needsReload }) { return false }
        if let secret, let id {
            if lock.withLock({ state.permanent[id].map { supports($0.projects) } == true }) {
                let result = storage.read(.secret(id))
                guard result != .failed else { return false }
                if case .data(let saved) = result, !saved.isEmpty,
                   SHA256.hash(data: saved) == SHA256.hash(data: Data(secret.utf8)) { permanent = id }
            }
        }
        lock.withLock {
            var opened = Channel(name: name, connectionID: connectionID)
            opened.permanent = permanent.flatMap { state.permanent[$0] == nil ? nil : $0 }
            opened.isDisconnected = secret != nil && opened.permanent == nil
            opened.missingSecret = secret == nil && id.map { state.permanent[$0] != nil } == true
            state.channels[channel] = opened
        }
        onChange?()
        return true
    }

    func close(_ channel: UUID) {
        revoke(channel)
        saveLastUsed()
    }

    /// From now on nothing is allowed on the channel. Waits for no store, unlike `close`.
    func revoke(_ channel: UUID) {
        lock.withLock { state.channels[channel] = nil }
        onChange?()
    }

    /// May take as long as the disk does. One at a time, so that an older state never comes last.
    func saveLastUsed() {
        savingUse.lock()
        defer { savingUse.unlock() }
        let changed = lock.withLock { () -> [String: Date]? in
            defer { lastUsedChanged = false }
            return lastUsedChanged ? lastUsed : nil
        }
        if let changed { _ = storage.write(MCPJSON.line(changed), to: .lastUsed) }
    }

    func standing(of channel: UUID) -> Standing {
        lock.withLock {
            guard let known = state.channels[channel] else { return .unpaired }
            if known.isDisconnected { return .disconnected }
            if known.missingSecret { return .missingSecret }
            return state.consent(of: channel).map { .paired(Set($0.grants.keys)) } ?? .unpaired
        }
    }

    /// The user's own name for the permanent connection of this channel. nil for a one-time one.
    func permanentName(of channel: UUID) -> String? {
        lock.withLock { state.channels[channel]?.permanent.flatMap { state.permanent[$0]?.name } }
    }

    /// What the user last allowed a one-time connection with this public id. Only a reminder on the card.
    func lastGrants(of channel: UUID) -> Set<MCPGrant> {
        lock.withLock {
            guard let known = state.channels[channel], known.permanent == nil, let id = known.connectionID else { return [] }
            return state.profiles[id]?.lastGrants ?? []
        }
    }

    /// Whether the user can allow this channel `grant` at all.
    func admits(_ grant: MCPGrant, on channel: UUID) -> Bool { lock.withLock { state.admits(grant, on: channel) } }

    /// nil when the channel isn't paired or any of `needs` isn't allowed.
    ///
    /// - Parameter withFolder: the call learns of the shared folder, if there is one, and then also depends on it.
    func ticket(for needs: Set<MCPGrant>, withFolder: Bool = false, on channel: UUID) -> Ticket? {
        lock.withLock {
            guard let consent = state.consent(of: channel), needs.allSatisfy({ state.admits($0, on: channel) }) else { return nil }
            let grants = consent.grants.filter { needs.contains($0.key) }
            guard grants.count == needs.count else { return nil }
            return Ticket(channel: channel, consent: consent.id, grants: grants, shared: withFolder ? consent.folder : nil,
                          connection: state.channels[channel]?.permanent.map(MCPConnection.ID.permanent) ?? .channel(channel))
        }
    }

    func isValid(_ ticket: Ticket) -> Bool { isValid(ticket, withFolder: true) }

    /// For what waits for the user without the client: the consent of a permanent connection outlives the channel it was used
    /// on, that of a one-time connection doesn't.
    func isStillGranted(_ ticket: Ticket) -> Bool {
        lock.withLock {
            let consent = switch ticket.connection {
            case .permanent(let id): state.permanent[id]?.consent
            case .channel(let id): state.consent(of: id)
            case .profile: Consent?.none
            }
            return consent.map { $0.id == ticket.consent && ticket.grants.allSatisfy { [grants = $0.grants] in grants[$0.key] == $0.value } } == true
        }
    }

    /// Everything but the folder is still as it was.
    func lostOnlyFolder(_ ticket: Ticket) -> Bool { isValid(ticket, withFolder: false) && !isValid(ticket) }

    private func isValid(_ ticket: Ticket, withFolder: Bool) -> Bool {
        lock.withLock {
            guard let consent = state.consent(of: ticket.channel), consent.id == ticket.consent else { return false }
            if withFolder, let shared = ticket.shared, consent.folder?.id != shared.id { return false }
            return ticket.grants.allSatisfy { consent.grants[$0.key] == $0.value }
        }
    }

    /// The paired client got an answer on this channel.
    func markContact(_ channel: UUID) {
        let isNew = lock.withLock { () -> Bool in
            guard let consent = state.consent(of: channel), state.channels[channel]?.contact != consent.id else { return false }
            state.channels[channel]?.contact = consent.id
            return true
        }
        if isNew { onChange?() }
    }

    func markUsed(_ channel: UUID) {
        let date = now()
        lock.withLock {
            guard let known = state.channels[channel] else { return }
            state.channels[channel]?.lastUsed = date
            guard let id = known.permanent?.uuidString ?? known.connectionID else { return }
            lastUsed[id] = date
            lastUsedChanged = true
        }
        onChange?()
    }

    // MARK: For the app

    // Display only. Neither pairing nor recovery reads these IDs.
    public var t3Entries: [UUID]? {
        switch storage.read(.t3Entries) {
        case .none: []
        case .failed: nil
        case .data(let data): try? JSONDecoder().decode([UUID].self, from: data)
        }
    }

    public func saveT3Entries(_ ids: [UUID], replacing previous: [UUID]) -> Bool {
        guard t3Entries == previous else { return false }
        return ids.isEmpty ? storage.delete(.t3Entries) : storage.write(MCPJSON.line(ids), to: .t3Entries)
    }

    public var problem: Problem? { lock.withLock { currentProblem } }

    /// Without channels that still wait for the user.
    public var connections: [MCPConnection] {
        lock.withLock {
            let permanent = state.permanent.map { id, known in
                MCPConnection(id: .permanent(id), name: known.name, connectionID: id.uuidString,
                              openChannels: state.channels.values.filter { $0.permanent == id }.count,
                              liveChannels: state.channels.filter { $0.value.permanent == id && state.isLive($0.key) }.count,
                              isApproved: known.consent != nil,
                              grants: Set((known.consent?.grants ?? [:]).keys), folder: known.consent?.folder?.folder, lastUsed: lastUsed[id.uuidString],
                              projects: known.projects)
            }
            let channels = state.channels.compactMap { id, channel -> MCPConnection? in
                guard channel.permanent == nil, let consent = channel.consent else { return nil }
                return MCPConnection(id: .channel(id), name: channel.name, connectionID: channel.connectionID, openChannels: 1,
                                     liveChannels: state.isLive(id) ? 1 : 0, isApproved: true, grants: Set(consent.grants.keys), folder: consent.folder?.folder, lastUsed: channel.lastUsed)
            }
            let open = Set(channels.compactMap(\.connectionID))
            let profiles = state.profiles.filter { !open.contains($0.key) }.map { id, profile in
                MCPConnection(id: .profile(id), name: profile.name, connectionID: id, openChannels: 0, liveChannels: 0, isApproved: false,
                              grants: [], folder: nil, lastUsed: lastUsed[id])
            }
            return [permanent, channels, profiles].flatMap { group in
                group.sorted { ($0.name ?? "", "\($0.id)") < ($1.name ?? "", "\($1.id)") }
            }
        }
    }

    /// The user compared the code and chose what to allow. False when it couldn't be saved or the channel is gone;
    /// then nothing is allowed. What this connection can't have at all is left out.
    func approve(_ channel: UUID, grants: Set<MCPGrant>) -> Bool {
        guard case .unpaired = standing(of: channel), lock.withLock({ state.channels[channel] != nil }) else { return false }
        let grants = lock.withLock { grants.filter { state.admits($0, on: channel) } }
        let consent = Consent(grants)
        let saved = save { state in
            guard let known = state.channels[channel], !known.isDisconnected else { return }
            if let permanent = known.permanent {
                state.permanent[permanent]?.consent = consent
            } else {
                state.channels[channel]?.consent = consent
                if let id = known.connectionID { state.profiles[id] = Profile(name: known.name, lastGrants: grants) }
            }
        }
        return saved && lock.withLock { state.consent(of: channel)?.id == consent.id }
    }

    /// Turns one consent on or off for a connection the user already approved. The others stay as they are. False also for one
    /// the connection can't have (`MCPConnection.admits`).
    @discardableResult
    public func set(_ grant: MCPGrant, _ isOn: Bool, for id: MCPConnection.ID) -> Bool {
        if isOn, connections.first(where: { $0.id == id })?.admits(grant) == false { return false }
        let token = isOn ? UUID() : nil
        let change: (inout State) -> Void = { state in
            switch id {
            case .permanent(let permanent):
                state.permanent[permanent]?.consent?.grants[grant] = token
            case .channel(let channel):
                guard state.channels[channel]?.consent != nil else { return }
                state.channels[channel]?.consent?.grants[grant] = token
                guard let profile = state.channels[channel]?.connectionID else { return }
                if isOn { state.profiles[profile]?.lastGrants.insert(grant) } else { state.profiles[profile]?.lastGrants.remove(grant) }
            case .profile:
                return
            }
        }
        if isOn { return save(change) }
        withdraw(change)
        return save()
    }

    /// The user approved this folder for the connection, and that its client is told the path. Needs the Shelf. A folder
    /// shared before is taken back first, whatever happens to the new one.
    @discardableResult
    public func share(_ folder: MCPFolder, with id: MCPConnection.ID) -> Bool {
        guard connections.contains(where: { $0.id == id && $0.grants.contains(.shelf) }) else { return false }
        let shared = SharedFolder(folder: folder)
        withdraw { $0.share(nil, with: id) }
        return save { $0.share(shared, with: id) }
    }

    /// The other consents stay as they are.
    @discardableResult
    public func stopSharingFolder(with id: MCPConnection.ID) -> Bool {
        withdraw { $0.share(nil, with: id) }
        return save()
    }

    /// Ends the connection with its secret, waiting card and results. Connecting again starts from nothing.
    @discardableResult
    public func disconnect(_ id: MCPConnection.ID) -> Bool {
        withdraw { state in
            func forget(_ connectionID: String?) {
                guard let connectionID else { return }
                state.profiles[connectionID] = nil
                lastUsed[connectionID] = nil
                lastUsedChanged = true
            }
            switch id {
            case .permanent(let permanent):
                state.permanent[permanent] = nil
                state.disconnectChannels(for: permanent)
                forget(permanent.uuidString)
                unwantedSecrets.insert(permanent)
            case .channel(let channel):
                state.channels[channel]?.consent = nil
                state.channels[channel]?.isDisconnected = true
                guard let id = state.channels[channel]?.connectionID else { break }
                if let remaining = state.channels.values.first(where: { $0.connectionID == id && $0.consent != nil }),
                   let consent = remaining.consent {
                    // This reminder belongs to the surviving channel. It grants no access on restart.
                    state.profiles[id] = Profile(name: remaining.name, lastGrants: Set(consent.grants.keys))
                } else {
                    forget(id)
                }
            case .profile(let profile):
                forget(profile)
            }
        }
        defer { saveLastUsed() }
        return save()
    }

    /// After `problem`: saves that nothing is allowed, so that connections can be approved again.
    @discardableResult
    public func saveAgain() -> Bool { save() }

    /// A connection that outlives its channels. It still needs the user's approval on a card, once.
    /// - Returns: nil when it couldn't be saved, and when there already is one with this name: connecting again never
    ///   makes a second one.
    /// - Parameter projects: stays with the connection. Another choice needs another connection, and another approval.
    public func addPermanent(name: String, id: UUID = UUID(), projects: MCPProjects? = nil) -> (id: UUID, secret: String)? {
        guard supports(projects), lock.withLock({ !needsReload && state.permanent[id] == nil && !unwantedSecrets.contains(id)
            && !state.permanent.values.contains { $0.name == name } }) else { return nil }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
        guard storage.write(Data(secret.utf8), to: .secret(id)) else { return nil }
        guard save({ state in
            state.disconnectChannels(for: id)
            state.permanent[id] = Permanent(name: name, projects: projects)
        }) else {
            _ = storage.delete(.secret(id))
            return nil
        }
        onWithdrawal?()
        return (id, secret)
    }

    /// The secret once more, for handing it to the client. Only until the user approves the connection.
    public func secretToHandOver(of id: UUID) -> String? {
        func mayCopy() -> Bool {
            lock.withLock { !needsReload && currentProblem == nil && state.permanent[id].map { $0.consent == nil && supports($0.projects) } == true }
        }
        guard mayCopy(), case .data(let data) = storage.read(.secret(id)), !data.isEmpty, mayCopy() else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Saving

    /// Takes something back in memory, before anything slow.
    private func withdraw(_ change: (inout State) -> Void) {
        lock.withLock { change(&state) }
        onWithdrawal?()
        onChange?()
    }

    /// Saves the consents. `giving` counts only once it is saved. When any store fails, nobody has access any more.
    private func save(_ giving: ((inout State) -> Void)? = nil) -> Bool {
        saving.lock()
        defer { saving.unlock() }
        // A reload can repair the markers. That must not validate an already open card.
        let damaged = storage.markersDamaged
        if lock.withLock({ needsReload }) {
            load(retrying: true)
            if lock.withLock({ needsReload || currentProblem == .unconfirmed }) {
                // A retry that revealed damage needs its own explanation before rebuilding the registry.
                onChange?()
                return false
            }
        }
        if damaged {
            lock.withLock { state.withdrawAll() }
            onWithdrawal?()
        }
        let registry = lock.withLock { () -> Registry in
            revision += 1
            var next = state
            if !damaged { giving?(&next) }
            _ = next.withdrawUnisolated()
            return Registry(
                revision: revision,
                permanent: next.permanent.map { id, known in .init(id: id, known) }.sorted { $0.id.uuidString < $1.id.uuidString },
                profiles: next.profiles.map { id, profile in
                    .init(id: id, name: profile.name, lastGrants: profile.lastGrants.sorted { $0.rawValue < $1.rawValue })
                }.sorted { $0.id < $1.id })
        }
        let data = MCPJSON.line(registry)
        // From here to the last line a crash leaves everything blocked.
        storage.setBlocked(true)
        // All of them, also after a failure: each one that succeeds is another reason not to trust the old state.
        let isRegistrySaved = storage.write(data, to: .registry)
        let isSealed = storage.write(Self.seal(registry.revision, data), to: .seal)
        let gone = lock.withLock { unwantedSecrets }.filter { storage.delete(.secret($0)) }
        var isUnisolated = false
        let isSaved = lock.withLock { () -> Bool in
            unwantedSecrets.subtract(gone)
            let isSaved = !damaged && isRegistrySaved && isSealed && unwantedSecrets.isEmpty
            if isSaved { giving?(&state) } else { state.withdrawAll() }
            isUnisolated = state.withdrawUnisolated()
            currentProblem = isSaved ? nil : .notSaved
            return isSaved
        }
        if isSaved {
            if storage.read(.recheck) != .none { _ = storage.delete(.recheck) }
            storage.setBlocked(false)
        }
        if !isSaved || isUnisolated { onWithdrawal?() }
        onChange?()
        return isSaved
    }
}
