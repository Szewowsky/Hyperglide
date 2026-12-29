import Foundation

/// What the MCP helper and the app agree on. The helper speaks MCP over stdio with a client such as Claude Code; the
/// app is reached over a socket in a private folder, never over a network port.
public enum MCPBridge {
    /// Version of the helper–app conversation. Both sides must have the same one. Raise it with every change of
    /// `MCPFrame` or of a tool's schema: after an update, a helper started by a client keeps running the old code.
    public static let version = 11

    /// Signing identifiers, used to recognize the other side.
    public static let appIdentifier = "app.hyperglide.mac"
    public static let helperIdentifier = "app.hyperglide.mac.mcp"

    /// One message between the helper and the app.
    static let frameLimit = 512 * 1024 // 64 KiB of text can take 384 KiB after JSON escaping.
    /// The same for an answer with a picture: up to `MCPShelfLimits.maxPreviewBytes` in Base64, and the text beside it.
    static let imageFrameLimit = 1536 * 1024
    // Leave room for control messages even if the helper is blocked writing a preview to stdout.
    static let pendingShelfReads = 3
    /// How long either side waits for the other's first message.
    static let handshakeTimeout: TimeInterval = 5

    /// ~/Library/Application Support/Hyperglide/MCP
    public static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Hyperglide/MCP", directoryHint: .isDirectory)
    }

    /// Where a client's private storage puts the secret of a permanent connection for the helper.
    public static let secretVariable = "HYPERGLIDE_MCP_SECRET"

    /// Where T3 Code tells every server it starts which conversation it is for.
    public static let conversationVariable = "T3CODE_THREAD_ID"

    static let pairStatus = "pair_status"
    static let requestStatus = "request_status"
    static let requestCancel = "request_cancel"
    static let shelfList = "shelf_list"
    static let shelfGet = "shelf_get"
    static let shelfAdd = "shelf_add"
    static let skillsList = "skills_list"
    static let skillsGet = "skills_get"
    static let skillsPropose = "skills_propose"
    static let skillsRun = "skills_run"

    /// Every tool ready in this version, the same before and after pairing. Descriptions are for the client's model. Those for
    /// tasks are apart (`MCPTaskTools.tools`): not every client gets them.
    static let tools: [MCPJSON] = [
        .object([
            "name": .string(pairStatus),
            "title": .string("Hyperglide pairing"),
            "description": .string("""
                Shows whether this connection is paired with Hyperglide on this Mac. If it isn't, returns a six-digit \
                code. Show the code to the user and ask them to compare it with the card in Hyperglide and approve it \
                there. Call again to see the result. The code itself gives no access.
                """),
            "inputSchema": .object(["type": .string("object"), "additionalProperties": .bool(false)]),
        ]),
        .object([
            "name": .string(requestStatus),
            "title": .string("State of a Hyperglide request"),
            "description": .string("""
                Returns the state of a request made earlier on this connection: waiting, in_review, denied, expired, \
                running, your_turn, done, interrupted or error, with the identifiers of what it created. If an answer \
                was lost, repeat the request with the same request_key instead: it isn't done twice.
                """),
            "inputSchema": schema(["request_id"]),
        ]),
        .object([
            "name": .string(requestCancel),
            "title": .string("Cancel a Hyperglide request"),
            "description": .string("""
                Asks a request on this connection to stop. Use a new request_key and reuse it for retries. While \
                cancelling is true, check request_status until the outcome is final. Completed effects stay done.
                """),
            "inputSchema": schema(["session", "request_id", "request_key"]),
        ]),
        .object([
            "name": .string(shelfList),
            "title": .string("List Hyperglide Shelf entries"),
            "description": .string("""
                Lists entries on the Hyperglide Shelf with safe metadata only: UUID, group (user or agent), type, \
                author, numbering (A1, A2 for agent entries; position and type_position for user entries), creation \
                date, and size. Requires the Shelf permission. Returns no entry titles, bodies or private source names. \
                folder is the folder the user shares with this connection for images to add with shelf_add, or null: \
                folder_status is then none (the user can choose one in Hyperglide) or unavailable (it was moved or \
                replaced and the user has to choose it again). Supports pagination via optional cursor and limit (1-100).
                """),
            "inputSchema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "cursor": .object(["type": .string("string")]),
                    "limit": .object([
                        "type": .string("integer"),
                        "minimum": .int(1),
                        "maximum": .int(Int64(MCPShelfLimits.maxListPageSize)),
                    ]),
                ]),
            ]),
        ]),
        .object([
            "name": .string(shelfGet),
            "title": .string("Read a Hyperglide Shelf entry"),
            "description": .string("""
                Returns a single Hyperglide Shelf entry by its UUID, including the text of a text entry or a preview of an \
                image, up to 2048 px. For an image added by an agent, original describes the untouched file that \
                Hyperglide keeps. Requires the Shelf permission.
                """),
            "inputSchema": schema(["id"]),
        ]),
        .object([
            "name": .string(shelfAdd),
            "title": .string("Add text or an image to the Hyperglide Shelf"),
            "description": .string("""
                Adds one entry to the “From agents” group on the Hyperglide Shelf and returns its UUID. Give either text \
                (up to 64 KiB UTF-8) or file, never both. For an image, save a PNG or JPEG (up to 10 MiB and 16 million \
                pixels) in the folder from shelf_list and give file as its name relative to that folder. Absolute paths, \
                “..” and links are refused. Hyperglide keeps the exact bytes and leaves the file in place. The author \
                comes from this connection. Agents can't edit or delete entries. Reuse the same session and request_key \
                on retry to get the original UUID without creating a duplicate. A changed file under the same key is a conflict.
                """),
            "inputSchema": schema(["session", "request_key"], optional: ["text", "file"]),
        ]),
        .object([
            "name": .string(skillsList),
            "title": .string("List approved Hyperglide skills"),
            "description": .string("""
                Lists names and descriptions of verified, approved Hyperglide skills only. Unverified drafts, attachments \
                and local values are excluded. Requires the Skills permission.
                """),
            "inputSchema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
            ]),
        ]),
        .object([
            "name": .string(skillsGet),
            "title": .string("Read an approved Hyperglide skill and its roles"),
            "description": .string("""
                Returns one verified, approved Hyperglide skill by name: name, description, revision (local revision \
                number), version_id (an opaque mark of exactly this version, valid until Hyperglide restarts), \
                instructions (the verified SKILL.md text) and roles. Each role has key (title, tags, description, \
                search or thumbnail), type (text or image; supply tags as text separated by commas or newlines) and \
                required (boolean), without local values, file names or accessibility labels. Other required inputs may \
                need local selection and are omitted. Attachments aren't returned automatically. Requires the Skills permission.
                """),
            "inputSchema": schema(["name"]),
        ]),
        .object([
            "name": .string(skillsPropose),
            "title": .string("Propose a change to the Hyperglide skills"),
            "description": .string("""
                Asks the user to add, update or remove one Hyperglide skill. Nothing is saved, removed or started by this \
                call: the proposal waits in the Skills window until the user reviews and decides it, which can take long. \
                operation is add, update or remove. For add give name and instructions, the whole SKILL.md text with the same \
                name in it. For add and update: \(SkillAuthoring.guidance) \
                For update preserve metadata and give revision and version_id, both from the same skills_get answer. For remove give \
                name, revision and version_id. Any other version than the current one ends with skill_changed. \
                Attachments of an updated skill stay as they are, and new ones can only be imported by the user. Returns a \
                request_id with state waiting. Check request_status now and then: in_review, done, denied, interrupted or \
                error. A changed skill needs a new skills_get and a new proposal. Up to \(MCPSkillProposal.limit) proposals of \
                a connection can wait at once. Reuse the same session and request_key on retry. Requires the Skills permission.
                """),
            "inputSchema": .object([
                "type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object([
                    "session": .object(["type": .string("string")]),
                    "request_key": .object(["type": .string("string")]),
                    "operation": .object(["type": .string("string"), "enum": .array(["add", "update", "remove"].map(MCPJSON.string))]),
                    "name": .object(["type": .string("string")]),
                    "revision": .object(["type": .string("integer"), "minimum": .int(1)]),
                    "version_id": .object(["type": .string("string")]),
                    "instructions": .object(["type": .string("string")]),
                ]),
                "required": .array(["session", "request_key", "operation", "name"].map(MCPJSON.string)),
            ]),
        ]),
        .object([
            "name": .string(skillsRun),
            "title": .string("Ask to start a Hyperglide skill"),
            "description": .string("""
                Asks the user to start one approved skill and returns the request's identifier and state at once. The first \
                question only offers to open the private review: while it waits, neither the Shelf nor any form is read. \
                Opening it reads the Shelf entries you point at, the form is read only after the user chooses its window, \
                and nothing starts before a separate approval. Give name, revision and version_id, both from the same \
                skills_get answer, the goal, and optional arguments (goal and arguments together up to 4 KiB). Any other \
                version than the current one ends with skill_changed. \
                materials may point at Shelf entries by UUID, only with a key and type from skills_get; this also needs the \
                Shelf permission for the whole run. The user adds whatever is missing. Follow request_status: waiting, \
                in_review, running, then denied, expired, your_turn, interrupted or error. your_turn ends the request: the \
                user does the last step. Only states and general codes are returned, never values or results. busy means \
                that nothing was queued. Reuse session and request_key on retry; a repeated request starts nothing again.
                """),
            "inputSchema": .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "session": .object(["type": .string("string")]),
                    "request_key": .object(["type": .string("string")]),
                    "name": .object(["type": .string("string")]),
                    "revision": .object(["type": .string("integer"), "minimum": .int(1)]),
                    "version_id": .object(["type": .string("string")]),
                    "goal": .object(["type": .string("string")]),
                    "arguments": .object(["type": .string("object"), "additionalProperties": .object(["type": .string("string")])]),
                    "materials": .object(["type": .string("array"), "items": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "properties": .object([
                            "key": .object(["type": .string("string"), "enum": .array(SkillFieldRole.allCases.map { .string($0.rawValue) })]),
                            "type": .object(["type": .string("string"), "enum": .array([.string("text"), .string("image")])]),
                            "id": .object(["type": .string("string")]),
                        ]),
                        "required": .array([.string("key"), .string("type"), .string("id")]),
                    ])]),
                ]),
                "required": .array(["session", "request_key", "name", "revision", "version_id", "goal"].map(MCPJSON.string)),
            ]),
        ]),
    ]

    private static func schema(_ required: [String], optional: [String] = []) -> MCPJSON {
        .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object(Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, MCPJSON.object(["type": .string("string")])) })),
            "required": .array(required.map(MCPJSON.string)),
        ])
    }
}

