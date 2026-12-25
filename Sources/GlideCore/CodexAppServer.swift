import Foundation

/// The Codex CLI's `app-server` (JSON-RPC over stdio): where the binary is, how Glide launches it locked
/// down, and the messages Glide exchanges with it. Pure, except for `locate()`.
///
/// Lock-down, in layers (each one alone should be enough):
/// - launch flags switch off every tool feature (shell, unified exec, apply patch, MCP, plugins, apps,
///   browser and computer use, image generation, web search, hooks, memories, sub-agents…) and history;
/// - no provider key or endpoint reaches the process (`environment(base:)`), and a request goes on only
///   for a ChatGPT account (`checkAccount`), a config Glide can read whole (`configuredNames`) and a thread
///   on exactly the requested OpenAI model without project instruction files (`checkThreadStart`);
/// - the thread disables every MCP server and plugin of the user's config by name, runs read-only with
///   approvals `never`, no environment (`environments: []`), no model fallback, and is ephemeral
///   (nothing written to disk);
/// - every request the server sends Glide is rejected, and a turn that starts anything but a message,
///   reasoning or a plan is interrupted and fails (`CodexTransport`).
/// The user's ChatGPT sign-in is used in place, from Codex's own store: Glide never reads or copies it.
public enum CodexAppServer {
    // MARK: Locating the binary

    /// Well-known install locations, most common first (npm into ~/.local, Homebrew, npm global, bun, volta,
    /// the Codex app), then nvm's Node versions.
    static func candidatePaths(home: String = NSHomeDirectory()) -> [String] {
        [
            "\(home)/.local/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.bun/bin/codex",
            "\(home)/.volta/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ] + ClaudeCLI.nvmCandidates(home: home).map { ($0 as NSString).deletingLastPathComponent + "/codex" }
    }

    /// The `codex` binary to run: the native executable behind the npm launcher when there is one (the
    /// launcher is a Node script, and an app's PATH rarely has Node), else the first well-known install,
    /// else (off the main thread) a login shell's PATH. nil when Codex isn't installed.
    public static func locate(home: String = NSHomeDirectory()) -> String? {
        try? locateForLaunch(home: home)
    }

    /// As `locate`, but throws when the login shell didn't answer in time, as it may not while the Mac is starting:
    /// that says nothing about whether Codex is installed, so it can be tried again.
    static func locateForLaunch(home: String = NSHomeDirectory(),
                                askShell: () -> (path: String, timedOut: Bool)? = askLoginShell) throws -> String? {
        if let found = candidatePaths(home: home).first(where: ClaudeCLI.isExecutableFile) {
            return nativeBinary(forLauncher: found) ?? found
        }
        guard !Thread.isMainThread, let answer = askShell() else { return nil }
        guard !answer.timedOut else { throw CodexFailure.launchFailed("login shell timeout") }
        guard let path = answer.path.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { $0.hasPrefix("/") && ClaudeCLI.isExecutableFile($0) }) else { return nil }
        return nativeBinary(forLauncher: path) ?? path
    }

    /// nil when the shell knows no `codex`.
    private static func askLoginShell() -> (path: String, timedOut: Bool)? {
        let env = ClaudeLaunchConfig.sanitizedEnvironment(ProcessInfo.processInfo.environment)
        guard let output = ClaudeProcessRunner.run("/bin/zsh", ["-lc", "command -v codex"], environment: env, timeout: 3),
              output.timedOut || output.status == 0 else { return nil }
        return (output.stdout, output.timedOut)
    }

