import Foundation

/// One role accepted by an approved skill, described without local values, file names or accessibility labels.
public struct MCPSkillRoleSpec: Equatable, Sendable {
    public enum MaterialType: String, Equatable, Sendable {
        case text
        case image
    }

    public let key: String
    public let type: MaterialType
    public let required: Bool

    public init(key: String, type: MaterialType, required: Bool) {
        self.key = key
        self.type = type
        self.required = required
    }

    /// Maps verified local assignments to the fixed dictionary keys (`title`, `tags`, `thumbnail`, `description`, `search`).
    /// Free-form entries outside the dictionary are excluded so local values, labels or paths can never leak.
    public static func from(assignments: SkillLocalAssignments) -> [MCPSkillRoleSpec] {
        SkillReviewPlan.needs(of: assignments).roles.map { role in
            MCPSkillRoleSpec(key: role.rawValue, type: materialType(for: role), required: true)
        }
    }

    public static func materialType(for role: SkillFieldRole) -> MaterialType {
        role.kind == .image ? .image : .text
    }
}

/// Safe metadata returned by `skills_list` for one integrity-verified, approved skill.
public struct MCPSkillSummary: Equatable, Sendable {
    public let name: String
    public let description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }
}

/// Verified details returned by `skills_get` for one approved skill. Contains no attachments, file names or local values.
public struct MCPSkillDetail: Equatable, Sendable {
    public let name: String
    public let description: String
    public let version: MCPSkillVersion
    public let instructions: String
    public let roles: [MCPSkillRoleSpec]

    public init(name: String, description: String, version: MCPSkillVersion, instructions: String, roles: [MCPSkillRoleSpec]) {
        self.name = name
        self.description = description
        self.version = version
        self.instructions = instructions
        self.roles = roles
    }
}

public enum MCPSkillError: Error, Equatable, Sendable {
    case invalidName
    case unavailable
    case unreadable
    case cancelled
}

/// Storage contract for `skills_list`, `skills_get` and `skills_propose`. An agent only reads and proposes: nothing here saves,
/// removes or starts a skill.
/// The reads receive `checkPermit` so permission is re-checked inside the backing actor before disk/Keychain I/O and return.
public protocol MCPSkillStore: Sendable {
    func listSkillsForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<[MCPSkillSummary], MCPSkillError>
    func getSkillForMCP(name: String, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPSkillDetail, MCPSkillError>
    /// Puts the proposal before the user and returns once it was decided, turned away or taken back. Reports `.waiting` as soon as
    /// it was taken in.
    func proposeSkillForMCP(_ proposal: MCPSkillProposal, from sender: MCPSkillProposalSender) async -> MCPSkillProposalOutcome
    /// Some consent was taken back: every proposal whose sender isn't allowed any more goes away.
    func dropWithdrawnProposalsForMCP()
}

/// What an agent asks to start: one approved version of a skill, the goal and arguments word for word, and entries of the
/// Shelf by their identifiers. Nothing in it was looked up.
public struct MCPSkillStart: Equatable, Sendable {
    public struct Material: Equatable, Sendable {
        public let role: SkillFieldRole
        public let id: UUID

        public init(role: SkillFieldRole, id: UUID) {
            self.role = role
            self.id = id
        }
    }

    /// From the connection, never from the arguments.
    public let client: String?
    public let name: String
    /// Exactly the version the agent read.
    public let version: MCPSkillVersion
    public let goal: String
    public let arguments: [SkillReviewRequest.Argument]
    public let materials: [Material]

    public init(client: String?, name: String, version: MCPSkillVersion, goal: String, arguments: [SkillReviewRequest.Argument] = [], materials: [Material] = []) {
        self.client = client
        self.name = name
        self.version = version
        self.goal = goal
        self.arguments = arguments
        self.materials = materials
    }
}

public enum MCPSkillStage: Sendable { case waiting, inReview, running }

/// How a start ended. There is no place for a goal, a value, a path or a picture here.
public enum MCPSkillEnd: Equatable, Sendable {
    public enum Reason: Sendable {
        /// Another task, question or review is there. Nothing is queued.
        case busy
        /// This copy of Hyperglide can't start skills.
        case unsupported
        case skillUnavailable, skillChanged, roleRefused
        /// The run stopped before the user's own last step.
        case incomplete
    }

