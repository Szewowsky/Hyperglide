import Foundation

/// What an agent asks the user to change in the skill library. It carries the text of `SKILL.md` and nothing else.
public struct MCPSkillProposal: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case add(markdown: String)
        case update(MCPSkillVersion, markdown: String)
        case remove(MCPSkillVersion)
    }

    /// Of one connection, waiting for the user at the same time.
    public static let limit = 20

    public let name: String
    public let change: Change

    public init(name: String, change: Change) {
        self.name = name
        self.change = change
    }

    /// The text to save. Nil for a removal.
    public var markdown: String? {
        switch change {
        case .add(let markdown), .update(_, let markdown): markdown
        case .remove: nil
        }
    }

    /// The version the agent read. Nil for a new skill.
    public var version: MCPSkillVersion? {
        switch change {
        case .add: nil
        case .update(let version, _), .remove(let version): version
        }
    }

    /// Exactly the arguments of the operation. Anything more, such as an attachment or an assignment, is refused and not ignored.
    static func parse(_ arguments: MCPJSON) -> Result<MCPSkillProposal, MCPErrorCode> {
        guard case .object(let object) = arguments, let operation = object["operation"]?.string, let name = object["name"]?.string,
              (try? SkillDocument.validateName(name)) != nil else { return .failure(.invalidArguments) }
        let needed: Set<String>
        switch operation {
        case "add": needed = ["instructions"]
        case "update": needed = MCPSkillVersion.keys.union(["instructions"])
        case "remove": needed = MCPSkillVersion.keys
        default: return .failure(.invalidArguments)
        }
        guard Set(object.keys) == needed.union(["session", "request_key", "operation", "name"]) else { return .failure(.invalidArguments) }

        let version = MCPSkillVersion.parse(arguments)
        guard version != nil || operation == "add" else { return .failure(.invalidArguments) }
        if let version, !needed.contains("instructions") { return .success(MCPSkillProposal(name: name, change: .remove(version))) }
        guard let markdown = object["instructions"]?.string else { return .failure(.invalidArguments) }
        guard (try? SkillDocument.parse(markdown: markdown, expectedFolderName: name)) != nil else { return .failure(.skillInvalid) }
        return .success(MCPSkillProposal(name: name, change: version.map { .update($0, markdown: markdown) } ?? .add(markdown: markdown)))
    }
}

/// Who proposes, and whether that still counts.
public struct MCPSkillProposalSender: Sendable {
    public enum Progress: Sendable {
        case waiting, inReview, saving

        var state: MCPRequestState {
            switch self {
            case .waiting: .waiting
            case .inReview: .inReview
            case .saving: .running
            }
        }
    }

    public let connection: MCPConnection.ID
    /// From the authenticated connection, never from the arguments. A one-time connection chose this name itself.
    public let author: String?
    /// Asks the consent as it is now. False for good once it was taken back, the client cancelled, or a one-time connection closed
    /// its channel. A permanent connection may close its channel: its proposal can wait without it.
    public let isAllowed: @Sendable () -> Bool
    public let report: @Sendable (Progress) -> Void

    public init(connection: MCPConnection.ID, author: String?, isAllowed: @escaping @Sendable () -> Bool,
                report: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.connection = connection
        self.author = author
        self.isAllowed = isAllowed
        self.report = report
    }
}

/// How a proposal ended. The client learns only this, nothing of the review or the library.
public enum MCPSkillProposalOutcome: Equatable, Sendable {
    public enum Failure: Equatable, Sendable {
        case tooMany
        /// An approved skill has this name.
        case exists
        /// The version the agent read isn't the current one, or no longer.
        case outdated
        case unchanged
        /// No approved skill has this name. The same whether there is none or it couldn't be verified.
        case unavailable
        case unreadable

        var code: MCPErrorCode {
            switch self {
            case .tooMany: .tooManyProposals
            case .exists: .skillExists
            case .outdated: .skillChanged
            case .unchanged: .skillUnchanged
            case .unavailable: .skillUnavailable
            case .unreadable: .skillsUnreadable
            }
        }
    }

    case done
    case denied
    case interrupted
    case failed(Failure)
}
