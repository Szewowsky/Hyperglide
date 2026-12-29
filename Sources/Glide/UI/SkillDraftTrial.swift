import Foundation
import GlideCore

/// Trying a draft that isn't saved. It goes through the same private review and OK as an approved skill, and nothing here
/// writes to the library or the Keychain.
extension SkillLibrary {
    /// Opens the review with exactly the bytes and assignments the user has just looked at.
    @discardableResult
    func tryDraft() -> Bool {
        guard !isSaving, let review, draft?.proposal == nil, let id = draft?.id, let snapshot = try? draftSnapshot(id) else { return false }
        return review.open(snapshot, request: SkillReviewRequest(origin: .draft)) { [weak self] _ in
            guard let self else { throw SkillLibraryError.notFound(snapshot.document.name) }
            if let base = self.draft?.base { try await self.store.verifyTrialBase(base) }
            return try self.draftSnapshot(id)
        }
    }

    /// Fails once the draft is edited, saved or thrown away. Then its review ends as for any changed skill.
    private func draftSnapshot(_ id: UUID) throws -> VerifiedSkillSnapshot {
        guard let draft, draft.id == id, draft.hasReviewedExactBytes(), let markdown = draft.reviewedMarkdown,
              let assignments = draft.reviewedAssignments else { throw SkillLibraryError.notFound("") }
        let data = Data(markdown.utf8)
        let document = try SkillDocument.parse(data: data)
        var files = draft.draftFiles ?? [:]
        files[SkillLimits.instructionFileName] = data
        // Revision 0 and a fixed date: it stands for no approval.
        let record = SkillRevisionRecord(skillName: document.name, revision: 0,
                                         manifest: try .compute(files: files.map { ($0.key, $0.value) }),
                                         assignments: assignments, approvedAt: Date(timeIntervalSince1970: 0), author: "draft")
        return VerifiedSkillSnapshot(document: document, revision: record, filesByPath: files)
    }
}