    case denied, expired, yourTurn, interrupted
    case failed(Reason)
}

/// Asks the user and, only after their own OK, runs the skill. Returns when the request is over.
public protocol MCPSkillStarter: Sendable {
    /// - Parameters:
    ///   - checkPermit: asked before every reading, effect and step.
    ///   - report: where the request is now.
    func startSkillForMCP(_ start: MCPSkillStart, checkPermit: @escaping @Sendable () -> Bool,
                          report: @escaping @Sendable (MCPSkillStage) -> Void) async -> MCPSkillEnd
}

/// Builds the Skill MCP tools: `skills_list` and `skills_get` only read, `skills_propose` and `skills_run` only ask the user.
/// Every tool requires `.skills` and re-checks `MCPPermit` before reading, inside the store, and before returning.
enum MCPSkillTools {
    static func make(store: MCPSkillStore, starter: MCPSkillStarter? = nil) -> [MCPTool] {
        [
            MCPTool(name: MCPBridge.skillsRun, grants: [.skills],
                    // Also when they turn out to be wrong: without the Shelf nobody may point at its entries.
                    alsoNeeds: { [nil, .array([])].contains($0["materials"]) ? [] : [.shelf] },
                    refuse: { arguments in
                        guard starter != nil else { return .startUnsupported }
                        if case .failure(let code) = parseStart(arguments, client: nil) { return code }
                        return nil
                    }, asksFirst: true, work: .start { arguments, permit in
                guard let starter, case .success(let start) = parseStart(arguments, client: permit.author) else {
                    return MCPOutcome(state: .failed, errorCode: .invalidArguments)
                }
                guard permit.isValid else { return MCPOutcome(state: .interrupted) }
                return outcome(await starter.startSkillForMCP(start, checkPermit: { permit.isValid }) { stage in
                    switch stage {
                    case .waiting: permit.progress(.waiting)
                    case .inReview: permit.progress(.inReview)
                    case .running: permit.progress(.running)
                    }
                })
            }),
            MCPTool(name: MCPBridge.skillsList, grants: [.skills], work: .readReply { arguments, permit in
                guard permit.isValid else { return .failure(.permissionRequired) }
                guard hasOnlyKeys(arguments, allowed: []) else { return .failure(.invalidArguments) }
                let result = await store.listSkillsForMCP { permit.isValid }
                guard permit.isValid else { return .failure(.permissionRequired) }
                switch result {
                case .success(let skills):
                    let rows = skills.compactMap { skill -> MCPJSON? in
                        guard (try? SkillDocument.validateName(skill.name)) != nil,
                              (try? SkillDocument.validateDescription(skill.description)) != nil else {
                            return nil
                        }
                        return .object([
                            "name": .string(skill.name),
                            "description": .string(skill.description),
                        ])
                    }
                    return MCPReply(isError: false, body: .object([
                        "skills": .array(rows),
                    ]))
                case .failure(.cancelled):
                    return .failure(.permissionRequired)
                case .failure(.invalidName):
                    return .failure(.invalidArguments)
                case .failure(.unavailable):
                    return .failure(.skillUnavailable)
                case .failure(.unreadable):
                    return .failure(.skillsUnreadable)
                }
            }),
            MCPTool(name: MCPBridge.skillsGet, grants: [.skills], work: .readReply { arguments, permit in
                guard permit.isValid else { return .failure(.permissionRequired) }
                guard hasOnlyKeys(arguments, allowed: ["name"]),
                      let name = arguments["name"]?.string,
                      (try? SkillDocument.validateName(name)) != nil else {
                    return .failure(.invalidArguments)
                }
                let result = await store.getSkillForMCP(name: name) { permit.isValid }
                guard permit.isValid else { return .failure(.permissionRequired) }
                switch result {
                case .success(let detail):
                    guard detail.name == name,
                          detail.version.isValid,
                          (try? SkillDocument.validateDescription(detail.description)) != nil,
                          !detail.instructions.isEmpty,
                          let roleJSON = validatedRoles(detail.roles) else {
                        return .failure(.skillUnavailable)
                    }
                    return MCPReply(isError: false, body: .object([
                        "name": .string(detail.name),
                        "description": .string(detail.description),
                        "instructions": .string(detail.instructions),
                        "roles": .array(roleJSON),
                    ].merging(detail.version.arguments) { $1 }))
                case .failure(.cancelled):
                    return .failure(.permissionRequired)
                case .failure(.invalidName):
                    return .failure(.invalidArguments)
                case .failure(.unavailable), .failure(.unreadable):
                    // Return the same code for missing, draft, tampered and unreadable skills so nothing leaks draft existence.
                    return .failure(.skillUnavailable)
                }
            }),
            MCPTool(name: MCPBridge.skillsPropose, grants: [.skills], onWithdrawal: { store.dropWithdrawnProposalsForMCP() },
                    work: .submit { arguments, permit in
                guard permit.isValid else { return MCPOutcome(state: .interrupted) }
                let proposal: MCPSkillProposal
                switch MCPSkillProposal.parse(arguments) {
                case .success(let parsed): proposal = parsed
                case .failure(let code): return MCPOutcome(state: .failed, errorCode: code)
                }
                let sender = MCPSkillProposalSender(connection: permit.connection, author: permit.author, isAllowed: { permit.isKept }) {
                    permit.progress($0.state)
                }
                return switch await store.proposeSkillForMCP(proposal, from: sender) {
                case .done: MCPOutcome(state: .done)
                case .denied: MCPOutcome(state: .denied)
                case .interrupted: MCPOutcome(state: .interrupted)
                case .failed(let failure): MCPOutcome(state: .failed, errorCode: failure.code)
                }
            }),
        ]
    }

