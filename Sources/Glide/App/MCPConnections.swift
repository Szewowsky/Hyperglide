import Combine
import Foundation
import GlideCore

/// Agents connected over MCP, as the screen needs them: the card that waits, the connections and what went wrong.
/// `MCPAgents` puts it together.
@MainActor
final class MCPConnections: ObservableObject {
    /// A folder the user picked and hasn't shared yet. Until then the agent knows nothing about it.
    struct FolderQuestion: Equatable {
        let connection: MCPConnection.ID
        let folder: MCPFolder
        let shownAt: TimeInterval
    }

    struct FolderProblem: Equatable {
        enum Reason { case unreadable, tooBroad, changed }
        let connection: MCPConnection.ID
        let reason: Reason
    }

    @Published private(set) var card: MCPPairingCard?
    @Published private(set) var connections: [MCPConnection] = []
    @Published private(set) var problem: MCPAccess.Problem?
    @Published private(set) var folderQuestion: FolderQuestion?
    @Published private(set) var folderProblem: FolderProblem?
    /// No client can reach the app: another copy listens or the folder isn't safe. nil before the first `start`.
    @Published private(set) var isListening: Bool?

    private let access: MCPAccess
    private var server: MCPServer!

    /// Where tasks from agents may work. nil in tests of the connections alone.
    let taskApps: TaskApps?

    /// nil until `addRemoteAccess`.
    private(set) var remote: RemoteAccess?
    private var remoteSubscription: AnyCancellable?
    private var remoteTasks: RemoteTasks?

    func addTasks(agent: AgentController, host: RemoteTasks.Host = .init(), listening: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
                  ended: @escaping (AgentTaskStatus) -> Void) {
        guard let remote, remote.isAvailable, remoteTasks == nil else { return }
        remoteTasks = RemoteTasks(remote: remote, agent: agent, host: host, listening: listening, ended: ended)
    }

    /// Called once, before `start`. In a copy where it can't be turned on, tasks don't even ask it.
    func addRemoteAccess(settings: AppSettings, host: RemoteAccess.Host, isAvailable: Bool = RemoteAccess.isReleased) {
        guard remote == nil, let taskApps else { return }
        let remote = RemoteAccess(settings: settings, taskApps: taskApps, reader: server.appsReader, connections: { [access] in access.connections }, host: host, isAvailable: isAvailable)
        self.remote = remote
        guard remote.isAvailable else { return }
        // Before this object has the new value, but the consents themselves are asked.
        remoteSubscription = $connections.sink { [weak remote] _ in remote?.conditionsChanged() }
        server.setTaskGate(remote)
    }

    /// The consents that can be given in this version.
    var offered: [MCPGrant] { server.offered }

    init(access: MCPAccess, taskApps: TaskApps? = nil, makeServer: (@escaping @Sendable (MCPPairingCard?) -> Void) -> MCPServer) {
        self.access = access
        self.taskApps = taskApps
        server = makeServer { [weak self] card in
            // In order, unlike tasks.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.card = card } }
        }
        access.onChange = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    @discardableResult
    func start() -> Bool {
        let isListening = (try? server.start()) != nil
        self.isListening = isListening
        return isListening
    }

    func stop() {
        remote?.end(.quit)
        remote?.tasks?.clear()
        server.stop()
        isListening = nil
    }

    /// While the user is asked something else, no card with a code comes up.
    func holdCards(_ held: Bool) { server.holdCards(held) }

    func addPermanent(name: String, id: UUID, projects: MCPProjects? = nil) -> UUID? {
        defer { refresh() }
        return access.addPermanent(name: name, id: id, projects: projects)?.id
    }

    var t3Entries: [UUID]? { access.t3Entries }
    func saveT3Entries(_ ids: [UUID], replacing previous: [UUID]) -> Bool { access.saveT3Entries(ids, replacing: previous) }

    func secretToHandOver(of id: UUID) -> String? { access.secretToHandOver(of: id) }

    private func refresh() {
        remote?.tasks?.clearIfWithdrawn()
        let connections = access.connections, problem = access.problem
        if connections != self.connections { self.connections = connections }
        if problem != self.problem { self.problem = problem }
        // The question goes away with the access it belongs to.
        func mayShare(_ id: MCPConnection.ID) -> Bool { connections.contains { $0.id == id && $0.grants.contains(.shelf) } }
        if let folderQuestion, !mayShare(folderQuestion.connection) { self.folderQuestion = nil }
        if let folderProblem, !mayShare(folderProblem.connection) { self.folderProblem = nil }
    }

    enum Answer { case accepted, tooLate, notSaved }

    func answer(_ card: UUID, approve: Bool, grants: Set<MCPGrant> = []) -> Answer {
        let isAccepted = server.answer(card, approve: approve, grants: grants)
        refresh()
        return isAccepted ? .accepted : problem == .notSaved ? .notSaved : .tooLate
    }

    /// Turning a consent on needs a deliberate press, as approving a card does. Turning it off always works.
    func set(_ grant: MCPGrant, _ isOn: Bool, for connection: MCPConnection.ID,
             input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard !isOn || DeliberateDecisionInput.admits(input, shownAt: nil, now: now, voiceOver: voiceOver,
                                                      minimumAge: CommandPanelController.confirmReturnDelay) else { return }
        access.set(grant, isOn, for: connection)
        refresh()
    }

    /// Only asks. What was shared before stays shared until the user approves the new folder.
    func propose(_ folder: URL, for connection: MCPConnection.ID, now: TimeInterval) {
        folderQuestion = nil
        folderProblem = nil
        do {
            let folder = try MCPFolder.choose(folder, home: FileManager.default.homeDirectoryForCurrentUser,
                                              data: URL.applicationSupportDirectory.appending(path: "Hyperglide", directoryHint: .isDirectory))
            folderQuestion = FolderQuestion(connection: connection, folder: folder, shownAt: now)
        } catch {
            folderProblem = FolderProblem(connection: connection, reason: error as? MCPFolder.Problem == .tooBroad ? .tooBroad : .unreadable)
        }
        refresh()
    }

    /// As with a consent, only a deliberate press shares the folder. The user may have looked at it for long, so it is
    /// checked once more.
    func shareProposedFolder(input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard let question = folderQuestion,
              DeliberateDecisionInput.admits(input, shownAt: question.shownAt, now: now, voiceOver: voiceOver,
                                             minimumAge: CommandPanelController.confirmReturnDelay) else { return }
        folderQuestion = nil
        if question.folder.isCurrent {
            access.share(question.folder, with: question.connection)
        } else {
            folderProblem = FolderProblem(connection: question.connection, reason: .changed)
        }
        refresh()
    }

    func declineProposedFolder() { folderQuestion = nil }

    func stopSharingFolder(with connection: MCPConnection.ID) {
        folderProblem = nil
        access.stopSharingFolder(with: connection)
        refresh()
    }

    func disconnect(_ connection: MCPConnection.ID) {
        access.disconnect(connection)
        refresh()
    }

    /// After `problem`. Everything stays off; connections can be approved again.
    func saveAgain() {
        access.saveAgain()
        refresh()
    }
}
