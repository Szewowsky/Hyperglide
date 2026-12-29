import CryptoKit
import Foundation

/// Fixed limits for the “From agents” group on the Shelf.
public enum MCPShelfLimits {
    public static let maxTextBytes = 64 * 1024
    public static let maxAgentEntries = 200
    public static let maxAgentGroupBytes: Int64 = 500 * 1024 * 1024
    public static let maxListPageSize = 100
    public static let defaultListPageSize = 100
    /// Of the file as the agent saved it.
    public static let maxImageBytes = 10 * 1024 * 1024
    public static let maxImagePixels = 16_000_000
    /// The longer side, in pixels.
    public static let maxPreviewSide = 2048
    public static let maxPreviewBytes = 1024 * 1024
}

/// One Shelf entry as MCP sees it. `shelf_list` emits safe metadata only (no title, source or body);
/// `text` and `caption` are populated only by `shelf_get`.
public struct MCPShelfEntry: Equatable, Sendable {
    public let id: UUID
    public let isFromAgent: Bool
    public let type: String
    public let author: String?
    public let position: Int?
    public let typePosition: Int?
    public let agentNumber: Int?
    public let created: Date
    public let byteSize: Int
    public let text: String?
    public let caption: String?
    public let hasImage: Bool
    /// A JPEG up to `maxPreviewSide` and `maxPreviewBytes`. Only from `shelf_get`.
    public let preview: Data?
    /// The untouched file behind the preview.
    public let original: MCPShelfOriginal?

    public init(id: UUID, isFromAgent: Bool, type: String, author: String?,
                position: Int?, typePosition: Int?, agentNumber: Int?, created: Date,
                byteSize: Int, text: String? = nil, caption: String? = nil,
                hasImage: Bool = false, preview: Data? = nil, original: MCPShelfOriginal? = nil) {
        self.id = id
        self.isFromAgent = isFromAgent
        self.type = type
        self.author = author
        self.position = position
        self.typePosition = typePosition
        self.agentNumber = agentNumber
        self.created = created
        self.byteSize = byteSize
        self.text = text
        self.caption = caption
        self.hasImage = hasImage
        self.preview = preview
        self.original = original
    }
}

public struct MCPShelfOriginal: Equatable, Sendable {
    /// `png` or `jpeg`.
    public let format: String
    public let width: Int
    public let height: Int
    public let byteSize: Int

    public init(format: String, width: Int, height: Int, byteSize: Int) {
        self.format = format
        self.width = width
        self.height = height
        self.byteSize = byteSize
    }
}

public struct MCPShelfList: Equatable, Sendable {
    public let entries: [MCPShelfEntry]
    public let agentCount: Int
    public let agentLimit: Int
    public let agentBytes: Int64
    public let agentBytesLimit: Int64

    public init(entries: [MCPShelfEntry], agentCount: Int, agentLimit: Int, agentBytes: Int64, agentBytesLimit: Int64) {
        self.entries = entries
        self.agentCount = agentCount
        self.agentLimit = agentLimit
        self.agentBytes = agentBytes
        self.agentBytesLimit = agentBytesLimit
    }
}

/// Identifier and cryptographic fingerprint of an entry committed by `shelf_add`.
public struct MCPShelfSaved: Equatable, Sendable {
    public let id: UUID
    public let digest: SHA256.Digest

    public init(id: UUID, digest: SHA256.Digest) {
        self.id = id
        self.digest = digest
    }
}

public enum MCPShelfError: Error, Equatable, Sendable {
    case notFound
    case unavailable
    case shelfUnreadable
    case empty
    case textTooLarge
    case shelfFull
    case imageInvalid
    case imageTooLarge
    case cancelled
}