    /// By the arguments alone. Only the keys and types that `skills_get` gives are accepted; whether this skill has the role
    /// is known later.
    private static func parseStart(_ json: MCPJSON, client: String?) -> Result<MCPSkillStart, MCPErrorCode> {
        guard hasOnlyKeys(json, allowed: MCPSkillVersion.keys.union(["session", "request_key", "name", "goal", "arguments", "materials"])),
              let name = json["name"]?.string, (try? SkillDocument.validateName(name)) != nil,
              let version = MCPSkillVersion.parse(json),
              let goal = json["goal"]?.string, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalidArguments)
        }
        var arguments: [SkillReviewRequest.Argument] = []
        if let given = json["arguments"] {
            guard case .object(let object) = given else { return .failure(.invalidArguments) }
            // JSON keeps no order, so the user always sees the same one.
            for (name, value) in object.sorted(by: { $0.key < $1.key }) {
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let value = value.string else { return .failure(.invalidArguments) }
                arguments.append(.init(name: name, value: value))
            }
        }
        guard !SkillReviewRequest(goal: goal, arguments: arguments).isTooLong else { return .failure(.startTooLong) }
        var materials: [MCPSkillStart.Material] = []
        if let given = json["materials"] {
            guard case .array(let items) = given else { return .failure(.invalidArguments) }
            for item in items {
                guard hasOnlyKeys(item, allowed: ["key", "type", "id"]), let key = item["key"]?.string, let type = item["type"]?.string,
                      let id = item["id"]?.string.flatMap(UUID.init(uuidString:)) else { return .failure(.invalidArguments) }
                guard let role = SkillFieldRole(rawValue: key), type == MCPSkillRoleSpec.materialType(for: role).rawValue,
                      !materials.contains(where: { $0.role == role }) else { return .failure(.roleRefused) }
                materials.append(.init(role: role, id: id))
            }
        }
        return .success(MCPSkillStart(client: client, name: name, version: version, goal: goal, arguments: arguments, materials: materials))
    }

    private static func outcome(_ end: MCPSkillEnd) -> MCPOutcome {
        switch end {
        case .denied: MCPOutcome(state: .denied)
        case .expired: MCPOutcome(state: .expired)
        case .yourTurn: MCPOutcome(state: .yourTurn)
        case .interrupted: MCPOutcome(state: .interrupted)
        case .failed(let reason): MCPOutcome(state: .failed, errorCode: code(for: reason))
        }
    }

    private static func code(for reason: MCPSkillEnd.Reason) -> MCPErrorCode {
        switch reason {
        case .busy: .busy
        case .unsupported: .startUnsupported
        case .skillUnavailable: .skillUnavailable
        case .skillChanged: .skillChanged
        case .roleRefused: .roleRefused
        case .incomplete: .skillIncomplete
        }
    }

    private static func validatedRoles(_ roles: [MCPSkillRoleSpec]) -> [MCPJSON]? {
        var seen = Set<SkillFieldRole>()
        var output: [MCPJSON] = []
        output.reserveCapacity(roles.count)
        for spec in roles {
            guard let role = SkillFieldRole(rawValue: spec.key),
                  spec.type == MCPSkillRoleSpec.materialType(for: role),
                  seen.insert(role).inserted else {
                return nil
            }
            output.append(.object([
                "key": .string(role.rawValue),
                "type": .string(spec.type.rawValue),
                "required": .bool(spec.required),
            ]))
        }
        return output
    }

    private static func hasOnlyKeys(_ json: MCPJSON, allowed: Set<String>) -> Bool {
        guard case .object(let object) = json else { return false }
        return Set(object.keys).isSubset(of: allowed)
    }
}