/// One line of JSON between the helper and the app.
///
/// `kind`, `version` and `code` of `hello`, `welcome` and `refused` must keep their meaning in every version: they are
/// how an old helper learns that it is old.
struct MCPFrame: Codable, Equatable {
    enum Kind: String, Codable {
        case hello, welcome, refused, call, result
        /// The client no longer waits for the call `id`. Only for `task_wait`, where it means a stop.
        case cancel
    }

    var kind: Kind
    var version: Int?
    /// What the client says about itself. Shown to the user, never a reason to allow anything.
    var client: String?
    var connection: String?
    /// Only of a permanent connection, and only to an app whose signature was checked. Never shown or logged.
    var secret: String?
    var code: String?
    var id: Int?
    var tool: String?
    var arguments: MCPJSON?
    /// Only with a tool for tasks.
    var caller: MCPTaskCaller?
    var reply: MCPReply?
}

/// The answer to one tool call.
struct MCPReply: Codable, Equatable, Sendable {
    var isError: Bool
    var body: MCPJSON
    /// Shown to the client's model beside `body`.
    var image: MCPImage? = nil

    static func failure(_ code: MCPErrorCode) -> MCPReply {
        MCPReply(isError: true, body: .object(["code": .string(code.rawValue), "message": .string(code.text)]))
    }
}

