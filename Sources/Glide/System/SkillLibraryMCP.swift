import Darwin
import Foundation
import GlideCore

extension SkillLibraryStore: MCPSkillStore {
    func listSkillsForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<[MCPSkillSummary], MCPSkillError> {
        do {
            let summaries = try approvedForMCP(checkPermit: checkPermit) {
                MCPSkillSummary(name: $0.document.name, description: $0.document.description)
            }
            return .success(summaries)
        } catch {
            return checkPermit() ? .failure(.unreadable) : .failure(.cancelled)
        }
    }

    func getSkillForMCP(name: String, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPSkillDetail, MCPSkillError> {
        guard (try? SkillDocument.validateName(name)) != nil else { return .failure(.invalidName) }
        do {
            let details = try approvedForMCP(name: name, checkPermit: checkPermit) { snapshot in
                MCPSkillDetail(name: snapshot.document.name, description: snapshot.document.description,
                               version: versionKey.version(of: snapshot.revision), instructions: snapshot.document.rawMarkdown,
                               roles: MCPSkillRoleSpec.from(assignments: snapshot.revision.assignments))
            }
            guard let detail = details.first else { return .failure(.unavailable) }
            return .success(detail)
        } catch {
            return checkPermit() ? .failure(.unavailable) : .failure(.cancelled)
        }
    }

    /// The whole approved skill, for a start an agent asked for. Nil for a missing, unapproved or changed one alike.
    func snapshotForMCP(name: String, checkPermit: @escaping @Sendable () -> Bool) -> VerifiedSkillSnapshot? {
        guard (try? SkillDocument.validateName(name)) != nil else { return nil }
        return try? approvedForMCP(name: name, checkPermit: checkPermit) { $0 }.first
    }

    // Unlike a local list, never recover interrupted writes. Keep attachment bytes for only one entry at a time.
    func approvedForMCP<T>(name: String? = nil, checkPermit: @escaping @Sendable () -> Bool,
                                   project: (VerifiedSkillSnapshot) -> T) throws -> [T] {
        guard checkPermit() else { throw CancellationError() }
        let rootFD = try Self.openRootFD(at: root, allowCreate: false)
        guard rootFD >= 0 else { return [] }
        defer { Darwin.close(rootFD) }
        try Self.lock(rootFD)
        guard checkPermit() else { throw CancellationError() }
        let items = try Self.openSubdirectoryFD(parentFD: rootFD, name: "items", allowCreate: false)
        guard items >= 0 else { return [] }
        defer { Darwin.close(items) }
        guard checkPermit() else { throw CancellationError() }
        let revisions = try Self.openSubdirectoryFD(parentFD: rootFD, name: "revisions", allowCreate: false)
        guard revisions >= 0 else { return [] }
        defer { Darwin.close(revisions) }

        // Match the exact directory entry even on case-insensitive volumes.
        let names = try Self.listDirectoryEntries(dirFD: items, checkPermit: checkPermit)
        return try verifiedEntries(names: names.filter { name == nil || $0 == name }, items: items, revisions: revisions,
                                   checkPermit: checkPermit, project: project)
    }
}
