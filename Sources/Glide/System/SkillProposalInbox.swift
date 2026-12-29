import Foundation
import GlideCore

/// One change an agent proposed. It is text to look at: until the user approves it, the library knows nothing of it.
struct SkillProposal: Identifiable, Equatable, Sendable {
    let id: UUID
    let content: MCPSkillProposal
    /// Of the approved version it was made for. Nil for a new skill.
    let baseDigest: String?
    /// The name of the connection. Nil when a one-time client gave none.
    let author: String?
    /// The user named the connection. Otherwise the client chose the name itself.
    let isAuthorConfirmed: Bool

    var name: String { content.name }
    var isRemoval: Bool { content.markdown == nil }
}

/// The proposals waiting under "To review". Only in memory: they end with the app, and an agent has to ask again.
///
/// A proposal leaves in exactly one way, and its sender hears about it once. Whether the sender is still allowed to change
/// anything is asked again at the last moment by the library (`isAllowed`), never remembered here.
@MainActor
final class SkillProposalInbox {
    private struct Entry {
        let proposal: SkillProposal
        let sender: MCPSkillProposalSender
        /// Nil once the client's channel is gone.
        var answer: CheckedContinuation<MCPSkillProposalOutcome, Never>?
        /// The library is carrying it out and will say how it ended.
        var isSaving = false
    }

    private var entries: [Entry] = []
    /// The waiting proposals, oldest first, after every change.
    var onChange: (([SkillProposal]) -> Void)?

    var proposals: [SkillProposal] { entries.map(\.proposal) }

    nonisolated init() {}

    func hasRoom(for connection: MCPConnection.ID) -> Bool {
        entries.count { $0.sender.connection == connection } < MCPSkillProposal.limit
    }

    /// Returns when the proposal is over, or when only its channel is.
    func submit(_ content: MCPSkillProposal, baseDigest: String?, from sender: MCPSkillProposalSender) async -> MCPSkillProposalOutcome {
        guard sender.isAllowed() else { return .interrupted }
        guard hasRoom(for: sender.connection) else { return .failed(.tooMany) }
        let isPermanent = if case .permanent = sender.connection { true } else { false }
        let id = UUID()
        entries.append(Entry(proposal: SkillProposal(id: id, content: content, baseDigest: baseDigest, author: sender.author,
                                                     isAuthorConfirmed: isPermanent), sender: sender))
        sender.report(.waiting)
        changed()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                if let index = index(of: id) { entries[index].answer = answer } else { answer.resume(returning: .interrupted) }
            }
        } onCancel: {
            Task { @MainActor in self.senderLeft(id) }
        }
    }

    func isAllowed(_ id: UUID) -> Bool { index(of: id).map { entries[$0].sender.isAllowed() } == true }

    /// To ask outside the main thread, right before an effect.
    func permission(of id: UUID) -> @Sendable () -> Bool { index(of: id).map { entries[$0].sender.isAllowed } ?? { false } }

    // MARK: The user

    func beginReview(_ id: UUID) { index(of: id).map { entries[$0].sender.report(.inReview) } }

    /// Closed without a decision.
    func endReview(_ id: UUID) { index(of: id).map { entries[$0].sender.report(.waiting) } }

    /// False when it is no longer there or its sender lost the right. From here on only `finish` or `saveFailed` ends it.
    func beginSaving(_ id: UUID) -> Bool {
        guard let index = index(of: id), !entries[index].isSaving, entries[index].sender.isAllowed() else { return false }
        entries[index].isSaving = true
        entries[index].sender.report(.saving)
        return true
    }

    /// Nothing was changed, and the user can try again.
    func saveFailed(_ id: UUID) {
        guard let index = index(of: id) else { return }
        entries[index].isSaving = false
        guard entries[index].sender.isAllowed() else { return finish(id, .interrupted) }
        entries[index].sender.report(.inReview)
    }

    func finish(_ id: UUID, _ outcome: MCPSkillProposalOutcome) {
        guard let index = index(of: id) else { return }
        let entry = entries.remove(at: index)
        entry.answer?.resume(returning: outcome)
        changed()
    }

    // MARK: The sender

    /// Every proposal whose sender isn't allowed any more.
    func dropWithdrawn() {
        for entry in entries where !entry.isSaving && !entry.sender.isAllowed() { finish(entry.proposal.id, .interrupted) }
    }

    /// The client cancelled or its channel closed. Only what a permanent connection left behind stays for the user.
    private func senderLeft(_ id: UUID) {
        guard let index = index(of: id), !entries[index].isSaving else { return }
        guard entries[index].sender.isAllowed() else { return finish(id, .interrupted) }
        entries[index].answer?.resume(returning: .interrupted)
        entries[index].answer = nil
    }

    private func index(of id: UUID) -> Int? { entries.firstIndex { $0.proposal.id == id } }
    private func changed() { onChange?(proposals) }
}

extension SkillLibraryStore {
    nonisolated func dropWithdrawnProposalsForMCP() {
        Task { @MainActor [inbox] in inbox.dropWithdrawn() }
    }

    /// Changes nothing in the library. Only what is approved is ever confirmed to the agent.
    func proposeSkillForMCP(_ proposal: MCPSkillProposal, from sender: MCPSkillProposalSender) async -> MCPSkillProposalOutcome {
        guard await inbox.hasRoom(for: sender.connection) else { return .failed(.tooMany) }
        let current: (version: MCPSkillVersion, digest: String, instruction: Data)?
        do {
            current = try approvedForMCP(name: proposal.name, checkPermit: sender.isAllowed) {
                (version: versionKey.version(of: $0.revision), digest: $0.revision.combinedDigest,
                 instruction: $0.filesByPath[SkillLimits.instructionFileName] ?? Data())
            }.first
        } catch {
            return sender.isAllowed() ? .failed(.unreadable) : .interrupted
        }
        if let version = proposal.version {
            guard let current else { return .failed(.unavailable) }
            guard current.version == version else { return .failed(.outdated) }
            guard proposal.markdown.map({ Data($0.utf8) }) != current.instruction else { return .failed(.unchanged) }
        } else if current != nil {
            return .failed(.exists)
        }
        return await inbox.submit(proposal, baseDigest: current?.digest, from: sender)
    }

    /// The version a proposal is about, read again in full. Nil for a new skill. Anything but the very version the agent read, or a
    /// free name, is an error.
    func base(of proposal: SkillProposal) throws -> SkillEditBase? {
        guard let digest = proposal.baseDigest else {
            guard try currentVersion(of: proposal.name) == nil else { throw SkillLibraryError.nameConflict(existingName: proposal.name) }
            return nil
        }
        let base = try editBase(name: proposal.name)
        guard base.isVerified, base.anchor == digest else { throw SkillLibraryError.changedUnderneath(proposal.name) }
        return base
    }
}