    /// For the npm package's `bin/codex.js` launcher (a Node script), the platform binary it would run;
    /// nil when `path` isn't a script or the binary isn't where the package puts it.
    static func nativeBinary(forLauncher path: String) -> String? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let handle = try? FileHandle(forReadingFrom: resolved) else { return nil }
        let head = (try? handle.read(upToCount: 2)) ?? Data()
        try? handle.close()
        guard head == Data("#!".utf8) else { return nil }
        let packageRoot = resolved.deletingLastPathComponent().deletingLastPathComponent().path
        return nativeCandidates(packageRoot: packageRoot).first(where: ClaudeCLI.isExecutableFile)
    }

    static func nativeCandidates(packageRoot: String) -> [String] {
        #if arch(arm64)
        let (package, triple) = ("codex-darwin-arm64", "aarch64-apple-darwin")
        #else
        let (package, triple) = ("codex-darwin-x64", "x86_64-apple-darwin")
        #endif
        return [
            "\(packageRoot)/node_modules/@openai/\(package)/vendor/\(triple)/bin/codex",
            "\(packageRoot)/vendor/\(triple)/bin/codex",
            "\(packageRoot)/vendor/\(triple)/codex/codex",
        ]
    }

    // MARK: Launching

    /// Feature flags switched off at launch: everything that is, or adds, a tool, plus hooks and memories.
    /// Unknown names only produce a config warning, so the list may run ahead of or behind the CLI.
    static let disabledFeatures = [
        "shell_tool", "unified_exec", "unified_exec_tty", "shell_snapshot", "apply_patch_freeform",
        "apps", "plugins", "remote_plugin", "browser_use", "browser_use_external", "computer_use",
        "in_app_browser", "image_generation", "view_image", "multi_agent", "goals", "sleep_tool",
        "tool_suggest", "hooks", "memories", "code_mode_host", "js_repl", "realtime_conversation",
        "skill_mcp_dependency_install", "workspace_dependencies", "worktrees", "web_search_request",
    ]

    /// `codex app-server` with the tool features off, web search off, read-only, no approvals, no history,
    /// no analytics and no update check.
    static func launchArguments() -> [String] {
        var arguments = ["app-server"]
        for feature in disabledFeatures { arguments += ["-c", "features.\(feature)=false"] }
        arguments += [
            "-c", "web_search=\"disabled\"",
            "-c", "sandbox_mode=\"read-only\"",
            "-c", "approval_policy=\"never\"",
            "-c", "history.persistence=\"none\"",
            "-c", "analytics.enabled=false",
            "-c", "check_for_update_on_startup=false",
            "-c", "include_apps_instructions=false",
            "-c", "include_permissions_instructions=false",
            "-c", "include_environment_context=false",
            // No project AGENTS.md (or fallback file) from the working directory or a repository above it.
            // The global one in CODEX_HOME is not covered by this setting (see `unexpectedInstructionSources`).
            "-c", "project_doc_max_bytes=0",
            "-c", "project_doc_fallback_filenames=[]",
            "-c", "model_provider=\"openai\"",
        ]
        return arguments
    }

    /// The user's environment without the variables a parent Codex session sets for its own children
    /// (`CODEX_*`, except `CODEX_HOME`: where the user keeps their Codex sign-in) and without any provider
    /// key or endpoint (`OPENAI_*`, `*_API_KEY`, `*_BASE_URL`, Glide's own `GLIDE_*_API_KEY`), so Codex can
    /// only use the ChatGPT sign-in; with a PATH that finds Node for the npm launcher.
    static func environment(base: [String: String]) -> [String: String] {
        var env = ClaudeLaunchConfig.sanitizedEnvironment(base).filter { key, _ in
            (!key.hasPrefix("CODEX_") || key == "CODEX_HOME") && !isProviderCredential(key)
        }
        env["NO_COLOR"] = "1"
        return env
    }

    /// A variable that could make Codex use an API key or another endpoint instead of the ChatGPT sign-in.
    static func isProviderCredential(_ key: String) -> Bool {
        let upper = key.uppercased()
        return upper.hasPrefix("OPENAI_") || upper.contains("API_KEY") || upper.hasSuffix("_BASE_URL")
    }

    // MARK: Messages

    static let clientInfo: [String: Any] = ["name": "glide", "title": "Hyperglide", "version": "1"]

    static func initializeParams() -> [String: Any] {
        ["clientInfo": clientInfo, "capabilities": ["experimentalApi": true]]
    }

    /// Thread config: every MCP server and plugin the user configured, by name, switched off, and the
    /// feature flags again (a thread's config wins over the launch flags).
    static func threadConfig(mcpServers: [String], plugins: [String]) -> [String: Any] {
        var features: [String: Any] = [:]
        for feature in disabledFeatures { features[feature] = false }
        return [
            "mcp_servers": Dictionary(uniqueKeysWithValues: mcpServers.map { ($0, ["enabled": false] as [String: Any]) }),
            "plugins": Dictionary(uniqueKeysWithValues: plugins.map { ($0, ["enabled": false] as [String: Any]) }),
            "features": features,
            "web_search": "disabled",
        ]
    }

    /// The names under `mcp_servers` and `plugins` in a `config/read` result (only the names are read).
    ///
    /// Fails closed: a result without a `config` object, or with `mcp_servers` / `plugins` that aren't
    /// objects, throws instead of passing for a configuration without servers, since the servers it would
    /// hide could not be switched off by name. A config that points the OpenAI provider or the ChatGPT
    /// backend somewhere else, or gives the provider its own credentials, also throws.
    static func configuredNames(inConfigRead result: [String: Any]) throws -> (mcpServers: [String], plugins: [String]) {
        guard let config = result["config"] as? [String: Any] else {
            throw CodexFailure.protocolError("config/read without a config")
        }
        func names(_ key: String) throws -> [String] {
            guard let value = config[key] else { return [] }
            guard let table = value as? [String: Any] else { throw CodexFailure.protocolError("config/read: \(key) isn't a table") }
            return Array(table.keys).sorted()
        }
        if let base = config["openai_base_url"], !(base is NSNull) {
            throw CodexFailure.foreignEndpoint("openai_base_url")
        }
        if let base = config["chatgpt_base_url"], !(base is NSNull), !isChatGPTBackend(base) {
            throw CodexFailure.foreignEndpoint("chatgpt_base_url")
        }
        if let provider = config["model_provider"], !(provider is NSNull), provider as? String != "openai" {
            throw CodexFailure.foreignEndpoint("model_provider")
        }
        try checkOpenAIProvider(config["model_providers"])
        return (try names("mcp_servers"), try names("plugins"))
    }

    /// Refuses an override of the built-in `openai` provider that changes where requests go or what they
    /// authenticate with. Other providers are never used (`model_provider` is `openai`).
    private static func checkOpenAIProvider(_ providers: Any?) throws {
        guard let providers, !(providers is NSNull) else { return }
        guard let table = providers as? [String: Any] else {
            throw CodexFailure.protocolError("config/read: model_providers isn't a table")
        }
        guard let entry = table["openai"], !(entry is NSNull) else { return }
        guard let openAI = entry as? [String: Any] else {
            throw CodexFailure.protocolError("config/read: model_providers.openai isn't a table")
        }
        if let base = openAI["base_url"], !(base is NSNull), !isChatGPTBackend(base) {
            throw CodexFailure.foreignEndpoint("model_providers.openai.base_url")
        }
        for key in ["env_key", "experimental_bearer_token", "auth"] {
            if let value = openAI[key], !(value is NSNull) { throw CodexFailure.foreignEndpoint("model_providers.openai.\(key)") }
        }
        // Headers that replace the ChatGPT sign-in or its workspace; others are harmless.
        for key in ["http_headers", "env_http_headers"] {
            guard let value = openAI[key], !(value is NSNull) else { continue }
            guard let headers = value as? [String: Any] else {
                throw CodexFailure.protocolError("config/read: model_providers.openai.\(key) isn't a table")
            }
            if headers.keys.contains(where: { ["authorization", "chatgpt-account-id"].contains($0.lowercased()) }) {
                throw CodexFailure.foreignEndpoint("model_providers.openai.\(key)")
            }
        }
    }

    /// Whether `value` is an https address on exactly chatgpt.com: no user or password, the default port.
    static func isChatGPTBackend(_ value: Any) -> Bool {
        guard let string = value as? String,
              // User data, and characters URL parsers disagree about.
              !string.unicodeScalars.contains(where: { $0 == "@" || $0 == "\\" || $0.value <= 0x20 || $0.value == 0x7F }),
              let url = URLComponents(string: string) else { return false }
        return url.scheme?.lowercased() == "https" && url.percentEncodedHost?.lowercased() == "chatgpt.com"
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    /// The sign-in page Codex asks to open, when it is on one of OpenAI's two sign-in hosts: https, exactly
    /// that host, no user data and the default port. nil for anything else.
    static func loginURL(_ value: Any?) -> URL? {
        guard let string = value as? String, string.lowercased().hasPrefix("https://"),
              // Printable ASCII without the backslash: the characters every URL parser agrees about.
              string.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "\\" }),
              let url = URLComponents(string: string), let host = url.percentEncodedHost?.lowercased(),
              ["auth.openai.com", "chatgpt.com"].contains(host) else { return nil }
        // The raw text between `https://` and the path, so that nothing can hide next to the host.
        let authority = string.dropFirst("https://".count).prefix { !"/?#".contains($0) }.lowercased()
        guard authority == host || authority == host + ":443" else { return nil }
        return url.url
    }

    static let configReadMethod = "config/read"
    static let accountReadMethod = "account/read"
    static let rateLimitsReadMethod = "account/rateLimits/read"
    static let accountUpdatedMethod = "account/updated"
    static let loginStartMethod = "account/login/start"
    static let loginCompletedMethod = "account/login/completed"
    static let loginCancelMethod = "account/login/cancel"

    /// Extracts the trusted reset date from an `account/rateLimits/read` result.
    /// Considers only exhausted `primary` / `secondary` windows (`usedPercent >= 100`), picking the later
    /// date when both are exhausted. Returns nil when the shape is missing or any exhausted window has no
    /// reliable date: the other one's could promise a return that comes too early.
    static func planLimitResetDate(inRateLimitsRead result: [String: Any], now: Date) -> Date? {
        let bucket = (result["rateLimits"] as? [String: Any])
            ?? (result["rate_limits"] as? [String: Any])
            ?? ((result["primary"] != nil || result["secondary"] != nil) ? result : nil)
            ?? ((result["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any])
            ?? ((result["rate_limits_by_limit_id"] as? [String: Any])?["codex"] as? [String: Any])
        guard let bucket else { return nil }
        var candidates: [Date] = []
        for key in ["primary", "secondary"] {
            guard let window = bucket[key] as? [String: Any],
                  let used = PlanLimitReset.finiteDouble(window["usedPercent"] ?? window["used_percent"]),
                  used >= 100
            else { continue }
            guard let trusted = PlanLimitReset.trustedDate(
                PlanLimitReset.unixSecondsDate(window["resetsAt"] ?? window["resets_at"]), now: now) else { return nil }
            candidates.append(trusted)
        }
        return candidates.max()
    }

    /// Checks an `account/read` result before anything is sent: only a ChatGPT sign-in passes. No account,
    /// or an API key, Amazon Bedrock or Google Cloud account (whatever `requiresOpenaiAuth` says), throws.
    static func checkAccount(inAccountRead result: [String: Any]) throws {
        guard let account = result["account"] as? [String: Any] else { throw CodexFailure.notSignedIn }
        let type = account["type"] as? String
        guard type != "chatgpt" else { return }
        // The type ends up in logs: only names Glide knows.
        let known = type.flatMap { ["apiKey", "amazonBedrock", "gcp"].contains($0) ? $0 : nil }
        throw CodexFailure.notChatGPTAccount(known ?? "unknown")
    }

    /// Checks a `thread/start` result before the turn: the thread must run exactly `model` on the OpenAI
    /// provider (Codex may otherwise fall back to another model), and its instructions may come only from
    /// the global AGENTS.md in `codexHome`, never from a project file. Returns the thread id.
    static func checkThreadStart(_ result: [String: Any], model: String, codexHome: String) throws -> String {
        guard let threadID = (result["thread"] as? [String: Any])?["id"] as? String else {
            throw CodexFailure.protocolError("thread/start without a thread id")
        }
        let actual = result["model"] as? String ?? ""
        guard actual == model else { throw CodexFailure.modelSubstituted(requested: model, actual: actual) }
        guard result["modelProvider"] as? String == "openai" else { throw CodexFailure.foreignEndpoint("modelProvider") }
        if let sources = result["instructionSources"] {
            guard let list = sources as? [String] else { throw CodexFailure.protocolError("thread/start: instructionSources") }
            if !unexpectedInstructionSources(list, codexHome: codexHome).isEmpty {
                throw CodexFailure.protocolError("thread/start loaded a project instruction file")
            }
        }
        return threadID
    }

    /// The instruction files that aren't the global `AGENTS.md` / `AGENTS.override.md` of `codexHome`.
    /// Codex has no setting to skip the global file (`project_doc_max_bytes` only covers project files).
    static func unexpectedInstructionSources(_ sources: [String], codexHome: String) -> [String] {
        let home = URL(fileURLWithPath: codexHome).standardizedFileURL.resolvingSymlinksInPath()
        let allowed = ["AGENTS.md", "AGENTS.override.md"].map {
            home.appendingPathComponent($0).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return sources.filter { !allowed.contains(URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path) }
    }

    /// Where Codex keeps its sign-in and global instructions: `CODEX_HOME`, else `~/.codex`.
    static func codexHome(environment: [String: String] = ProcessInfo.processInfo.environment,
                          home: String = NSHomeDirectory()) -> String {
        if let value = environment["CODEX_HOME"], !value.isEmpty { return value }
        return home + "/.codex"
    }

    static func threadStartParams(model: String, baseInstructions: String, cwd: String,
                                  mcpServers: [String], plugins: [String]) -> [String: Any] {
        [
            "model": model,
            "modelProvider": "openai",
            "allowProviderModelFallback": false,
            "cwd": cwd,
            "ephemeral": true,
            "approvalPolicy": "never",
            "sandbox": "read-only",
            "environments": [] as [Any],
            "dynamicTools": [] as [Any],
            "baseInstructions": baseInstructions,
            "config": threadConfig(mcpServers: mcpServers, plugins: plugins),
        ]
    }

    static func turnStartParams(threadID: String, input: [CodexInput], effort: String?) -> [String: Any] {
        var params: [String: Any] = [
            "threadId": threadID,
            "input": input.map(userInput),
            "environments": [] as [Any],
            "approvalPolicy": "never",
            "sandboxPolicy": ["type": "readOnly", "networkAccess": false] as [String: Any],
        ]
        if let effort, !effort.isEmpty { params["effort"] = effort }
        return params
    }

    /// One `UserInput`: text, or a JPEG / WAV as a `data:` URL (nothing is written to disk).
    static func userInput(_ input: CodexInput) -> [String: Any] {
        switch input {
        case let .text(text):
            return ["type": "text", "text": text, "text_elements": [] as [Any]]
        case let .jpeg(data):
            return ["type": "image", "url": "data:image/jpeg;base64," + data.base64EncodedString()]
        case let .wav(data):
            return ["type": "audio", "url": "data:audio/wav;base64," + data.base64EncodedString()]
        }
    }

    /// Thread items a Glide turn may contain. Anything else is a tool (shell, file change, MCP, web
    /// search, image generation, sub-agent…) and ends the turn.
    static let allowedItemTypes: Set<String> = ["userMessage", "agentMessage", "reasoning", "plan", "contextCompaction"]

    /// Server requests that ask for nothing to run (token refresh, attestation): rejected, and the turn goes
    /// on. Every other request (an approval, a tool call, user input, an MCP elicitation) also fails the turn.
    static let harmlessServerRequests: Set<String> = ["account/chatgptAuthTokens/refresh", "attestation/generate"]

    /// A JSON-RPC request line.
    static func requestLine(id: Int, method: String, params: [String: Any]) throws -> Data {
        try line(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// A JSON-RPC notification line.
    static func notificationLine(method: String, params: [String: Any]? = nil) throws -> Data {
        var object: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { object["params"] = params }
        return try line(object)
    }

    /// The error reply that rejects a server request.
    static func rejectionLine(id: CodexRequestID) throws -> Data {
        try line(["jsonrpc": "2.0", "id": id.json,
                  "error": ["code": -32601, "message": "Hyperglide does not allow this request."] as [String: Any]])
    }

    private static func line(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else { throw CodexFailure.protocolError("unencodable request") }
        var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    /// Parses one line from the server; nil for anything that isn't a JSON-RPC message (log noise).
    static func parse(_ line: Data) -> CodexMessage? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        let method = object["method"] as? String
        if let method, let id = CodexRequestID(object["id"]) {
            return .request(id: id, method: method)
        }
        if let method {
            return .notification(method: method, params: object["params"] as? [String: Any] ?? [:])
        }
        guard let id = jsonInt(object["id"]) else { return nil }
        if let error = object["error"] as? [String: Any] {
            return .errorResponse(id: id, code: jsonInt(error["code"]), message: error["message"] as? String ?? "")
        }
        return .response(id: id, result: object["result"] as? [String: Any] ?? [:])
    }
}

/// What Glide sends as a turn's input.
public enum CodexInput: Sendable, Equatable {
    case text(String)
    case jpeg(Data)
    case wav(Data)
}

/// A JSON-RPC id (the server may use numbers or strings).
enum CodexRequestID: Equatable {
    case int(Int)
    case string(String)

    init?(_ any: Any?) {
        if let string = any as? String {
            self = .string(string)
        } else if let int = jsonInt(any) {
            self = .int(int)
        } else {
            return nil
        }
    }

    var json: Any {
        switch self {
        case let .int(value): return value
        case let .string(value): return value
        }
    }
}

/// One message from the server.
enum CodexMessage {
    case response(id: Int, result: [String: Any])
    case errorResponse(id: Int, code: Int?, message: String)
    /// A request from the server to Glide (approvals, tool calls, token refresh…): always rejected.
    case request(id: CodexRequestID, method: String)
    case notification(method: String, params: [String: Any])
}

/// Why a Codex request failed. Messages never contain the conversation, screenshots or audio.
public enum CodexFailure: Error, LocalizedError, Equatable, Sendable {
    /// No `codex` binary in the usual places or on the login shell's PATH.
    case notInstalled
    /// The binary couldn't be started.
    case launchFailed(String)
    /// Codex has no signed-in account (or the sign-in expired).
    case notSignedIn
    /// Codex is signed in, but not with a ChatGPT account (an API key, Amazon Bedrock, Google Cloud…).
    case notChatGPTAccount(String)
    /// Codex would run another model than the one asked for: nothing was sent.
    case modelSubstituted(requested: String, actual: String)
    /// Codex's configuration sends requests somewhere else than OpenAI's ChatGPT backend (the setting).
    case foreignEndpoint(String)
    /// The account's Codex usage limit is reached.
    case usageLimit(String?)
    /// The model isn't available to this account.
    case modelNotFound(String)
    case contextTooLong
    /// Codex exited or closed its output in the middle of a request.
    case processExited
    /// Nothing arrived for too long, or the whole request ran past its limit.
    case timedOut(seconds: Int)
    /// The model started a tool (the item type), which Glide never allows: the turn was interrupted.
    case toolAttempt(String)
    /// Codex asked Glide for something (approval, tool call, input): rejected and the turn ended.
    case serverRequest(String)
    /// The server broke the protocol (a method name or a short reason; never content).
    case protocolError(String)
    /// The turn failed; Codex's own message, shortened and without addresses, e-mails or tokens.
    case turnFailed(String)
    /// The server answered a request with an error: the method and JSON-RPC code, never its message.
    case requestRefused(method: String, code: Int?)
    /// The server doesn't know a method Glide needs: the CLI is too old.
    case unsupportedMethod(String)
    /// Codex is signed in with another account than the conversation was held with: nothing was sent.
    case accountChanged
    /// Codex's sign-in changed after the conversation had gone out: the reply can't be trusted.
    case accountChangedDuringTurn
    /// The model answered with nothing.
    case emptyReply
    /// `CodexMedia.analyze` got no media or media in the wrong format.
    case invalidMedia(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled:
            return L10n.tr("codex.error.not_installed")
        case let .launchFailed(reason):
            return L10n.format("codex.error.launch_failed", reason)
        case .notSignedIn:
            return L10n.tr("codex.error.not_signed_in")
        case let .notChatGPTAccount(type):
            let kind: String
            switch type {
            case "apiKey": kind = L10n.tr("codex.error.account.api_key")
            case "amazonBedrock": kind = L10n.tr("codex.error.account.bedrock")
            case "gcp": kind = L10n.tr("codex.error.account.gcp")
            default: kind = L10n.tr("codex.error.account.other")
            }
            return L10n.format("codex.error.not_chatgpt", kind)
        case let .modelSubstituted(requested, actual):
            let shown = actual.isEmpty ? L10n.tr("codex.error.another_model") : actual
            return L10n.format("codex.error.model_substituted", shown, requested)
        case let .foreignEndpoint(setting):
            return L10n.format("codex.error.foreign_endpoint", setting)
        case let .usageLimit(detail):
            return L10n.format("codex.error.usage_limit", detail.map { " \($0)" } ?? "")
        case let .modelNotFound(model):
            return L10n.format("codex.error.model_not_found", model)
        case .contextTooLong:
            return L10n.tr("codex.error.context_too_long")
        case .processExited:
            return L10n.tr("codex.error.process_exited")
        case let .timedOut(seconds):
            return L10n.format("codex.error.timed_out", String(seconds))
        case let .toolAttempt(kind):
            return L10n.format("codex.error.tool_attempt", kind)
        case .serverRequest:
            return L10n.format("codex.error.server_request", Self.serverRequestLabel)
        case let .protocolError(reason):
            return L10n.format("codex.error.protocol_error", reason)
        case let .turnFailed(message):
            return L10n.format("codex.error.turn_failed", message)
        case let .requestRefused(method, code):
            return L10n.format("codex.error.request_refused", method, code.map(String.init) ?? "?")
        case .unsupportedMethod:
            return L10n.tr("codex.error.update_required")
        case .accountChanged:
            return L10n.tr("codex.error.account_changed")
        case .accountChangedDuringTurn:
            return ConnectionIdentity.changedMessage
        case .emptyReply:
            return L10n.tr("codex.error.empty_reply")
        case let .invalidMedia(reason):
            return L10n.format("codex.error.invalid_media", reason)
        }
    }

    /// Stands in for a server request's method in every description: the method comes from the server
    /// unchecked, so it could carry a code, a link, a token or an address.
    static let serverRequestLabel = "server request"

    /// A short reason for logs: the case name only, never a message from the server or content.
    var logDescription: String {
        switch self {
        case .notInstalled: return "not installed"
        case .launchFailed: return "launch failed"
        case .notSignedIn: return "not signed in"
        case let .notChatGPTAccount(type): return "not a ChatGPT account (\(type))"
        case .modelSubstituted: return "model substituted"
        case let .foreignEndpoint(setting): return "foreign endpoint (\(setting))"
        case .usageLimit: return "usage limit"
        case .modelNotFound: return "model not found"
        case .contextTooLong: return "context too long"
        case .processExited: return "process exited"
        case let .timedOut(seconds): return "timed out after \(seconds) s"
        case let .toolAttempt(kind): return "tool attempt (\(kind))"
        case .serverRequest: return Self.serverRequestLabel
        case let .protocolError(reason): return "protocol error (\(reason))"
        case .turnFailed: return "turn failed"
        case let .requestRefused(method, code): return "request refused (\(method), \(code.map(String.init) ?? "no code"))"
        case let .unsupportedMethod(method): return "unsupported method (\(method))"
        case .accountChanged: return "account changed"
        case .accountChangedDuringTurn: return "account changed during the turn"
        case .emptyReply: return "empty reply"
        case .invalidMedia: return "invalid media"
        }
    }
}