/// A picture as MCP carries it.
struct MCPImage: Codable, Equatable, Sendable {
    let mimeType: String
    let data: Data
}

/// Stable codes a client can act on, with a sentence its model can pass on to the user.
///
/// The app uses its selected language. The separate helper defaults to the system language.
enum MCPErrorCode: String, Error, Codable, CaseIterable, Sendable {
    // From the helper, without the app.
    case appNotRunning = "app_not_running"
    case appUntrusted = "app_untrusted"
    case helperUnsigned = "helper_unsigned"
    case channelLost = "channel_lost"
    case notConnected = "not_connected"
    case requestTooLarge = "request_too_large"
    case resultTooLarge = "result_too_large"
    // From the app, before any tool.
    case versionMismatch = "version_mismatch"
    case helperUntrusted = "helper_untrusted"
    case pairingRequired = "pairing_required"
    case missingSecret = "missing_secret"
    case verificationUnavailable = "verification_unavailable"

    // From the app, about one call.
    case unknownTool = "unknown_tool"
    case permissionRequired = "permission_required"
    case requestNotFound = "request_not_found"
    case sessionMismatch = "session_mismatch"
    case requestKeyRequired = "request_key_required"
    case requestConflict = "request_conflict"
    case tooManyRequests = "too_many_requests"
    case invalidArguments = "invalid_arguments"
    case textTooLarge = "text_too_large"
    case entryNotFound = "entry_not_found"
    case unavailable = "unavailable"
    case shelfFull = "shelf_full"
    case shelfUnreadable = "shelf_unreadable"
    case folderNotShared = "folder_not_shared"
    case folderUnavailable = "folder_unavailable"
    case fileNotFound = "file_not_found"
    case fileRefused = "file_refused"
    case fileUnreadable = "file_unreadable"
    case imageInvalid = "image_invalid"
    case imageTooLarge = "image_too_large"
    case skillUnavailable = "skill_unavailable"
    case skillsUnreadable = "skills_unreadable"
    case skillInvalid = "skill_invalid"
    case skillExists = "skill_exists"
    case skillChanged = "skill_changed"
    case skillUnchanged = "skill_unchanged"
    case tooManyProposals = "too_many_proposals"
    case busy
    case startUnsupported = "start_unsupported"
    case startTooLong = "start_too_long"
    case roleRefused = "role_refused"
    case skillIncomplete = "skill_incomplete"
    case clientUnsupported = "client_unsupported"
    case accessOff = "access_off"
    case appNotAllowed = "app_not_allowed"
    case taskNotFound = "task_not_found"

