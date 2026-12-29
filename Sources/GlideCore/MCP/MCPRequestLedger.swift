import CryptoKit
import Foundation

/// Where a request is. The names are part of the protocol.
enum MCPRequestState: String, Sendable {
    case waiting
    case inReview = "in_review"
    case denied
    case expired
    case running
    /// The rest is up to the user. Ends the request.
    case yourTurn = "your_turn"
    case done
    case interrupted
    case failed = "error"

    var isFinal: Bool { ![.waiting, .inReview, .running].contains(self) }
}

/// How a request ended. There is no place for content here, only for identifiers, SHA-256 fingerprints and a fixed error code.
struct MCPOutcome: Equatable, Sendable {
    let state: MCPRequestState
    var ids: [UUID] = []
    /// Per-UUID cryptographic fingerprint of the created result (never content or paths).
    var resultDigests: [UUID: SHA256.Digest] = [:]
    var errorCode: MCPErrorCode? = nil
}

/// The requests of one session that change something, so that a repeated one is answered and not done again. Holds
/// fingerprints, states and identifiers, never the key, the arguments or a result's content.
struct MCPRequestLedger {
    struct Request: Equatable {
        let id: UUID
        let tool: String
        /// Asked again whenever the client wants to know about the request.
        let needs: Set<MCPGrant>
        fileprivate(set) var state = MCPRequestState.running
        fileprivate(set) var cancelling = false
        fileprivate(set) var ids: [UUID] = []
        fileprivate(set) var resultDigests: [UUID: SHA256.Digest] = [:]
        fileprivate(set) var errorCode: MCPErrorCode?
    }

    enum Entry: Equatable {
        case new(Request)
        case known(Request)
        case conflict
        case full
    }

    static let limit = 1000

    private var keys: [SHA256.Digest: (fingerprint: SHA256.Digest, arguments: SHA256.Digest, request: UUID)] = [:]
    private var requests: [UUID: Request] = [:]

    subscript(id: UUID) -> Request? { requests[id] }

    enum Recalled { case unknown, same, conflict }

    /// Whether this key was used, without regard to the content of a file the arguments name.
    func recall(key: String, tool: String, arguments: MCPJSON) -> Recalled {
        guard let known = keys[SHA256.hash(data: Data(key.utf8))] else { return .unknown }
        return known.arguments == Self.fingerprint(tool, arguments) ? .same : .conflict
    }

    private static func fingerprint(_ tool: String, _ arguments: MCPJSON) -> SHA256.Digest {
        SHA256.hash(data: Data("\(tool)\n".utf8) + MCPJSON.line(arguments))
    }

    /// Registers the request before it has any effect. Only `.new` may be carried out.
    ///
    /// - Parameter content: of the file the arguments name, as it was read. The same name with other bytes is another request.
    mutating func register(key: String, tool: String, arguments: MCPJSON, content: SHA256.Digest? = nil, needs: Set<MCPGrant> = [],
                           state: MCPRequestState = .running, cancellationOf id: UUID? = nil) -> Entry {
        let key = SHA256.hash(data: Data(key.utf8))
        let named = Self.fingerprint(tool, arguments)
        let fingerprint = content.map { SHA256.hash(data: Data(named) + Data($0)) } ?? named
        if let known = keys[key], let request = requests[known.request] {
            return known.fingerprint == fingerprint ? .known(request) : .conflict
        }
        // A cancellation has its own key, but follows the original request through to its final outcome.
        if let id, let request = requests[id] {
            // Even after the retry quota is filled, reserve one stop for each still-running request.
            guard keys.count - requests.count < Self.limit || (!request.state.isFinal && !request.cancelling) else { return .full }
            keys[key] = (fingerprint, named, id)
            return .new(request)
        }
        guard id == nil, requests.count < Self.limit else { return .full }
        let request = Request(id: UUID(), tool: tool, needs: needs, state: state)
        keys[key] = (fingerprint, named, request.id)
        requests[request.id] = request
        return .new(request)
    }

    mutating func progress(_ id: UUID, _ state: MCPRequestState) {
        guard let request = requests[id], !request.state.isFinal, !request.cancelling, !state.isFinal else { return }
        requests[id]?.state = state
    }

    mutating func requestCancellation(_ id: UUID) {
        guard requests[id]?.state.isFinal == false else { return }
        requests[id]?.state = .running
        requests[id]?.cancelling = true
    }

    /// Only the worker knows whether the last effect happened before it stopped.
    mutating func finish(_ id: UUID, _ outcome: MCPOutcome) {
        guard requests[id]?.state.isFinal == false else { return }
        requests[id]?.cancelling = false
        requests[id]?.state = outcome.state.isFinal ? outcome.state : .failed
        requests[id]?.ids = outcome.ids
        requests[id]?.resultDigests = outcome.resultDigests
        requests[id]?.errorCode = outcome.state.isFinal ? outcome.errorCode : nil
    }
}
