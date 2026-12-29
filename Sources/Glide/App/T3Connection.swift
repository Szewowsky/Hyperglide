import Combine
import Foundation
import GlideCore

/// The user adds one local server in T3. Only the public fields can be displayed.
@MainActor
final class T3Connection: ObservableObject {
    static let name = MCPAccess.t3Name
    static let server = "hyperglide"

    enum Copied: Equatable { case secret, field(String) }
    enum Problem: Equatable {
        case notCopied, notSaved, notDeliberate, untrusted, notListening, entriesUnavailable
        case access(MCPAccess.Problem)
    }

    @Published var remember = true
    @Published private(set) var copied: Copied?
    @Published private(set) var problem: Problem?
    @Published private(set) var disconnectedID: UUID?
    @Published private(set) var connection: MCPConnection?
    @Published private(set) var others: [String] = []
    @Published private var proposedID: UUID?
    var isSettingUp: Bool { proposedID != nil }
    var awaitingCode: Bool { connection?.projects == .all && connection?.isApproved == false }

    private var entries: [UUID]?
    private let connections: MCPConnections
    private let clipboard: SecretClipboard
    let helper: URL
    private let trusted: () -> Bool
    private var cancellables = Set<AnyCancellable>()

    init(connections: MCPConnections, clipboard: SecretClipboard, helper: URL, trusted: (() -> Bool)? = nil) {
        self.connections = connections
        self.clipboard = clipboard
        self.helper = helper
        self.trusted = trusted ?? { MCPAgents.signedHelper(helper) }
        connections.$connections.combineLatest(connections.$problem)
            .sink { [weak self] in self?.follow($0, unavailable: $1 == .unavailable) }.store(in: &cancellables)
        clipboard.$holdsSecret.dropFirst().filter { !$0 }.sink { [weak self] _ in
            if self?.copied == .secret { self?.copied = nil }
        }.store(in: &cancellables)
    }

    private func follow(_ all: [MCPConnection], unavailable: Bool) {
        let current = all.first { if case .permanent = $0.id { $0.name == Self.name } else { false } }
        if connection != nil && current == nil || current?.isApproved == true && connection?.isApproved != true {
            restart()
        }
        // Keep the public ID outside the registry so damage cannot erase the removal instructions.
        if entries == nil { entries = connections.t3Entries }
        if case .permanent(let id)? = current?.id, let entries, !entries.contains(id),
           connections.saveT3Entries(entries + [id], replacing: entries) {
            self.entries = entries + [id]
        }
        let inactive = unavailable ? nil : entries?.first { current?.id != .permanent($0) }
        if disconnectedID != inactive { disconnectedID = inactive }
        if !remember, let proposedID, all.contains(where: { $0.connectionID == proposedID.uuidString && $0.isApproved }) {
            restart()
        }
        if connection != current { connection = current }
        let names = all.filter { $0.id != current?.id }.map { $0.name ?? L10n.tr("mcp.settings.unnamed") }
        if others != names { others = names }
    }

    func begin() {
        guard !isSettingUp, connection?.isApproved != true else { return }
        if case .permanent(let id)? = connection?.id {
            guard connection?.projects == .all else { return }
            remember = true
            proposedID = id
        } else {
            proposedID = UUID()
        }
    }

    func restart() {
        clipboard.wipe()
        proposedID = nil
        copied = nil
        problem = nil
    }

    func dismissLeftInT3() {
        guard let disconnectedID else { return }
        forgetEntry(disconnectedID)
    }

    private func forgetEntry(_ id: UUID) {
        guard let entries, entries.contains(id) else { return }
        let remaining = entries.filter { $0 != id }
        guard connections.saveT3Entries(remaining, replacing: entries) else { return }
        self.entries = remaining
        disconnectedID = remaining.first { connection?.id != .permanent($0) }
    }

    func copySecret(input: DeliberateDecisionInput?, now: TimeInterval, voiceOver: Bool) {
        guard remember, let id = proposedID, connection?.isApproved != true else { return }
        guard let input, input.kind == .click || input.kind == .space || input.kind == .voiceOverSpace,
              DeliberateDecisionInput.admits(input, shownAt: nil, now: now, voiceOver: voiceOver && input.kind == .voiceOverSpace,
                                             minimumAge: CommandPanelController.confirmReturnDelay) else { return problem = .notDeliberate }
        if let blocker { return problem = blocker }
        let creating = connection == nil
        if creating {
            guard connections.addPermanent(name: Self.name, id: id, projects: .all) == id else { return problem = .notSaved }
        }
        // Never undo a pending setup that the user was resuming.
        guard entries?.contains(id) == true else { return failed(.entriesUnavailable) }
        if let blocker { return failed(blocker) }
        guard proposedID == id, connection?.id == .permanent(id),
              let secret = connections.secretToHandOver(of: id), proposedID == id else { return failed(.notSaved) }
        if let blocker { return failed(blocker) }
        guard clipboard.copySecret(secret) else { return failed(.notCopied) }
        problem = nil
        copied = .secret

        func failed(_ reason: Problem) {
            if creating, connection?.id == .permanent(id), connection?.isApproved == false {
                connections.disconnect(.permanent(id))
                forgetEntry(id)
                proposedID = id
            }
            problem = reason
        }
    }

    private var blocker: Problem? {
        if let issue = connections.problem { return .access(issue) }
        guard connections.isListening == true else { return .notListening }
        return trusted() ? nil : .untrusted
    }

    struct Field: Identifiable, Equatable {
        let id: String
        let value: String
    }

    func fields() -> [Field] {
        guard let id = proposedID else { return [] }
        var fields = [Field(id: "t3.field.name", value: Self.server), Field(id: "t3.field.command", value: helper.path),
                      Field(id: "t3.field.arguments", value: "--connection"), Field(id: "t3.field.id", value: id.uuidString)]
        if remember { fields.append(Field(id: "t3.field.variable", value: MCPBridge.secretVariable)) }
        return fields
    }

    var prompt: Field { Field(id: "t3.field.prompt", value: L10n.tr("t3.ask.prompt")) }

    func copyField(_ field: Field) {
        guard (field == prompt && (isSettingUp || awaitingCode)) || fields().contains(field) else { return }
        let success = clipboard.copy(field.value)
        copied = success ? .field(field.id) : nil
        problem = success ? nil : .notCopied
    }
}