    var text: String { text(in: L10n.currentLanguage) }

    func text(in language: ResolvedInterfaceLanguage) -> String {
        let (english, polish) = texts
        return language == .polish ? polish : english
    }

    private var texts: (String, String) {
        switch self {
        case .appNotRunning:
            ("Open Hyperglide and try again.", "Otwórz Hyperglide i spróbuj ponownie.")
        case .appUntrusted:
            ("Could not verify Hyperglide. Nothing was sent. Restart Hyperglide and try again.",
             "Nie udało się potwierdzić tożsamości Hyperglide. Nic nie wysłano. Uruchom Hyperglide ponownie i spróbuj jeszcze raz.")
        case .helperUnsigned:
            ("This copy of the helper isn't signed by Hyperglide's publisher. Reinstall Hyperglide.",
             "Ta kopia pomocnika nie ma podpisu wydawcy Hyperglide. Zainstaluj Hyperglide ponownie.")
        case .notConnected:
            ("Could not connect to Hyperglide. Nothing was sent.", "Nie udało się połączyć z Hyperglide. Nie wysłano prośby.")
        case .requestTooLarge:
            ("The request is too large. Nothing was done.", "Prośba jest za duża. Nic nie wykonano.")
        case .resultTooLarge:
            ("The result is too large to return. Check the outcome in Hyperglide.",
             "Wynik jest za duży do przekazania. Sprawdź rezultat w Hyperglide.")
        case .channelLost:
            ("The connection to Hyperglide was lost. The result is unknown and nothing will be repeated. Check it in Hyperglide.",
             "Połączenie z Hyperglide zostało przerwane. Wynik jest nieznany i nic nie zostanie powtórzone. Sprawdź go w Hyperglide.")
        case .versionMismatch:
            ("The helper and Hyperglide have different versions. Restart the client. If the problem persists, update and restart Hyperglide.",
             "Wersje pomocnika i Hyperglide są różne. Uruchom klienta ponownie. Jeśli problem wróci, zaktualizuj i uruchom ponownie Hyperglide.")
        case .helperUntrusted:
            ("Hyperglide couldn't verify the helper. Restart the client. If the problem persists, reinstall Hyperglide.",
             "Hyperglide nie potwierdził podpisu pomocnika. Uruchom klienta ponownie. Jeśli problem wróci, zainstaluj Hyperglide ponownie.")
        case .missingSecret:
            ("The server entry is missing its connection key. Check the Secret variable in Settings → Tools.",
             "We wpisie serwera brakuje klucza połączenia. Sprawdź zmienną oznaczoną jako Secret w Settings → Tools.")
        case .verificationUnavailable:
            ("Couldn't verify this connection. Try pairing again when Keychain is available. If this keeps happening, restart Hyperglide.",
             "Nie udało się sprawdzić połączenia. Ponów parowanie, gdy pęk kluczy będzie dostępny. Jeśli problem wróci, uruchom Hyperglide ponownie.")
        case .pairingRequired:
            ("This connection isn't paired. Call pair_status first.",
             "To połączenie nie jest sparowane. Najpierw wywołaj pair_status.")
        case .unknownTool:
            ("Hyperglide has no such tool.", "Hyperglide nie ma takiego narzędzia.")
        case .permissionRequired:
            ("This connection isn't allowed to do that. You can turn it on in Hyperglide.",
             "To połączenie nie ma na to zgody. Możesz ją włączyć w Hyperglide.")
        case .requestNotFound:
            ("This connection has no such request.", "To połączenie nie ma takiej prośby.")
        case .sessionMismatch:
            ("The session is missing or belongs to an earlier connection. Nothing was done. Get the current one from pair_status.",
             "Brakuje sesji albo pochodzi ona z innego połączenia. Nic nie wykonano. Bieżącą podaje pair_status.")
        case .requestKeyRequired:
            ("The request needs request_key, 1 to 128 characters. Nothing was done.",
             "Prośba wymaga request_key, od 1 do 128 znaków. Nic nie wykonano.")
        case .requestConflict:
            ("This request_key was already used for a different request. Nothing was done.",
             "Ten request_key należy już do innej prośby. Nic nie wykonano.")
        case .tooManyRequests:
            ("Too many requests in this session. Nothing was done.", "Za dużo próśb w tej sesji. Nic nie wykonano.")
        case .invalidArguments:
            ("The arguments are missing or invalid. Nothing was done.",
             "Argumenty są niepełne albo nieprawidłowe. Nic nie wykonano.")
        case .textTooLarge:
            ("Text exceeds the 64 KiB limit. Nothing was saved.",
             "Tekst przekracza limit 64 KiB. Niczego nie zapisano.")
        case .entryNotFound:
            ("No Shelf entry has this identifier.",
             "Na Półce nie ma wpisu o tym identyfikatorze.")
        case .unavailable:
            ("This entry is unavailable or couldn't be verified. Nothing was added again.",
             "Ten wpis jest niedostępny albo nie da się go sprawdzić. Niczego nie dodano ponownie.")
        case .shelfUnreadable:
            ("Couldn't verify the whole Shelf. Nothing was added.",
             "Nie udało się sprawdzić całej Półki. Niczego nie dodano.")
        case .folderNotShared:
            ("No folder is shared with this connection. The user can choose one in Hyperglide. Nothing was saved.",
             "To połączenie nie ma folderu na materiały. Możesz go wybrać w Hyperglide. Niczego nie zapisano.")
        case .folderUnavailable:
            ("The shared folder isn't available: it was moved, replaced or no longer shared. The user can choose it again in Hyperglide.",
             "Folder na materiały jest niedostępny: przeniesiono go, zamieniono albo cofnięto zgodę. Możesz wybrać go ponownie w Hyperglide.")
        case .fileNotFound:
            ("The shared folder has no such file. Nothing was saved.", "W folderze na materiały nie ma takiego pliku. Niczego nie zapisano.")
        case .fileRefused:
            ("Give the name of a regular file inside the shared folder, relative to it. Absolute paths, “..”, links and special files are refused. Nothing was saved.",
             "Podaj nazwę zwykłego pliku względem folderu na materiały. Ścieżki bezwzględne, „..”, dowiązania i pliki specjalne są odrzucane. Niczego nie zapisano.")
        case .fileUnreadable:
            ("The file couldn't be read or changed while it was read. Try again when it is complete. Nothing was saved.",
             "Nie udało się odczytać pliku albo zmienił się w trakcie odczytu. Spróbuj ponownie, gdy będzie gotowy. Niczego nie zapisano.")
        case .imageInvalid:
            ("The file isn't a complete PNG or JPEG. Nothing was saved.", "To nie jest kompletny plik PNG ani JPEG. Niczego nie zapisano.")
        case .imageTooLarge:
            ("The image exceeds 10 MiB or 16 million pixels, or its preview is too large. Nothing was saved.",
             "Obraz przekracza 10 MiB albo 16 mln pikseli lub jego podgląd jest za duży. Niczego nie zapisano.")
        case .shelfFull:
            ("The “From agents” group is full (200 entries or 500 MiB) or there isn't enough disk space. Nothing was deleted or saved.",
             "Grupa „Od agentów” osiągnęła limit (200 wpisów albo 500 MiB) lub brakuje miejsca na dysku. Niczego nie usunięto ani nie zapisano.")
        case .skillUnavailable:
            ("This skill isn't available or couldn't be verified.",
             "Ten skill jest niedostępny albo nie da się go sprawdzić.")
        case .skillsUnreadable:
            ("Couldn't verify the skill library.",
             "Nie udało się sprawdzić biblioteki skilli.")
        case .skillInvalid:
            ("instructions must be a complete SKILL.md with this name, a description and a body, up to 256 KiB. Nothing was proposed.",
             "Pole instructions musi zawierać cały SKILL.md z tą nazwą, opisem i treścią, do 256 KiB. Niczego nie zaproponowano.")
        case .skillExists:
            ("A skill with this name already exists. Nothing was changed. Propose an update instead.",
             "Skill o tej nazwie już istnieje. Niczego nie zmieniono. Zaproponuj poprawkę.")
        case .skillChanged:
            ("This isn't the current version of the skill. Nothing was changed or started. Read it again with skills_get.",
             "To nie jest bieżąca wersja skilla. Niczego nie zmieniono ani nie uruchomiono. Odczytaj go ponownie przez skills_get.")
        case .skillUnchanged:
            ("The skill already has exactly this text. Nothing was proposed.",
             "Skill ma już dokładnie taką treść. Niczego nie zaproponowano.")
        case .tooManyProposals:
            ("\(MCPSkillProposal.limit) proposals of this connection already wait for the user. Nothing was added.",
             "Na użytkownika czeka już tyle propozycji tego połączenia: \(MCPSkillProposal.limit). Niczego nie dodano.")
        case .busy:
            ("Hyperglide is busy with something else. Nothing was started or queued. Ask again later with a new request_key.",
             "Hyperglide zajmuje się teraz czymś innym. Niczego nie uruchomiono ani nie ustawiono w kolejce. Poproś później z nowym request_key.")
        case .startUnsupported:
            ("This copy of Hyperglide can't start skills for agents. Nothing was started.",
             "Ta kopia Hyperglide nie uruchamia skilli na prośbę agentów. Niczego nie uruchomiono.")
        case .startTooLong:
            ("The goal and arguments together exceed 4 KiB. Nothing was started.",
             "Cel i argumenty przekraczają razem 4 KiB. Niczego nie uruchomiono.")
        case .roleRefused:
            ("The skill doesn't take a material with this key or type. Use only those from skills_get, each once. Nothing was started.",
             "Skill nie przyjmuje materiału o takim kluczu lub typie. Użyj tylko tych z skills_get, każdego raz. Niczego nie uruchomiono.")
        case .skillIncomplete:
            ("The skill stopped early. Some fields may have changed. The user can see the details in Hyperglide. Don't repeat it by yourself.",
             "Skill zatrzymał się przed końcem. Część pól mogła się zmienić. Szczegóły widać w Hyperglide. Nie powtarzaj go samodzielnie.")
        case .clientUnsupported:
            ("Tasks work only in Claude Code 2.1.358 or later, in a T3 Code conversation. Nothing was done.",
             "Zadania działają tylko w Claude Code od wersji 2.1.358, w rozmowie T3 Code. Nic nie wykonano.")
        case .accessOff:
            ("Remote access is off. The user can turn it on in Hyperglide on the Mac. Nothing was started.",
             "Zdalny dostęp jest wyłączony. Możesz go włączyć w Hyperglide na Macu. Niczego nie uruchomiono.")
        case .appNotAllowed:
            ("Tasks can't work in this app. Those they can work in are listed in apps. The user chooses them in Hyperglide on the Mac. Nothing was started.",
             "Zadania nie mogą pracować w tej aplikacji. Te, w których mogą, są w polu apps. Wybierasz je w Hyperglide na Macu. Niczego nie uruchomiono.")
        case .taskNotFound:
            ("This conversation has no such task.", "Ta rozmowa nie ma takiego zadania.")
        }
    }
}
