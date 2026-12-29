import CryptoKit
import Foundation

/// Which approved version of a skill an agent read. The number alone doesn't tell: a skill removed and added again under the
/// same name starts from 1. A tool that acts on what the agent read takes both, as `skills_get` gave them.
public struct MCPSkillVersion: Equatable, Sendable {
    public let revision: Int
    /// Says nothing to the client. Only good for comparing.
    public let id: String

    static let keys: Set<String> = ["revision", "version_id"]

    public init(revision: Int, id: String) {
        self.revision = revision
        self.id = id
    }

    var isValid: Bool { revision >= 1 && (1...128).contains(id.utf8.count) }
    var arguments: [String: MCPJSON] { ["revision": .int(Int64(revision)), "version_id": .string(id)] }

    /// Nil when one of the two is missing or malformed.
    static func parse(_ arguments: MCPJSON) -> MCPSkillVersion? {
        guard case .int(let number)? = arguments["revision"], let revision = Int(exactly: number),
              let id = arguments["version_id"]?.string else { return nil }
        let version = MCPSkillVersion(revision: revision, id: id)
        return version.isValid ? version : nil
    }
}

/// Marks versions for as long as the app runs. The digest itself stays here: it also covers what the user assigned locally, and
/// a client could test its guesses against it. After a restart every client has to read a skill again, as it has to anyway.
public struct MCPSkillVersionKey: Sendable {
    private let key = SymmetricKey(size: .bits256)

    public init() {}

    /// - Parameter record: verified, so its digest is the one confirmed in the Keychain.
    public func version(of record: SkillRevisionRecord) -> MCPSkillVersion {
        let code = HMAC<SHA256>.authenticationCode(for: Data(record.combinedDigest.utf8), using: key)
        return MCPSkillVersion(revision: record.revision, id: Data(code).base64EncodedString())
    }
}