/// Pure storage contract for `shelf_list`, `shelf_get` and `shelf_add`. No pasteboard access, no edit or delete.
/// Every method receives `checkPermit` so permission is re-checked inside the backing actor before disk I/O and commit.
public protocol MCPShelfStore: Sendable {
    func listForMCP(checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfList, MCPShelfError>
    func getForMCP(id: UUID, checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfEntry, MCPShelfError>
    /// `checkPermit` is invoked right before the atomic commit point. Once committed, returns `.success(saved)`.
    func addAgentTextForMCP(text: String, author: String?,
                            checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError>
    /// The bytes of a file, not yet known to be an image. Keeps exactly them, and a preview made from them.
    func addAgentImageForMCP(_ data: Data, author: String?,
                             checkPermit: @escaping @Sendable () -> Bool) async -> Result<MCPShelfSaved, MCPShelfError>
    func verifyAgentEntriesForMCP(ids: [UUID], expectedDigests: [UUID: SHA256.Digest],
                                  checkPermit: @escaping @Sendable () -> Bool) async -> Bool
}

/// Builds the Shelf MCP tools (`shelf_list`, `shelf_get`, `shelf_add`).
/// Every tool requires `.shelf` and re-checks `MCPPermit` before reading, inside the actor, before mutating and before returning.
enum MCPShelfTools {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func make(store: MCPShelfStore) -> [MCPTool] {
        [
            MCPTool(name: MCPBridge.shelfList, grants: [.shelf], tellsFolder: true, work: .readReply { arguments, permit in
                guard permit.isValid else { return .failure(.permissionRequired) }
                guard hasOnlyKeys(arguments, allowed: ["cursor", "limit"]) else { return .failure(.invalidArguments) }
                let cursor = arguments["cursor"]?.string.flatMap(UUID.init(uuidString:))
                guard arguments["cursor"] == nil || cursor != nil else { return .failure(.invalidArguments) }
                let limit: Int
                if let limitValue = arguments["limit"] {
                    guard case .int(let rawLimit) = limitValue,
                          rawLimit >= 1,
                          rawLimit <= Int64(MCPShelfLimits.maxListPageSize) else {
                        return .failure(.invalidArguments)
                    }
                    limit = Int(rawLimit)
                } else {
                    limit = MCPShelfLimits.defaultListPageSize
                }
                let result = await store.listForMCP { permit.isValid }
                guard permit.isValid else { return .failure(.permissionRequired) }
                switch result {
                case .success(let list):
                    // A folder that now stands at the same path is another one: its path wasn't approved.
                    let folder: Folder = permit.folder.map { $0.isCurrent ? .ready($0.path) : .unavailable } ?? .none
                    return paginatedListReply(list, folder: folder, cursor: cursor, limit: limit)
                case .failure(.cancelled):
                    return .failure(.permissionRequired)
                case .failure(let error):
                    return .failure(mapError(error))
                }
            }),
            MCPTool(name: MCPBridge.shelfGet, grants: [.shelf], work: .readReply { arguments, permit in
                guard permit.isValid else { return .failure(.permissionRequired) }
                guard hasOnlyKeys(arguments, allowed: ["id"]),
                      let rawID = arguments["id"]?.string,
                      let id = UUID(uuidString: rawID) else {
                    return .failure(.invalidArguments)
                }
                let result = await store.getForMCP(id: id) { permit.isValid }
                guard permit.isValid else { return .failure(.permissionRequired) }
                switch result {
                case .success(let entry):
                    return MCPReply(isError: false, body: json(for: entry, includeBody: true),
                                    image: entry.preview.map { MCPImage(mimeType: "image/jpeg", data: $0) })
                case .failure(.cancelled):
                    return .failure(.permissionRequired)
                case .failure(let error):
                    return .failure(mapError(error))
                }
            }),
            MCPTool(
                name: MCPBridge.shelfAdd,
                grants: [.shelf],
                verify: { ids, digests, permit in
                    guard permit.isValid, !ids.isEmpty else { return false }
                    let ok = await store.verifyAgentEntriesForMCP(ids: ids, expectedDigests: digests) {
                        permit.isValid
                    }
                    guard permit.isValid else { return false }
                    return ok
                },
                file: MCPTool.File(
                    isNamed: { $0["file"] != nil },
                    read: { arguments, permit in
                        guard hasOnlyKeys(arguments, allowed: ["session", "request_key", "file"]),
                              let name = arguments["file"]?.string else { return .failure(.invalidArguments) }
                        guard let folder = permit.folder else { return .failure(.folderNotShared) }
                        do {
                            return .success(try folder.read(name, limit: MCPShelfLimits.maxImageBytes) { permit.isValid })
                        } catch {
                            return .failure(mapError(error as? MCPFolder.FileProblem ?? .unreadable))
                        }
                    },
                    save: { data, permit in
                        guard permit.isValid else { return MCPOutcome(state: .interrupted) }
                        return outcome(await store.addAgentImageForMCP(data, author: permit.author) { permit.isValid })
                    }
                ),
                work: .change { arguments, permit in
                    guard permit.isValid else { return MCPOutcome(state: .interrupted) }
                    guard hasOnlyKeys(arguments, allowed: ["session", "request_key", "text"]),
                          let text = arguments["text"]?.string else {
                        return MCPOutcome(state: .failed, errorCode: .invalidArguments)
                    }
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return MCPOutcome(state: .failed, errorCode: .invalidArguments)
                    }
                    guard text.utf8.count <= MCPShelfLimits.maxTextBytes else {
                        return MCPOutcome(state: .failed, errorCode: .textTooLarge)
                    }
                    return outcome(await store.addAgentTextForMCP(text: text, author: permit.author) { permit.isValid })
                }
            ),
        ]
    }

    private static func outcome(_ result: Result<MCPShelfSaved, MCPShelfError>) -> MCPOutcome {
        switch result {
        case .success(let saved):
            // Once the entry is committed on disk, always report done with its UUID and fingerprint even if cancelled.
            MCPOutcome(state: .done, ids: [saved.id], resultDigests: [saved.id: saved.digest])
        case .failure(.cancelled):
            MCPOutcome(state: .interrupted)
        case .failure(let error):
            MCPOutcome(state: .failed, errorCode: mapError(error))
        }
    }

    private enum Folder {
        case none, unavailable
        case ready(String)
    }

    private static func hasOnlyKeys(_ json: MCPJSON, allowed: Set<String>) -> Bool {
        guard case .object(let object) = json else { return false }
        return Set(object.keys).isSubset(of: allowed)
    }

    private static func paginatedListReply(_ list: MCPShelfList, folder: Folder, cursor: UUID?, limit: Int) -> MCPReply {
        let start: Int
        if let cursor {
            guard let last = list.entries.firstIndex(where: { $0.id == cursor }) else { return .failure(.invalidArguments) }
            start = last + 1
        } else {
            start = 0
        }
        let worstCursor: MCPJSON = .string(String(repeating: "0", count: 36))
        var runningBytes = MCPJSON.line(MCPFrame(
            kind: .result, id: Int.max, reply: makeListReply(entries: [], list: list, folder: folder, nextCursor: worstCursor)
        )).count
        var page: [MCPJSON] = []
        var end = start
        while end < list.entries.count, page.count < limit {
            let candidate = json(for: list.entries[end], includeBody: false)
            let entryBytes = MCPJSON.line(candidate).count + (page.isEmpty ? 0 : 1)
            if runningBytes + entryBytes > MCPBridge.frameLimit {
                if page.isEmpty { return .failure(.resultTooLarge) }
                break
            }
            page.append(candidate)
            runningBytes += entryBytes
            end += 1
        }
        let next: MCPJSON = end < list.entries.count ? .string(list.entries[end - 1].id.uuidString.lowercased()) : .null
        return makeListReply(entries: page, list: list, folder: folder, nextCursor: next)
    }

    private static func makeListReply(entries: [MCPJSON], list: MCPShelfList, folder: Folder, nextCursor: MCPJSON) -> MCPReply {
        let (path, status): (MCPJSON, String) = switch folder {
        case .none: (.null, "none")
        case .unavailable: (.null, "unavailable")
        case .ready(let path): (.string(path), "ready")
        }
        return MCPReply(isError: false, body: .object([
            "entries": .array(entries),
            "next_cursor": nextCursor,
            "agent_count": .int(Int64(list.agentCount)),
            "agent_limit": .int(Int64(list.agentLimit)),
            "agent_bytes": .int(list.agentBytes),
            "agent_bytes_limit": .int(list.agentBytesLimit),
            "folder": path,
            "folder_status": .string(status),
        ]))
    }

    private static func mapError(_ error: MCPShelfError) -> MCPErrorCode {
        switch error {
        case .notFound: .entryNotFound
        case .unavailable: .unavailable
        case .shelfUnreadable: .shelfUnreadable
        case .empty: .invalidArguments
        case .textTooLarge: .textTooLarge
        case .shelfFull: .shelfFull
        case .imageInvalid: .imageInvalid
        case .imageTooLarge: .imageTooLarge
        case .cancelled: .unavailable
        }
    }

    private static func mapError(_ problem: MCPFolder.FileProblem) -> MCPErrorCode {
        switch problem {
        case .folderChanged: .folderUnavailable
        case .invalidName, .refused: .fileRefused
        case .notFound: .fileNotFound
        case .tooLarge: .imageTooLarge
        case .unreadable: .fileUnreadable
        case .cancelled: .permissionRequired
        }
    }

    private static func json(for entry: MCPShelfEntry, includeBody: Bool) -> MCPJSON {
        // Safe metadata only for `shelf_list`: never include body-derived `title` or private `source`.
        var object: [String: MCPJSON] = [
            "id": .string(entry.id.uuidString.lowercased()),
            "group": .string(entry.isFromAgent ? "agent" : "user"),
            "type": .string(entry.type),
            "author": entry.author.map(MCPJSON.string) ?? .null,
            "created": .string(formatter.string(from: entry.created)),
            "byte_size": .int(Int64(entry.byteSize)),
        ]
        if let position = entry.position {
            object["position"] = .int(Int64(position))
        }
        if let typePosition = entry.typePosition {
            object["type_position"] = .int(Int64(typePosition))
        }
        if let agentNumber = entry.agentNumber {
            object["agent_position"] = .int(Int64(agentNumber))
            object["label"] = .string("A\(agentNumber)")
        }
        if includeBody {
            object["has_image"] = .bool(entry.hasImage)
            if let original = entry.original {
                object["original"] = .object([
                    "format": .string(original.format), "width": .int(Int64(original.width)), "height": .int(Int64(original.height)),
                    "byte_size": .int(Int64(original.byteSize)),
                ])
            }
            if let text = entry.text {
                object["text"] = .string(text)
            }
            if let caption = entry.caption, !caption.isEmpty {
                object["caption"] = .string(caption)
            }
        }
        return .object(object)
    }
}
