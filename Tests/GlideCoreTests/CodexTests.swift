import CoreGraphics
import ImageIO
import os
import XCTest
@testable import GlideCore

// MARK: - Fake codex app-server

/// A scripted `codex app-server`: answers Glide's requests by method and plays a script of notifications
/// after `turn/start`. Records every line Glide sends. No process, no network.
final class FakeCodexServer: CodexChannel, @unchecked Sendable {
    /// One step after `turn/start` was answered.
    enum Step {
        case notify(String, [String: Any])
        /// A request from the server to Glide.
        case request(id: Any, method: String)
        /// Stop sending: the turn hangs (timeouts, cancellation).
        case hang
        /// The server closes its output (the process died).
        case exit
    }

    private let lock = NSLock()
    private let queue = CodexLineQueue()
    private var _sent: [[String: Any]] = []
    private var _closed = false
    var results: [String: [String: Any]]
    var errors: [String: String] = [:]
    /// The JSON-RPC code of the error reply to a method in `errors` (-32000 otherwise).
    var errorCodes: [String: Int] = [:]
    /// Only fails an `account/read` that asks to renew the session.
    var failsOnlyRefresh = false
    /// Never answered.
    var silentMethods: Set<String> = []
    /// The server closes its output instead of answering.
    var exitMethods: Set<String> = []
    /// Called when a method arrives, before its reply.
    var onMethod: [String: @Sendable () -> Void] = [:]
    /// Played right before, or right after, the reply to a method.
    var stepsBefore: [String: [Step]] = [:]
    var stepsAfter: [String: [Step]] = [:]
    var turnScript: [Step]

    init(turnScript: [Step] = FakeCodexServer.replying("Hello"), results: [String: [String: Any]] = FakeCodexServer.defaultResults) {
        self.turnScript = turnScript
        self.results = results
    }

    static let defaultResults: [String: [String: Any]] = [
        "initialize": ["userAgent": "fake"],
        // The e-mail lets Glide tell that two requests used the same account.
        "account/read": ["account": ["type": "chatgpt", "email": "test@example.com", "planType": "plus"], "requiresOpenaiAuth": true],
        "config/read": ["config": [
            "mcp_servers": ["blender": ["command": "x", "env": ["TOKEN": "secret-token"]], "computer-use": [:]],
            "plugins": ["browser@openai-bundled": [:]],
            "model": "gpt-6.3-astra",
        ]],
        "thread/start": ["thread": ["id": "T1"], "model": "gpt-6.3-astra", "modelProvider": "openai"],
        "turn/start": ["turn": ["id": "U1", "status": "inProgress"]],
        "model/list": ["data": [["id": "gpt-6.2-sol", "isDefault": false], ["id": "gpt-6.3-astra", "isDefault": true]]],
        "turn/interrupt": [:],
    ]

    /// A turn that streams `text` in two deltas and completes.
    static func replying(_ text: String, threadID: String = "T1") -> [Step] {
        let half = text.index(text.startIndex, offsetBy: text.count / 2)
        return [
            .notify("turn/started", ["threadId": threadID, "turn": ["id": "U1"]]),
            .notify("item/started", ["threadId": threadID, "item": ["type": "userMessage", "id": "u"]]),
            .notify("item/started", ["threadId": threadID, "item": ["type": "reasoning", "id": "r"]]),
            .notify("item/started", ["threadId": threadID, "item": ["type": "agentMessage", "id": "m1", "text": ""]]),
            .notify("item/agentMessage/delta", ["threadId": threadID, "itemId": "m1", "delta": String(text[..<half])]),
            .notify("item/agentMessage/delta", ["threadId": threadID, "itemId": "m1", "delta": String(text[half...])]),
            .notify("item/completed", ["threadId": threadID, "item": ["type": "agentMessage", "id": "m1", "text": text]]),
            .notify("thread/tokenUsage/updated", ["threadId": threadID, "tokenUsage": [
                "last": ["inputTokens": 120, "outputTokens": 7, "cachedInputTokens": 64],
                "total": ["inputTokens": 999, "outputTokens": 99, "cachedInputTokens": 0]]]),
            completed(threadID: threadID),
        ]
    }

    static func completed(threadID: String = "T1", status: String = "completed", error: [String: Any]? = nil) -> Step {
        var turn: [String: Any] = ["id": "U1", "status": status, "items": [] as [Any]]
        turn["error"] = error ?? NSNull()
        return .notify("turn/completed", ["threadId": threadID, "turn": turn])
    }

    var sent: [[String: Any]] { lock.withLock { _sent } }
    var sentMethods: [String] { sent.compactMap { $0["method"] as? String } }
    var isClosed: Bool { lock.withLock { _closed } }
    func params(of method: String) -> [String: Any]? {
        sent.first { $0["method"] as? String == method }?["params"] as? [String: Any]
    }

    func send(_ line: Data) throws {
        XCTAssertEqual(line.last, 0x0A, "every message is one line")
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            XCTFail("Glide sent a line that isn't a JSON object")
            return
        }
        let closed = lock.withLock { () -> Bool in
            _sent.append(object)
            return _closed
        }
        guard !closed else { throw CodexFailure.processExited }
        guard let method = object["method"] as? String, let id = object["id"] else { return }
        if silentMethods.contains(method) { return }
        if exitMethods.contains(method) { return queue.finish() }
        let refreshes = (object["params"] as? [String: Any])?["refreshToken"] as? Bool ?? false
        if let message = errors[method], !failsOnlyRefresh || refreshes {
            push(["jsonrpc": "2.0", "id": id, "error": ["code": errorCodes[method] ?? -32000, "message": message] as [String: Any]])
            return
        }
        onMethod[method]?()
        play(stepsBefore[method] ?? [])
        push(["jsonrpc": "2.0", "id": id, "result": results[method] ?? [:]])
        play(stepsAfter[method] ?? [])
        if method == "turn/start" { play(turnScript) }
    }

    private func play(_ steps: [Step]) {
        for step in steps {
            switch step {
            case let .notify(method, params):
                push(["jsonrpc": "2.0", "method": method, "params": params])
            case let .request(id, method):
                push(["jsonrpc": "2.0", "id": id, "method": method, "params": ["threadId": "T1"]])
            case .hang:
                return
            case .exit:
                queue.finish()
                return
            }
        }
    }

    private func push(_ object: [String: Any]) {
        queue.push(try! JSONSerialization.data(withJSONObject: object))
    }

    func nextLine(timeout: Duration) async throws -> Data? {
        try await queue.next(timeout: timeout)
    }

    func close() {
        lock.withLock { _closed = true }
        queue.finish(error: CancellationError())
    }
}

struct FakeCodexLauncher: CodexLauncher {
    let server: FakeCodexServer
    func launch() throws -> CodexChannel { server }
}

struct MissingCodexLauncher: CodexLauncher {
    func launch() throws -> CodexChannel { throw CodexFailure.notInstalled }
}

// MARK: - Presets and configuration

final class CodexConfigTests: XCTestCase {
    override func setUp() {
        super.setUp()
        L10n.setSelection(.english)
    }

    override func tearDown() {
        L10n.setSelection(.system)
        super.tearDown()
    }

    func testPreset() {
        let preset = ModelPreset.codex
        XCTAssertEqual(preset.id, "codex")
        XCTAssertEqual(preset.backend, .codex)
        XCTAssertEqual(preset.defaultModel, "gpt-6.3-astra")
        XCTAssertEqual(preset.models.first, "gpt-6.3-astra")
        XCTAssertTrue(preset.models.contains("gpt-6.2-sol"))
        XCTAssertTrue(preset.models.contains("gpt-6.2-astra"))
        XCTAssertFalse(preset.needsAPIKey)
        XCTAssertFalse(preset.isLocal)
        XCTAssertEqual(ModelPreset.preset(id: "codex"), .codex)
        XCTAssertTrue(ModelPreset.all.contains(.codex))
        XCTAssertEqual(ModelPreset.preset(for: URL(string: "http://127.0.0.1")!, backend: .codex), .codex)
        XCTAssertTrue(ModelBackend.allCases.contains(.codex))
        XCTAssertEqual(ModelBackend(rawValue: "codex"), .codex)
    }

    func testConfigNeedsNoKeyAndDropsOne() {
        let config = ModelPreset.codex.makeConfig(apiKey: "sk-should-not-be-kept", systemPrompt: "S")
        XCTAssertEqual(config.apiKey, "")
        XCTAssertEqual(config.model, "gpt-6.3-astra")
        XCTAssertEqual(config.reasoningEffort, "low")
        XCTAssertTrue(config.sendsImages)
        XCTAssertNil(config.validationError())
        XCTAssertFalse(config.requiresAPIKey)
        XCTAssertEqual(config.providerName, "Codex")
        XCTAssertNil(HTTPModelWire.warmUpRequest(for: config))
        XCTAssertFalse(HTTPModelRequestPlan(config: config, messages: []).mayReason)

        var empty = config
        empty.model = "  "
        XCTAssertEqual(empty.validationError(), .missingModel(provider: "Codex"))
    }

    func testChatRequestIsNeverBuiltForCodex() {
        let plan = HTTPModelRequestPlan(config: ModelPreset.codex.makeConfig(systemPrompt: "S"), messages: [.user([.text("x")])])
        XCTAssertThrowsError(try HTTPModelWire.chatRequest(for: plan))
    }

    func testFailureMessagesAreActionableAndShortForLogs() {
        let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        XCTAssertTrue(HTTPModelErrors.message(for: CodexFailure.notSignedIn, config: config).contains("codex login"))
        XCTAssertTrue(HTTPModelErrors.message(for: CodexFailure.notInstalled, config: config).contains("Codex CLI"))
        XCTAssertTrue(HTTPModelErrors.message(for: CodexFailure.toolAttempt("commandExecution"), config: config)
            .contains("doesn't allow"))
        XCTAssertEqual(CodexFailure.turnFailed("SECRET CONTENT").logDescription, "turn failed")
        XCTAssertEqual(CodexFailure.usageLimit("SECRET").logDescription, "usage limit")
    }
}

// MARK: - Launch and protocol

final class CodexProtocolTests: XCTestCase {
    func testLaunchArgumentsSwitchOffToolsAndWriteNothing() {
        let arguments = CodexAppServer.launchArguments()
        XCTAssertEqual(arguments.first, "app-server")
        let overrides = Set(zip(arguments, arguments.dropFirst()).filter { $0.0 == "-c" }.map(\.1))
        for feature in ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "computer_use", "browser_use",
                        "multi_agent", "image_generation", "memories", "view_image", "apply_patch_freeform"] {
            XCTAssertTrue(overrides.contains("features.\(feature)=false"), feature)
        }
        XCTAssertTrue(overrides.contains("web_search=\"disabled\""))
        XCTAssertTrue(overrides.contains("sandbox_mode=\"read-only\""))
        XCTAssertTrue(overrides.contains("approval_policy=\"never\""))
        XCTAssertTrue(overrides.contains("history.persistence=\"none\""))
        XCTAssertTrue(overrides.contains("project_doc_max_bytes=0"), "no project AGENTS.md")
        XCTAssertTrue(overrides.contains("project_doc_fallback_filenames=[]"))
        XCTAssertTrue(overrides.contains("model_provider=\"openai\""))
    }

    func testEnvironmentDropsParentCodexVariablesButKeepsHome() {
        let env = CodexAppServer.environment(base: ["PATH": "/usr/bin", "HOME": "/Users/x", "CODEX_HOME": "/Users/x/.codex",
                                                    "CODEX_THREAD_ID": "t", "CODEX_SANDBOX": "seatbelt", "OTHER": "1"])
        XCTAssertEqual(env["CODEX_HOME"], "/Users/x/.codex")
        XCTAssertNil(env["CODEX_THREAD_ID"])
        XCTAssertNil(env["CODEX_SANDBOX"])
        XCTAssertEqual(env["OTHER"], "1")
        XCTAssertTrue(env["PATH"]?.contains("/opt/homebrew/bin") ?? false)
    }

    func testEnvironmentDropsProviderKeysAndEndpoints() {
        let env = CodexAppServer.environment(base: [
            "HOME": "/Users/x", "PATH": "/usr/bin", "OPENAI_API_KEY": "sk-1", "OPENAI_BASE_URL": "https://proxy",
            "OPENAI_ORG_ID": "o", "GLIDE_OPENAI_API_KEY": "sk-2", "GLIDE_ANTHROPIC_API_KEY": "sk-3",
            "CODEX_API_KEY": "sk-4", "AZURE_OPENAI_API_KEY": "k", "ANY_BASE_URL": "u", "LANG": "pl_PL.UTF-8",
        ])
        for key in ["OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "GLIDE_OPENAI_API_KEY",
                    "GLIDE_ANTHROPIC_API_KEY", "CODEX_API_KEY", "AZURE_OPENAI_API_KEY", "ANY_BASE_URL"] {
            XCTAssertNil(env[key], key)
        }
        XCTAssertEqual(env["LANG"], "pl_PL.UTF-8")
        XCTAssertEqual(env["HOME"], "/Users/x")
    }

    func testAccountMustBeChatGPT() {
        XCTAssertNoThrow(try CodexAppServer.checkAccount(inAccountRead: ["account": ["type": "chatgpt", "planType": "plus"],
                                                                         "requiresOpenaiAuth": true]))
        let refused: [([String: Any], CodexFailure)] = [
            (["account": ["type": "apiKey"], "requiresOpenaiAuth": true], .notChatGPTAccount("apiKey")),
            (["account": ["type": "amazonBedrock"], "requiresOpenaiAuth": false], .notChatGPTAccount("amazonBedrock")),
            (["account": ["type": "gcp"], "requiresOpenaiAuth": false], .notChatGPTAccount("gcp")),
            (["account": [:] as [String: Any], "requiresOpenaiAuth": true], .notChatGPTAccount("unknown")),
            (["account": NSNull(), "requiresOpenaiAuth": false], .notSignedIn),
            (["requiresOpenaiAuth": false], .notSignedIn),
            ([:], .notSignedIn),
        ]
        for (result, expected) in refused {
            XCTAssertThrowsError(try CodexAppServer.checkAccount(inAccountRead: result)) {
                XCTAssertEqual($0 as? CodexFailure, expected)
                XCTAssertTrue(($0 as? CodexFailure)?.errorDescription?.contains("codex login") ?? false)
            }
        }
    }

    func testConfigReadFailsClosed() {
        let malformed: [[String: Any]] = [
            [:],
            ["config": NSNull()],
            ["config": "mcp_servers = {}"],
            ["config": ["mcp_servers": ["a", "b"]]],
            ["config": ["mcp_servers": NSNull()]],
            ["config": ["mcp_servers": [:] as [String: Any], "plugins": "browser"]],
        ]
        for result in malformed {
            XCTAssertThrowsError(try CodexAppServer.configuredNames(inConfigRead: result), "\(result)") {
                guard case .protocolError = $0 as? CodexFailure else { return XCTFail("\($0)") }
            }
        }
        XCTAssertThrowsError(try CodexAppServer.configuredNames(inConfigRead: ["config": ["openai_base_url": "https://proxy.example"]])) {
            XCTAssertEqual($0 as? CodexFailure, .foreignEndpoint("openai_base_url"))
        }
        XCTAssertThrowsError(try CodexAppServer.configuredNames(inConfigRead: ["config": ["chatgpt_base_url": "https://evil.example/backend-api/"]])) {
            XCTAssertEqual($0 as? CodexFailure, .foreignEndpoint("chatgpt_base_url"))
        }
        let fine = try? CodexAppServer.configuredNames(inConfigRead: ["config": [
            "openai_base_url": NSNull(), "chatgpt_base_url": "https://chatgpt.com/backend-api/", "model": "x"]])
        XCTAssertEqual(fine?.mcpServers, [], "a config without servers is a config without servers")
        XCTAssertEqual(fine?.plugins, [])
    }

    func testThreadStartMustRunTheRequestedModelWithoutProjectInstructions() throws {
        let home = "/Users/x/.codex"
        let ok: [String: Any] = ["thread": ["id": "T"], "model": "gpt-6.3-astra", "modelProvider": "openai",
                                 "instructionSources": ["/Users/x/.codex/AGENTS.md"]]
        XCTAssertEqual(try CodexAppServer.checkThreadStart(ok, model: "gpt-6.3-astra", codexHome: home), "T")
        var other = ok
        other["model"] = "gpt-6.2-sol"
        XCTAssertThrowsError(try CodexAppServer.checkThreadStart(other, model: "gpt-6.3-astra", codexHome: home)) {
            XCTAssertEqual($0 as? CodexFailure, .modelSubstituted(requested: "gpt-6.3-astra", actual: "gpt-6.2-sol"))
        }
        var none = ok
        none["model"] = nil
        XCTAssertThrowsError(try CodexAppServer.checkThreadStart(none, model: "gpt-6.3-astra", codexHome: home)) {
            XCTAssertEqual($0 as? CodexFailure, .modelSubstituted(requested: "gpt-6.3-astra", actual: ""))
        }
        var provider = ok
        provider["modelProvider"] = "ollama"
        XCTAssertThrowsError(try CodexAppServer.checkThreadStart(provider, model: "gpt-6.3-astra", codexHome: home)) {
            XCTAssertEqual($0 as? CodexFailure, .foreignEndpoint("modelProvider"))
        }
        var project = ok
        project["instructionSources"] = ["/Users/x/.codex/AGENTS.md", "/private/var/folders/x/glide-codex-1/AGENTS.md"]
        XCTAssertThrowsError(try CodexAppServer.checkThreadStart(project, model: "gpt-6.3-astra", codexHome: home))
        XCTAssertEqual(CodexAppServer.unexpectedInstructionSources(
            ["/Users/x/.codex/AGENTS.override.md", "/Users/x/.codex/../.codex/AGENTS.md", "/Users/x/AGENTS.md"], codexHome: home),
            ["/Users/x/AGENTS.md"])
        XCTAssertEqual(CodexAppServer.codexHome(environment: ["CODEX_HOME": "/c"], home: "/h"), "/c")
        XCTAssertEqual(CodexAppServer.codexHome(environment: [:], home: "/h"), "/h/.codex")
    }

    func testNativeBinaryBehindTheNpmLauncher() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-pkg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let launcher = bin.appendingPathComponent("codex.js")
        try Data("#!/usr/bin/env node\n".utf8).write(to: launcher)
        XCTAssertNil(CodexAppServer.nativeBinary(forLauncher: launcher.path), "no platform package yet")
        let native = try XCTUnwrap(CodexAppServer.nativeCandidates(packageRoot: root.path).first)
        try FileManager.default.createDirectory(atPath: (native as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data([0xCF, 0xFA]).write(to: URL(fileURLWithPath: native))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: native)
        XCTAssertEqual(CodexAppServer.nativeBinary(forLauncher: launcher.path).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: native).resolvingSymlinksInPath().path)
        XCTAssertNil(CodexAppServer.nativeBinary(forLauncher: native), "a binary is not a launcher")
    }

    func testThreadIsEphemeralReadOnlyWithoutEnvironmentsAndEveryServerOff() throws {
        let names = try CodexAppServer.configuredNames(inConfigRead: FakeCodexServer.defaultResults["config/read"]!)
        XCTAssertEqual(names.mcpServers, ["blender", "computer-use"])
        XCTAssertEqual(names.plugins, ["browser@openai-bundled"])
        let params = CodexAppServer.threadStartParams(model: "gpt-6.3-astra", baseInstructions: "SYS", cwd: "/tmp/x",
                                                      mcpServers: names.mcpServers, plugins: names.plugins)
        XCTAssertEqual(params["ephemeral"] as? Bool, true)
        XCTAssertEqual(params["sandbox"] as? String, "read-only")
        XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        XCTAssertEqual((params["environments"] as? [Any])?.count, 0)
        XCTAssertEqual((params["dynamicTools"] as? [Any])?.count, 0)
        XCTAssertEqual(params["baseInstructions"] as? String, "SYS")
        XCTAssertEqual(params["model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual(params["modelProvider"] as? String, "openai")
        XCTAssertEqual(params["allowProviderModelFallback"] as? Bool, false)
        let config = try XCTUnwrap(params["config"] as? [String: Any])
        let mcp = try XCTUnwrap(config["mcp_servers"] as? [String: [String: Any]])
        XCTAssertEqual(Set(mcp.keys), ["blender", "computer-use"])
        XCTAssertTrue(mcp.values.allSatisfy { $0["enabled"] as? Bool == false && $0.count == 1 }, "only the switch, never the server's settings")
        let plugins = try XCTUnwrap(config["plugins"] as? [String: [String: Any]])
        XCTAssertEqual(plugins["browser@openai-bundled"]?["enabled"] as? Bool, false)
        XCTAssertEqual((config["features"] as? [String: Any])?["shell_tool"] as? Bool, false)
        XCTAssertEqual(config["web_search"] as? String, "disabled")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(params))
    }

    func testTurnInputUsesDataURLs() throws {
        let params = CodexAppServer.turnStartParams(threadID: "T", input: [.text("hi"), .jpeg(Data([0xFF, 0xD8, 0xFF])),
                                                                           .wav(Data("RIFF".utf8))], effort: "low")
        let input = try XCTUnwrap(params["input"] as? [[String: Any]])
        XCTAssertEqual(input[0]["type"] as? String, "text")
        XCTAssertEqual(input[0]["text"] as? String, "hi")
        XCTAssertEqual(input[1]["type"] as? String, "image")
        XCTAssertEqual(input[1]["url"] as? String, "data:image/jpeg;base64,/9j/")
        XCTAssertEqual(input[2]["type"] as? String, "audio")
        XCTAssertEqual(input[2]["url"] as? String, "data:audio/wav;base64,UklGRg==")
        XCTAssertEqual(params["effort"] as? String, "low")
        XCTAssertEqual((params["sandboxPolicy"] as? [String: Any])?["type"] as? String, "readOnly")
        XCTAssertNil(CodexAppServer.turnStartParams(threadID: "T", input: [], effort: nil)["effort"])
    }

    func testParse() {
        func parse(_ json: String) -> CodexMessage? { CodexAppServer.parse(Data(json.utf8)) }
        guard case let .response(id, result) = parse(#"{"id":3,"result":{"a":1}}"#) else { return XCTFail() }
        XCTAssertEqual(id, 3)
        XCTAssertEqual(result["a"] as? Int, 1)
        guard case let .errorResponse(id2, code, message) = parse(#"{"id":4,"error":{"code":-1,"message":"bad"}}"#) else { return XCTFail() }
        XCTAssertEqual(id2, 4)
        XCTAssertEqual(code, -1)
        XCTAssertEqual(message, "bad")
        guard case let .request(rid, method) = parse(#"{"id":"abc","method":"item/commandExecution/requestApproval","params":{}}"#) else { return XCTFail() }
        XCTAssertEqual(rid, .string("abc"))
        XCTAssertEqual(method, "item/commandExecution/requestApproval")
        guard case let .notification(name, params) = parse(#"{"method":"turn/started","params":{"threadId":"T"}}"#) else { return XCTFail() }
        XCTAssertEqual(name, "turn/started")
        XCTAssertEqual(params["threadId"] as? String, "T")
        XCTAssertNil(parse("not json"))
        XCTAssertNil(parse("[1,2]"))
    }

    func testRejectionKeepsTheRequestID() throws {
        let line = try CodexAppServer.rejectionLine(id: .string("abc"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(object["id"] as? String, "abc")
        XCTAssertNotNil(object["error"])
        XCTAssertNil(object["result"])
    }

    func testLineSplitter() throws {
        var splitter = CodexLineSplitter(maxLineBytes: 16)
        func push(_ string: String) throws -> [String] {
            let bytes = Array(string.utf8)
            return try bytes.withUnsafeBytes { try splitter.push($0) }.map { String(decoding: $0, as: UTF8.self) }
        }
        XCTAssertEqual(try push("{\"a\""), [])
        XCTAssertEqual(try push(":1}\n{\"b\":2}\n\n{\"c"), ["{\"a\":1}", "{\"b\":2}"])
        XCTAssertEqual(try push("\":3}\n"), ["{\"c\":3}"])
        XCTAssertThrowsError(try push(String(repeating: "x", count: 40)))
    }

    func testLineQueueTimesOutEndsAndCancels() async throws {
        let queue = CodexLineQueue()
        do {
            _ = try await queue.next(timeout: .milliseconds(30))
            XCTFail("expected a timeout")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .timedOut(seconds: 1))
        }
        queue.push(Data("a".utf8))
        let line = try await queue.next(timeout: .seconds(1))
        XCTAssertEqual(line, Data("a".utf8))

        let waiting = Task { try await queue.next(timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("expected a cancellation")
        } catch is CancellationError {}

        queue.finish()
        let end = try await queue.next(timeout: .seconds(1))
        XCTAssertNil(end)
    }

    func testRateLimitsReadDateSelectionAndBounds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let in2h = now.addingTimeInterval(7200)
        let in5d = now.addingTimeInterval(5 * 86_400)
        let past = now.addingTimeInterval(-60)
        let tooFar = now.addingTimeInterval(9 * 86_400)

        func read(_ object: [String: Any]) -> Date? {
            CodexAppServer.planLimitResetDate(inRateLimitsRead: object, now: now)
        }

        // Only primary exhausted.
        XCTAssertEqual(read(["rateLimits": [
            "primary": ["usedPercent": 100, "resetsAt": in2h.timeIntervalSince1970],
            "secondary": ["usedPercent": 50, "resetsAt": in5d.timeIntervalSince1970],
        ]]), in2h)

        // Only secondary exhausted.
        XCTAssertEqual(read(["rateLimits": [
            "primary": ["usedPercent": 99.9, "resetsAt": in2h.timeIntervalSince1970],
            "secondary": ["usedPercent": 100.0, "resetsAt": in5d.timeIntervalSince1970],
        ]]), in5d)

        // Both exhausted -> later date wins.
        XCTAssertEqual(read(["rateLimits": [
            "primary": ["usedPercent": 100, "resetsAt": in2h.timeIntervalSince1970],
            "secondary": ["usedPercent": 100, "resetsAt": in5d.timeIntervalSince1970],
        ]]), in5d)

        // Exhausted window without a trusted date must not borrow the non-exhausted window's date.
        XCTAssertNil(read(["rateLimits": [
            "primary": ["usedPercent": 100, "resetsAt": past.timeIntervalSince1970],
            "secondary": ["usedPercent": 40, "resetsAt": in5d.timeIntervalSince1970],
        ]]))

        // Both exhausted, one without a reliable date: the other must not promise an earlier return.
        XCTAssertNil(read(["rateLimits": [
            "primary": ["usedPercent": 100, "resetsAt": in2h.timeIntervalSince1970],
            "secondary": ["usedPercent": 100],
        ]]))

        // Out-of-bounds dates rejected.
        XCTAssertNil(read(["rateLimits": ["primary": ["usedPercent": 100, "resetsAt": tooFar.timeIntervalSince1970]]]))
        XCTAssertNil(read(["rateLimits": ["primary": ["usedPercent": 100, "resetsAt": past.timeIntervalSince1970]]]))

        // Alternate shapes and malformed values.
        XCTAssertEqual(read(["rate_limits": ["primary": ["used_percent": 100, "resets_at": in2h.timeIntervalSince1970]]]), in2h)
        XCTAssertEqual(read(["primary": ["usedPercent": 100, "resetsAt": in2h.timeIntervalSince1970]]), in2h)
        XCTAssertEqual(read(["rateLimitsByLimitId": ["codex": ["secondary": ["usedPercent": 100, "resetsAt": in5d.timeIntervalSince1970]]]]), in5d)
        XCTAssertNil(read(["rateLimits": NSNull()]))
        XCTAssertNil(read(["rateLimits": ["primary": ["usedPercent": true, "resetsAt": in2h.timeIntervalSince1970]]]))
        XCTAssertNil(read([:]))
    }
}

// MARK: - Turns

final class CodexTransportTests: XCTestCase {
    private func request(_ input: [CodexInput] = [.text("hi")], idle: Duration = .seconds(5),
                         total: Duration = .seconds(10)) -> CodexTurnRequest {
        CodexTurnRequest(model: "gpt-6.3-astra", baseInstructions: "SYS", input: input, effort: "low",
                         idleTimeout: idle, totalTimeout: total)
    }

    private func run(_ server: FakeCodexServer, _ request: CodexTurnRequest? = nil) async throws -> [HTTPStreamEvent] {
        var events: [HTTPStreamEvent] = []
        try await CodexTransport.runTurn(request ?? self.request(), launcher: FakeCodexLauncher(server: server)) { events.append($0) }
        return events
    }

    private func expectFailure(_ expected: CodexFailure, _ server: FakeCodexServer, _ request: CodexTurnRequest? = nil,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await run(server, request)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
        XCTAssertTrue(server.isClosed, "the process always ends", file: file, line: line)
    }

    func testHappyPathStreamsTextUsageAndFinishes() async throws {
        let server = FakeCodexServer(turnScript: FakeCodexServer.replying("Hello"))
        let events = try await run(server)
        XCTAssertEqual(events, [.started, .text("He"), .text("llo"),
                                .usage(HTTPUsage(input: 120, output: 7, cacheRead: 64)), .stopReason("end_turn"), .finished])
        XCTAssertEqual(server.sentMethods, ["initialize", "initialized", "config/read", "account/read", "thread/start", "turn/start"])
        let thread = try XCTUnwrap(server.params(of: "thread/start"))
        XCTAssertEqual(thread["ephemeral"] as? Bool, true)
        XCTAssertEqual(thread["baseInstructions"] as? String, "SYS")
        let mcp = (thread["config"] as? [String: Any])?["mcp_servers"] as? [String: [String: Any]]
        XCTAssertEqual(mcp?["blender"]?.count, 1, "the server's settings (and its token) are never sent back")
        XCTAssertEqual(thread["allowProviderModelFallback"] as? Bool, false)
        XCTAssertNotNil(server.params(of: "config/read")?["cwd"] as? String, "the config as seen from the request's directory")
        let turn = try XCTUnwrap(server.params(of: "turn/start"))
        XCTAssertEqual(turn["threadId"] as? String, "T1")
        XCTAssertEqual(turn["effort"] as? String, "low")
        XCTAssertTrue(server.isClosed)
    }

    func testAToolItemInterruptsAndFails() async {
        for type in ["commandExecution", "fileChange", "mcpToolCall", "webSearch", "dynamicToolCall", "imageGeneration", "subAgentActivity"] {
            let server = FakeCodexServer(turnScript: [
                .notify("turn/started", ["threadId": "T1"]),
                .notify("item/started", ["threadId": "T1", "item": ["type": type, "id": "x"]]),
                .hang,
            ])
            await expectFailure(.toolAttempt(type), server)
            XCTAssertTrue(server.sentMethods.contains("turn/interrupt"), type)
        }
    }

    func testAHookFails() async {
        let server = FakeCodexServer(turnScript: [.notify("hook/started", ["threadId": "T1"]), .hang])
        await expectFailure(.toolAttempt("hook"), server)
    }

    func testApprovalRequestsAreRejectedAndEndTheTurn() async throws {
        let server = FakeCodexServer(turnScript: [.request(id: "req-7", method: "item/commandExecution/requestApproval"), .hang])
        await expectFailure(.serverRequest("item/commandExecution/requestApproval"), server)
        let reply = try XCTUnwrap(server.sent.first { $0["id"] as? String == "req-7" })
        XCTAssertNotNil(reply["error"])
        XCTAssertNil(reply["result"])
    }

    func testATokenRefreshRequestIsRejectedButTheTurnGoesOn() async throws {
        let server = FakeCodexServer(turnScript: [.request(id: 42, method: "account/chatgptAuthTokens/refresh")]
                                     + FakeCodexServer.replying("Fine"))
        let events = try await run(server)
        XCTAssertTrue(events.contains(.finished))
        XCTAssertNotNil(server.sent.first { $0["id"] as? Int == 42 }?["error"])
    }

    func testNotSignedIn() async {
        var results = FakeCodexServer.defaultResults
        results["account/read"] = ["account": NSNull(), "requiresOpenaiAuth": true]
        let server = FakeCodexServer(results: results)
        await expectFailure(.notSignedIn, server)
        XCTAssertFalse(server.sentMethods.contains("thread/start"))
    }

    func testOnlyAChatGPTAccountGetsAnything() async {
        for account in [["account": ["type": "apiKey"], "requiresOpenaiAuth": true],
                        ["account": ["type": "amazonBedrock"], "requiresOpenaiAuth": false],
                        ["account": ["type": "gcp"], "requiresOpenaiAuth": false],
                        ["account": NSNull(), "requiresOpenaiAuth": false]] as [[String: Any]] {
            var results = FakeCodexServer.defaultResults
            results["account/read"] = account
            let server = FakeCodexServer(results: results)
            do {
                _ = try await run(server)
                XCTFail("expected a refusal for \(account)")
            } catch {
                XCTAssertTrue((error as? CodexFailure)?.errorDescription?.contains("codex login") ?? false, "\(error)")
            }
            XCTAssertFalse(server.sentMethods.contains("thread/start"), "\(account)")
            XCTAssertFalse(server.sentMethods.contains("turn/start"), "\(account)")
            XCTAssertTrue(server.isClosed)
        }
    }

    func testAMissingOrMalformedConfigStopsBeforeTheThread() async {
        for config in [[:], ["config": NSNull()], ["config": ["mcp_servers": "x"]], ["config": ["plugins": [1, 2]]]] as [[String: Any]] {
            var results = FakeCodexServer.defaultResults
            results["config/read"] = config
            let server = FakeCodexServer(results: results)
            do {
                _ = try await run(server)
                XCTFail("expected a failure for \(config)")
            } catch {
                guard case .protocolError = error as? CodexFailure else { return XCTFail("\(error)") }
            }
            XCTAssertFalse(server.sentMethods.contains("thread/start"), "\(config)")
            XCTAssertTrue(server.isClosed)
        }
    }

    func testASubstitutedModelStopsBeforeTheTurn() async {
        var results = FakeCodexServer.defaultResults
        results["thread/start"] = ["thread": ["id": "T1"], "model": "gpt-6.2-sol", "modelProvider": "openai"]
        let server = FakeCodexServer(results: results)
        await expectFailure(.modelSubstituted(requested: "gpt-6.3-astra", actual: "gpt-6.2-sol"), server)
        XCTAssertFalse(server.sentMethods.contains("turn/start"), "the input is never sent")

        var foreign = FakeCodexServer.defaultResults
        foreign["thread/start"] = ["thread": ["id": "T1"], "model": "gpt-6.3-astra", "modelProvider": "lmstudio"]
        let other = FakeCodexServer(results: foreign)
        await expectFailure(.foreignEndpoint("modelProvider"), other)
        XCTAssertFalse(other.sentMethods.contains("turn/start"))
    }

    func testAProjectInstructionFileStopsBeforeTheTurn() async {
        var results = FakeCodexServer.defaultResults
        results["thread/start"] = ["thread": ["id": "T1"], "model": "gpt-6.3-astra", "modelProvider": "openai",
                                   "instructionSources": ["/Users/someone/project/AGENTS.md"]]
        let server = FakeCodexServer(results: results)
        await expectFailure(.protocolError("thread/start loaded a project instruction file"), server)
        XCTAssertFalse(server.sentMethods.contains("turn/start"))
    }

    func testNotInstalled() async {
        do {
            try await CodexTransport.runTurn(request(), launcher: MissingCodexLauncher()) { _ in }
            XCTFail()
        } catch {
            XCTAssertEqual(error as? CodexFailure, .notInstalled)
        }
    }

    func testFailedTurnsMapToActionableFailures() async {
        let cases: [([String: Any], CodexFailure)] = [
            (["message": "401", "codexErrorInfo": "unauthorized"], .notSignedIn),
            (["message": "Limit reached.\nmore", "codexErrorInfo": "usageLimitExceeded"], .usageLimit("Limit reached.")),
            (["message": "nope", "codexErrorInfo": "modelNotFound"], .modelNotFound("gpt-6.3-astra")),
            (["message": "too long", "codexErrorInfo": "contextWindowExceeded"], .contextTooLong),
            (["message": "boom", "codexErrorInfo": ["httpConnectionFailed": ["httpStatusCode": 502]]], .turnFailed("boom")),
        ]
        for (error, expected) in cases {
            let server = FakeCodexServer(turnScript: [FakeCodexServer.completed(status: "failed", error: error)])
            await expectFailure(expected, server)
        }
    }

    func testAnRPCErrorFailsTheRequest() async {
        let server = FakeCodexServer()
        server.errors["thread/start"] = "unknown model foo"
        await expectFailure(.requestRefused(method: "thread/start", code: -32000), server)
        XCTAssertFalse(server.sentMethods.contains("turn/start"))
    }

    func testIdleTimeout() async {
        let server = FakeCodexServer(turnScript: [.notify("turn/started", ["threadId": "T1"]), .hang])
        await expectFailure(.timedOut(seconds: 1), server, request(idle: .milliseconds(50)))
        XCTAssertTrue(server.sentMethods.contains("turn/interrupt"))
    }

    func testProcessExit() async {
        let server = FakeCodexServer(turnScript: [.notify("turn/started", ["threadId": "T1"]), .exit])
        await expectFailure(.processExited, server)
    }

    func testCancellationInterruptsAndEndsTheProcess() async throws {
        let server = FakeCodexServer(turnScript: [.notify("turn/started", ["threadId": "T1"]), .hang])
        let launcher = FakeCodexLauncher(server: server)
        let request = self.request()
        let started = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            try await CodexTransport.runTurn(request, launcher: launcher) { event in
                if event == .started { started.withLock { $0 = true } }
            }
        }
        await waitForCondition { started.withLock { $0 } }
        task.cancel()
        do {
            try await task.value
            XCTFail("expected a cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(server.sentMethods.contains("turn/interrupt"))
        XCTAssertTrue(server.isClosed)
    }

    func testSeparateMessagesNeverShareALineAndWholeMessagesCount() async throws {
        let server = FakeCodexServer(turnScript: [
            .notify("item/started", ["threadId": "T1", "item": ["type": "agentMessage", "id": "a"]]),
            .notify("item/agentMessage/delta", ["threadId": "T1", "itemId": "a", "delta": "click #1"]),
            .notify("item/completed", ["threadId": "T1", "item": ["type": "agentMessage", "id": "a", "text": "click #1"]]),
            .notify("item/completed", ["threadId": "T1", "item": ["type": "agentMessage", "id": "b", "text": "done"]]),
            .notify("item/agentMessage/delta", ["threadId": "OTHER", "itemId": "z", "delta": "ignored"]),
            FakeCodexServer.completed(),
        ])
        let events = try await run(server)
        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
        XCTAssertEqual(text, "click #1\ndone")
    }

    func testListModels() async throws {
        let models = try await CodexTransport.listModels(launcher: FakeCodexLauncher(server: FakeCodexServer()))
        XCTAssertEqual(models, ["gpt-6.3-astra", "gpt-6.2-sol"])
    }

    // MARK: Conversation → input

    func testInputOfASingleMessage() {
        let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0x01])
        let plan = HTTPModelRequestPlan(config: config, messages: [.user([.jpeg(jpeg), .text("<screen>…</screen>")])])
        XCTAssertEqual(CodexTransport.input(for: plan), [.text("<screen>…</screen>"), .jpeg(jpeg)])
    }

    func testInputCarriesTheHistoryAsATranscriptWithoutOldScreenshots() throws {
        var config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        config.exampleUser = "EXAMPLE Q"
        config.exampleReply = "EXAMPLE A"
        let old = Data([0xFF, 0xD8, 0xFF, 0x01])
        let new = Data([0xFF, 0xD8, 0xFF, 0x02])
        let plan = HTTPModelRequestPlan(config: config, messages: [
            .user([.jpeg(old), .text("open safari")]), .assistant("click #3"), .user([.jpeg(new), .text("now?")]),
        ])
        let input = CodexTransport.input(for: plan)
        XCTAssertEqual(input.count, 2)
        XCTAssertEqual(input.last, .jpeg(new))
        guard case let .text(text) = input[0] else { return XCTFail() }
        XCTAssertTrue(text.contains("[User]\nEXAMPLE Q\n[Assistant]\nEXAMPLE A"), text)
        XCTAssertTrue(text.contains("[User]\n\(HTTPModelHistory.omittedScreenshotNote)\nopen safari\n[Assistant]\nclick #3\n"), text)
        XCTAssertTrue(text.hasSuffix("now?"), text)
        XCTAssertLessThan(text.range(of: "conversation_so_far")!.lowerBound, text.range(of: "now?")!.lowerBound)
    }

    func testInputWithoutImagesForTextOnlyModels() {
        var config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        config.sendsImages = false
        let plan = HTTPModelRequestPlan(config: config, messages: [.user([.jpeg(Data([0xFF, 0xD8, 0xFF])), .text("go")])])
        let input = CodexTransport.input(for: plan)
        XCTAssertEqual(input.count, 1)
        guard case let .text(text) = input[0] else { return XCTFail() }
        XCTAssertTrue(text.contains(HTTPModelHistory.imageUnsupportedNote) && text.contains("go"))
    }

    func testTheHTTPTransportHandsCodexOver() async throws {
        let server = FakeCodexServer(turnScript: FakeCodexServer.replying("ready"))
        CodexTransport.setLauncherForTesting(FakeCodexLauncher(server: server))
        defer { CodexTransport.setLauncherForTesting(nil) }
        let plan = HTTPModelRequestPlan(config: ModelPreset.codex.makeConfig(systemPrompt: "S"), messages: [.user([.text("x")])])
        var events: [HTTPStreamEvent] = []
        try await HTTPModelTransport.run(plan, session: URLSession(configuration: .ephemeral)) { events.append($0) }
        XCTAssertTrue(events.contains(.finished))
        XCTAssertEqual(server.params(of: "thread/start")?["baseInstructions"] as? String, "S")
    }

    func testUsageLimitSignalsImmediatelyBeforeReadingRateLimitsOnSameConnection() async {
        XCTAssertEqual(CodexTransport.rateLimitsReadLimit, .seconds(5))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3600)
        let tracker = CodexAccountTracker()
        let server = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        server.results[CodexAppServer.rateLimitsReadMethod] = [
            "rateLimits": [
                "primary": ["usedPercent": 100, "resetsAt": reset.timeIntervalSince1970],
                "secondary": ["usedPercent": 20, "resetsAt": now.addingTimeInterval(5 * 86_400).timeIntervalSince1970],
            ],
        ]
        var rateLimitsSeenAtSignal = false
        var events: [HTTPStreamEvent] = []
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server),
                                             tracker: tracker, rateLimitsLimit: .seconds(2), now: { now }) { event in
                if event == .planLimitDetected {
                    rateLimitsSeenAtSignal = server.sentMethods.contains(CodexAppServer.rateLimitsReadMethod)
                }
                events.append(event)
            }
            XCTFail("expected usageLimit")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .usageLimit("Limit reached."))
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(rateLimitsSeenAtSignal, "planLimitDetected fires before account/rateLimits/read is sent")
        XCTAssertEqual(events, [.planLimitDetected, .planLimitReset(reset)])
        XCTAssertEqual(server.sentMethods.filter { $0 == CodexAppServer.rateLimitsReadMethod }.count, 1)
        XCTAssertTrue(server.isClosed)
    }

    func testUsageLimitMissingMethodAndHungReadYieldNilResetWithoutUpdateRequired() async {
        for (code, message) in [(-32601, "method not found"),
                                (-32600, "unknown variant `account/rateLimits/read`")] {
            let tracker = CodexAccountTracker()
            let server = FakeCodexServer(turnScript: [
                FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
            ])
            server.errors[CodexAppServer.rateLimitsReadMethod] = message
            server.errorCodes[CodexAppServer.rateLimitsReadMethod] = code
            var events: [HTTPStreamEvent] = []
            do {
                try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server),
                                                 tracker: tracker, rateLimitsLimit: .seconds(1)) { events.append($0) }
                XCTFail("expected usageLimit")
            } catch let failure as CodexFailure {
                XCTAssertEqual(failure, .usageLimit("Limit reached."))
            } catch {
                XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(events, [.planLimitDetected, .planLimitReset(nil)])
            XCTAssertEqual(tracker.snapshot.status, .chatGPT, "missing optional method must not mark CLI outdated")
            XCTAssertTrue(server.isClosed)
        }

        // Hung account/rateLimits/read stops at rateLimitsLimit and yields nil.
        let hung = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        hung.silentMethods.insert(CodexAppServer.rateLimitsReadMethod)
        var events: [HTTPStreamEvent] = []
        let started = ContinuousClock.now
        do {
            // The turn's own limits are far away, so only the limit of this read can end it.
            try await CodexTransport.runTurn(request(idle: .seconds(60), total: .seconds(120)),
                                             launcher: FakeCodexLauncher(server: hung),
                                             tracker: CodexAccountTracker(), rateLimitsLimit: .milliseconds(80)) {
                events.append($0)
            }
            XCTFail("expected usageLimit")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .usageLimit("Limit reached."))
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(30), "ended by the read's own limit")
        XCTAssertEqual(events, [.planLimitDetected, .planLimitReset(nil)])
        XCTAssertTrue(hung.isClosed)

        // An analysis that nothing takes over fails at once, without the read.
        let plain = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        plain.silentMethods.insert(CodexAppServer.rateLimitsReadMethod)
        events = []
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: plain),
                                             tracker: CodexAccountTracker(), readsPlanLimitReset: false) { events.append($0) }
            XCTFail("expected usageLimit")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .usageLimit("Limit reached."))
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(events, [])
        XCTAssertTrue(plain.isClosed)
    }

    func testAccountChangeDuringRateLimitsReadBecomesAccountError() async {
        // 1. Server sends account/updated before answering account/rateLimits/read.
        let tracker = CodexAccountTracker()
        let server = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        server.stepsBefore[CodexAppServer.rateLimitsReadMethod] = [.notify(CodexAppServer.accountUpdatedMethod, [:])]
        var events: [HTTPStreamEvent] = []
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server),
                                             tracker: tracker, rateLimitsLimit: .seconds(1)) { events.append($0) }
            XCTFail("expected accountChangedDuringTurn")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .accountChangedDuringTurn)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(events, [.planLimitDetected], "no planLimitReset emitted after account change")
        XCTAssertEqual(tracker.snapshot.continuity, .changed)
        XCTAssertTrue(server.isClosed)

        // 2. Concurrent account revision change noticed when account/rateLimits/read runs.
        let concurrentTracker = CodexAccountTracker()
        let server2 = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Limit reached.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        server2.onMethod[CodexAppServer.rateLimitsReadMethod] = { concurrentTracker.endAccount() }
        events = []
        do {
            try await CodexTransport.runTurn(request(), launcher: FakeCodexLauncher(server: server2),
                                             tracker: concurrentTracker, rateLimitsLimit: .seconds(1)) { events.append($0) }
            XCTFail("expected accountChangedDuringTurn")
        } catch let failure as CodexFailure {
            XCTAssertEqual(failure, .accountChangedDuringTurn)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(events, [.planLimitDetected])
        XCTAssertTrue(server2.isClosed)
    }
}

/// Polls `condition` (off the main actor).
func waitForCondition(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line,
                      _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return XCTFail("timed out", file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(2))
    }
}

// MARK: - HTTPModelSession over Codex

/// Hands out a fresh fake server per launch (one process per request, like the real launcher).
final class FakeCodexFactory: CodexLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var scripts: [[FakeCodexServer.Step]]
    private var _servers: [FakeCodexServer] = []

    init(_ scripts: [[FakeCodexServer.Step]]) { self.scripts = scripts }

    var servers: [FakeCodexServer] { lock.withLock { _servers } }

    func launch() throws -> CodexChannel {
        lock.withLock {
            let script = scripts.isEmpty ? FakeCodexServer.replying("ok") : scripts.removeFirst()
            let server = FakeCodexServer(turnScript: script)
            _servers.append(server)
            return server
        }
    }
}

@MainActor
final class CodexSessionTests: XCTestCase {
    private var events: [ClaudeEvent] = []
    private var session: HTTPModelSession?

    override func setUp() async throws {
        L10n.setSelection(.english)
    }

    override func tearDown() async throws {
        session?.shutdown()
        session = nil
        CodexTransport.setLauncherForTesting(nil)
        L10n.setSelection(.system)
    }

    private func makeSession(_ factory: FakeCodexFactory) -> HTTPModelSession {
        CodexTransport.setLauncherForTesting(factory)
        events = []
        let config = ModelPreset.codex.makeConfig(systemPrompt: "SYSTEM PROMPT")
        let session = HTTPModelSession(configProvider: { config }, effortStore: .inMemoryOnly)
        session.eventHandler = { [unowned self] in self.events.append($0) }
        self.session = session
        return session
    }

    private var results: [TurnResult] {
        events.compactMap { if case let .result(r) = $0 { return r } else { return nil } }
    }

    func testTurnsQueueAndCarryTheHistory() async throws {
        let factory = FakeCodexFactory([FakeCodexServer.replying("click #3\n"), FakeCodexServer.replying("done\n")])
        let session = makeSession(factory)
        try session.send(text: "first", imageJPEG: Data([0xFF, 0xD8, 0xFF, 0x09]), priority: nil)
        try session.send(text: "second", imageJPEG: nil, priority: nil)
        await waitUntil("2 results") { self.results.count >= 2 }
        XCTAssertEqual(results.map(\.subtype), ["success", "success"])
        XCTAssertEqual(results.map(\.text), ["click #3\n", "done\n"])
        XCTAssertEqual(results.first?.inputTokens, 120)
        XCTAssertEqual(factory.servers.count, 2, "one process per request")
        XCTAssertTrue(factory.servers.allSatisfy(\.isClosed))

        let first = try XCTUnwrap(factory.servers[0].params(of: "turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(first.map { $0["type"] as? String }, ["text", "image"])
        let second = try XCTUnwrap(factory.servers[1].params(of: "turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(second.map { $0["type"] as? String }, ["text"], "earlier screenshots are not sent again")
        let transcript = second[0]["text"] as? String ?? ""
        XCTAssertTrue(transcript.contains("first") && transcript.contains("click #3") && transcript.hasSuffix("second"), transcript)
        XCTAssertEqual(factory.servers[1].params(of: "thread/start")?["baseInstructions"] as? String, "SYSTEM PROMPT")
    }

    func testInterruptEndsTheProcessAndReportsInterrupted() async throws {
        let factory = FakeCodexFactory([[
            .notify("turn/started", ["threadId": "T1"]),
            .notify("item/agentMessage/delta", ["threadId": "T1", "itemId": "m", "delta": "partial"]),
            .hang,
        ]])
        let session = makeSession(factory)
        try session.send(text: "go", imageJPEG: nil, priority: nil)
        await waitUntil("partial text") {
            self.events.contains { if case .textDelta("partial") = $0 { return true } else { return false } }
        }
        session.interrupt()
        await waitUntil("result") { !self.results.isEmpty }
        XCTAssertEqual(results.first?.subtype, "interrupted")
        await waitUntil("closed") { factory.servers.first?.isClosed ?? false }
        XCTAssertTrue(factory.servers[0].sentMethods.contains("turn/interrupt"))
    }

    func testAToolAttemptFailsTheTurnWithAMessage() async throws {
        let factory = FakeCodexFactory([[.notify("item/started", ["threadId": "T1", "item": ["type": "commandExecution", "id": "c"]]), .hang]])
        let session = makeSession(factory)
        try session.send(text: "go", imageJPEG: nil, priority: nil)
        await waitUntil("result") { !self.results.isEmpty }
        XCTAssertEqual(results.first?.isError, true)
        XCTAssertTrue(results.first?.text?.contains("Codex tool") ?? false, results.first?.text ?? "")
    }

    func testConnectionTestAndModelList() async throws {
        CodexTransport.setLauncherForTesting(FakeCodexFactory([FakeCodexServer.replying("ready")]))
        let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        let test = await HTTPModelSession.testConnection(config)
        XCTAssertTrue(test.ok, test.message)
        XCTAssertTrue(test.message.hasPrefix("Connected to Codex (gpt-6.3-astra)"), test.message)
        XCTAssertNotNil(test.firstTokenMs)

        let models = try await HTTPModelSession.listModels(config)
        XCTAssertEqual(models.first, "gpt-6.3-astra")

        CodexTransport.setLauncherForTesting(MissingCodexLauncher())
        let missing = await HTTPModelSession.testConnection(config)
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(missing.message.contains("Codex CLI"), missing.message)
        do {
            _ = try await HTTPModelSession.listModels(config)
            XCTFail()
        } catch let error as ModelListingError {
            XCTAssertTrue(error.message.contains("Codex CLI"))
        }
    }

    func testUsageLimitDeliversPlanLimitDetectedAndTypedTurnResult() async throws {
        let reset = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 3600).rounded())
        let server = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Quota hit.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        server.results[CodexAppServer.rateLimitsReadMethod] = [
            "rateLimits": ["primary": ["usedPercent": 100, "resetsAt": reset.timeIntervalSince1970]],
        ]
        let factory = SingleServerCodexLauncher(server: server)
        CodexTransport.setLauncherForTesting(factory)
        events = []
        let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        let session = HTTPModelSession(configProvider: { config }, effortStore: .inMemoryOnly)
        session.eventHandler = { [unowned self] in self.events.append($0) }
        self.session = session

        try session.send(text: "go", imageJPEG: nil, priority: nil)
        await waitUntil("result") { !self.results.isEmpty }
        let detectedIndex = try XCTUnwrap(events.firstIndex { if case .planLimitDetected = $0 { return true } else { return false } })
        let resultIndex = try XCTUnwrap(events.firstIndex { if case .result = $0 { return true } else { return false } })
        XCTAssertLessThan(detectedIndex, resultIndex, "planLimitDetected arrives before result")
        XCTAssertEqual(results.first?.errorKind, .planLimit(resetsAt: reset))
        XCTAssertEqual(results.first?.terminalReason, TurnResult.modelAPIErrorReason)
        XCTAssertEqual(results.first?.text, CodexFailure.usageLimit("Quota hit.").errorDescription,
                       "existing error message must not change")
    }

    func testOtherCodexFailuresAreNotPlanLimits() async throws {
        let failures: [[String: Any]] = [
            ["message": "401", "codexErrorInfo": "unauthorized"],
            ["message": "boom", "codexErrorInfo": ["httpConnectionFailed": ["httpStatusCode": 502]]],
            ["message": "Usage limit words in a plain failure"],
            ["message": "too long", "codexErrorInfo": "contextWindowExceeded"],
        ]
        for failure in failures {
            let server = FakeCodexServer(turnScript: [FakeCodexServer.completed(status: "failed", error: failure)])
            CodexTransport.setLauncherForTesting(SingleServerCodexLauncher(server: server))
            events = []
            let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
            let session = HTTPModelSession(configProvider: { config }, effortStore: .inMemoryOnly)
            session.eventHandler = { [unowned self] in self.events.append($0) }
            self.session = session

            try session.send(text: "go", imageJPEG: nil, priority: nil)
            await waitUntil("result") { !self.results.isEmpty }
            XCTAssertEqual(results.first?.isError, true, "\(failure)")
            XCTAssertNil(results.first?.errorKind, "\(failure)")
            XCTAssertFalse(events.contains { if case .planLimitDetected = $0 { true } else { false } }, "\(failure)")
        }
    }

    func testAccountChangeDuringRateLimitsReadProducesConnectionLostNotPlanLimit() async throws {
        let server = FakeCodexServer(turnScript: [
            FakeCodexServer.completed(status: "failed", error: ["message": "Quota hit.", "codexErrorInfo": "usageLimitExceeded"]),
        ])
        server.stepsBefore[CodexAppServer.rateLimitsReadMethod] = [.notify(CodexAppServer.accountUpdatedMethod, [:])]
        let factory = SingleServerCodexLauncher(server: server)
        CodexTransport.setLauncherForTesting(factory)
        events = []
        let config = ModelPreset.codex.makeConfig(systemPrompt: "S")
        let session = HTTPModelSession(configProvider: { config }, effortStore: .inMemoryOnly)
        session.eventHandler = { [unowned self] in self.events.append($0) }
        self.session = session

        try session.send(text: "go", imageJPEG: nil, priority: nil)
        await waitUntil("result") { !self.results.isEmpty }
        XCTAssertEqual(results.first?.terminalReason, TurnResult.connectionLostReason)
        XCTAssertNil(results.first?.errorKind, "account change must not be reported as a plan limit")
    }
}

private struct SingleServerCodexLauncher: CodexLauncher {
    let server: FakeCodexServer
    func launch() throws -> CodexChannel { server }
}

// MARK: - Clip analysis

final class CodexMediaTests: XCTestCase {
    private let frame1 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
    private let frame2 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x02])
    private let wav = Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEfmt ".utf8)

    func testInputOrderAndLabels() throws {
        let input = try CodexMedia.input(prompt: " What happens? ", frames: [frame1, frame2], audioWAV: wav)
        XCTAssertEqual(input, [
            .text("What happens?\n\nAttached: 2 frames in time order, then the clip's audio."),
            .text("Frame 1 of 2"), .jpeg(frame1), .text("Frame 2 of 2"), .jpeg(frame2), .wav(wav),
        ])
        XCTAssertEqual(try CodexMedia.input(prompt: "", frames: [], audioWAV: wav),
                       [.text("Describe this clip.\n\nAttached: the clip's audio."), .wav(wav)])
        XCTAssertEqual(try CodexMedia.input(prompt: "x", frames: [frame1], audioWAV: Data()).last, .jpeg(frame1))
    }

    func testInvalidMedia() {
        XCTAssertThrowsError(try CodexMedia.input(prompt: "x", frames: [], audioWAV: Data()))
        XCTAssertThrowsError(try CodexMedia.input(prompt: "x", frames: [Data("PNG".utf8)], audioWAV: wav)) {
            XCTAssertEqual($0 as? CodexFailure, .invalidMedia("frame 1 isn't a JPEG image"))
        }
        XCTAssertThrowsError(try CodexMedia.input(prompt: "x", frames: [frame1], audioWAV: Data("ID3 mp3 data".utf8))) {
            XCTAssertEqual($0 as? CodexFailure, .invalidMedia("the audio isn't a WAV file"))
        }
        XCTAssertThrowsError(try CodexMedia.input(prompt: "x", frames: Array(repeating: frame1, count: CodexMedia.maxFrames + 1), audioWAV: wav))
    }

    func testAnalyzeSendsEverythingToAstraAndReturnsTheDescription() async throws {
        let server = FakeCodexServer(turnScript: FakeCodexServer.replying("  A user opens Safari and says hello.\n"))
        let text = try await CodexMedia.analyze(prompt: "Describe", frames: [frame1, frame2], audioWAV: wav,
                                                launcher: FakeCodexLauncher(server: server))
        XCTAssertEqual(text, "A user opens Safari and says hello.")
        let thread = try XCTUnwrap(server.params(of: "thread/start"))
        XCTAssertEqual(thread["model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual(thread["ephemeral"] as? Bool, true)
        XCTAssertTrue((thread["baseInstructions"] as? String ?? "").contains("description only"))
        let input = try XCTUnwrap(server.params(of: "turn/start")?["input"] as? [[String: Any]])
        XCTAssertEqual(input.map { $0["type"] as? String }, ["text", "text", "image", "text", "image", "audio"])
        XCTAssertTrue((input.last?["url"] as? String ?? "").hasPrefix("data:audio/wav;base64,"))
        XCTAssertTrue(server.isClosed)
    }

    func testAnalyzeEmptyReplyAndFailure() async {
        let empty = FakeCodexServer(turnScript: [FakeCodexServer.completed()])
        do {
            _ = try await CodexMedia.analyze(prompt: "x", frames: [frame1], audioWAV: wav, launcher: FakeCodexLauncher(server: empty))
            XCTFail()
        } catch {
            XCTAssertEqual(error as? CodexFailure, .emptyReply)
        }
        let tool = FakeCodexServer(turnScript: [.notify("item/started", ["threadId": "T1", "item": ["type": "webSearch", "id": "w"]]), .hang])
        do {
            _ = try await CodexMedia.analyze(prompt: "x", frames: [frame1], audioWAV: wav, launcher: FakeCodexLauncher(server: tool))
            XCTFail()
        } catch {
            XCTAssertEqual(error as? CodexFailure, .toolAttempt("webSearch"))
        }
    }

    // MARK: A clip belongs to the account it was started under

    private let setupMethods = ["initialize", "initialized", "config/read", "account/read"]
    /// The account `FakeCodexServer.defaultResults` reports.
    private let accountA: [String: Any] = ["account": ["type": "chatgpt", "email": "test@example.com", "planType": "plus"]]
    private let accountB: [String: Any] = ["account": ["type": "chatgpt", "email": "b@example.com", "planType": "plus"]]

    /// A tracker that confirmed `accountA`, as a check or an earlier request would have, and the clip's binding.
    private func trackerOnAccountA() throws -> (CodexAccountTracker, CodexMedia.AccountBinding) {
        let tracker = CodexAccountTracker()
        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        return (tracker, try XCTUnwrap(CodexMedia.accountBinding(tracker.snapshot)))
    }

    private func analyzeBound(_ server: FakeCodexServer, tracker: CodexAccountTracker,
                              account: CodexMedia.AccountBinding) async throws -> String {
        try await CodexMedia.analyze(prompt: "Describe", frames: [frame1], audioWAV: wav, account: account,
                                     launcher: FakeCodexLauncher(server: server), tracker: tracker,
                                     idleTimeout: .seconds(5), totalTimeout: .seconds(10))
    }

    private func failure(_ server: FakeCodexServer, tracker: CodexAccountTracker,
                         account: CodexMedia.AccountBinding) async -> Error? {
        do {
            let text = try await analyzeBound(server, tracker: tracker, account: account)
            XCTFail("expected a refusal, got \(text.count) characters")
            return nil
        } catch { return error }
    }

    func testOnlyAConfirmedAccountCodexCanNameBindsAClip() {
        let tracker = CodexAccountTracker()
        XCTAssertNil(CodexMedia.accountBinding(tracker.snapshot), "nothing read yet")

        tracker.confirmed(nil, refreshed: false)
        XCTAssertEqual(tracker.snapshot.status, .chatGPT)
        XCTAssertNil(CodexMedia.accountBinding(tracker.snapshot), "a ChatGPT account Codex can't name may be anyone's")

        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        let first = CodexMedia.accountBinding(tracker.snapshot)
        XCTAssertEqual(first?.revision, tracker.snapshot.accountRevision)

        tracker.confirmed(CodexAccountIdentity(accountRead: accountA), refreshed: false)
        XCTAssertEqual(CodexMedia.accountBinding(tracker.snapshot), first, "the same account read again keeps the binding")

        tracker.confirmed(CodexAccountIdentity(accountRead: accountB), refreshed: false)
        let second = CodexMedia.accountBinding(tracker.snapshot)
        XCTAssertNotNil(second, "another account Codex named is a confirmed one")
        XCTAssertNotEqual(second, first)

        tracker.endAccount()
        XCTAssertNil(CodexMedia.accountBinding(tracker.snapshot), "an ended sign-in binds nothing")

        tracker.confirmed(CodexAccountIdentity(accountRead: accountB), refreshed: false)
        XCTAssertNotNil(CodexMedia.accountBinding(tracker.snapshot))
        tracker.record(.notSignedIn, sessionConfirmed: false)
        XCTAssertNil(CodexMedia.accountBinding(tracker.snapshot), "signed out")
    }

    func testABoundClipGoesToItsAccountAndNoOther() async throws {
        let (tracker, account) = try trackerOnAccountA()
        let same = FakeCodexServer(turnScript: FakeCodexServer.replying("A window opens."))
        let text = try await analyzeBound(same, tracker: tracker, account: account)
        XCTAssertEqual(text, "A window opens.")
        XCTAssertEqual(same.sentMethods, setupMethods + ["thread/start", "turn/start"])
        XCTAssertEqual(CodexMedia.accountBinding(tracker.snapshot), account, "the same account read again")

        let other = FakeCodexServer(turnScript: FakeCodexServer.replying("Someone else's answer."))
        other.results["account/read"] = accountB
        let error = await failure(other, tracker: tracker, account: account)
        XCTAssertEqual(error as? CodexFailure, .accountChanged)
        XCTAssertEqual(other.sentMethods, setupMethods, "no thread, and the clip never leaves the Mac")
        XCTAssertTrue(other.isClosed)
    }

    func testAnAccountThatChangedBeforeSendingStartsNoProcess() async throws {
        let changes: [(String, (CodexAccountTracker) -> Void)] = [
            ("another account confirmed", { $0.confirmed(CodexAccountIdentity(accountRead: self.accountB), refreshed: false) }),
            ("an account Codex can't name", { $0.confirmed(nil, refreshed: false) }),
            ("account/updated", { $0.endAccount() }),
            ("signed out", { $0.record(.notSignedIn, sessionConfirmed: false) }),
            ("an API key", { $0.record(.notChatGPTAccount("apiKey"), sessionConfirmed: false) }),
        ]
        for (name, change) in changes {
            let (tracker, account) = try trackerOnAccountA()
            change(tracker)
            let server = FakeCodexServer(turnScript: FakeCodexServer.replying("late"))
            let error = await failure(server, tracker: tracker, account: account)
            XCTAssertEqual(error as? CodexFailure, .accountChanged, name)
            XCTAssertEqual(server.sentMethods, [], "\(name): no process is asked anything")
        }
    }

    func testAnAccountThatChangesWhileTheThreadIsMadeGetsNoClip() async throws {
        let changes: [(String, @Sendable (CodexAccountTracker) -> Void)] = [
            ("another account confirmed", { [accountB = self.accountB] in $0.confirmed(CodexAccountIdentity(accountRead: accountB), refreshed: false) }),
            ("signed out", { $0.record(.notSignedIn, sessionConfirmed: false) }),
        ]
        for (name, change) in changes {
            let (tracker, account) = try trackerOnAccountA()
            let server = FakeCodexServer(turnScript: FakeCodexServer.replying("late"))
            server.onMethod["thread/start"] = { change(tracker) }
            let error = await failure(server, tracker: tracker, account: account)
            XCTAssertEqual(error as? CodexFailure, .accountChanged, name)
            XCTAssertEqual(server.sentMethods, setupMethods + ["thread/start"], "\(name): the clip is never sent")
            XCTAssertTrue(server.isClosed, name)
        }

        let (tracker, account) = try trackerOnAccountA()
        let updated = FakeCodexServer(turnScript: FakeCodexServer.replying("late"))
        updated.stepsAfter["thread/start"] = [.notify("account/updated", ["authMode": "chatgpt"])]
        let error = await failure(updated, tracker: tracker, account: account)
        XCTAssertEqual(error as? CodexFailure, .accountChanged)
        XCTAssertFalse(updated.sentMethods.contains("turn/start"))
    }

    /// The clip went out under account A; by the time its description is back, Codex is somebody else's, signed
    /// out or unconfirmed. The description is never returned.
    func testADescriptionThatComesBackUnderAnotherAccountIsRefused() async throws {
        let changes: [(String, @Sendable (CodexAccountTracker) -> Void)] = [
            ("another account confirmed", { [accountB = self.accountB] in $0.confirmed(CodexAccountIdentity(accountRead: accountB), refreshed: false) }),
            ("an account Codex can't name", { $0.confirmed(nil, refreshed: false) }),
            ("signed out", { $0.record(.notSignedIn, sessionConfirmed: false) }),
            ("account ended", { $0.endAccount() }),
        ]
        for (name, change) in changes {
            let (tracker, account) = try trackerOnAccountA()
            let server = FakeCodexServer(turnScript: FakeCodexServer.replying("Private description."))
            // After turn/start: the clip is out, and Codex itself doesn't report the change.
            server.onMethod["turn/start"] = { change(tracker) }
            let error = await failure(server, tracker: tracker, account: account)
            XCTAssertEqual(error as? CodexFailure, .accountChangedDuringTurn, name)
            XCTAssertEqual(server.sentMethods.filter { $0 == "turn/start" }.count, 1, name)
            XCTAssertTrue(server.isClosed, name)
        }

        let (tracker, account) = try trackerOnAccountA()
        var script = FakeCodexServer.replying("Private description.")
        script.insert(.notify("account/updated", ["authMode": "chatgpt"]), at: 5) // after the first piece of text
        let reported = FakeCodexServer(turnScript: script)
        let error = await failure(reported, tracker: tracker, account: account)
        XCTAssertEqual(error as? CodexFailure, .accountChangedDuringTurn)
        XCTAssertTrue(reported.isClosed)
    }

    func testCancellingABoundClipEndsTheProcess() async throws {
        let (tracker, account) = try trackerOnAccountA()
        let server = FakeCodexServer(turnScript: [.notify("turn/started", ["threadId": "T1"]), .hang])
        let task = Task { try await self.analyzeBound(server, tracker: tracker, account: account) }
        await waitForCondition { server.sentMethods.contains("turn/start") }
        task.cancel()
        do {
            let text = try await task.value
            XCTFail("expected a cancellation, got \(text.count) characters")
        } catch is CancellationError {}
        XCTAssertTrue(server.isClosed)
        XCTAssertEqual(CodexMedia.accountBinding(tracker.snapshot), account, "a cancel says nothing about the account")
    }
}

// MARK: - Real Codex (opt-in)

/// Synthetic media for the real-Codex tests, made fresh for each test: a solid-colour JPEG drawn in memory
/// and a spoken English word rendered by the system's `say` (never played) into a private temporary
/// directory that is removed straight away. Nothing of the user's (screen, microphone, files) is used.
enum CodexSmokeMedia {
    /// A `width`×`height` JPEG filled with one sRGB colour.
    static func solidJPEG(red: CGFloat, green: CGFloat, blue: CGFloat, width: Int = 64, height: Int = 64) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.featureUnsupported)
        }
        context.setFillColor(CGColor(colorSpace: space, components: [red, green, blue, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw CocoaError(.featureUnsupported) }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            throw CocoaError(.featureUnsupported)
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.featureUnsupported) }
        return data as Data
    }

    /// `text` spoken by the Samantha voice as a 16 kHz 16-bit mono WAV, rendered to a file (not played).
    static func spokenWAV(_ text: String) throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("speech.wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", output.path, "--file-format=WAVE", "--data-format=LEI16@16000", text]
        say.standardOutput = FileHandle.nullDevice
        say.standardError = FileHandle.nullDevice
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try Data(contentsOf: output)
    }
}

/// Runs the real `codex app-server` with the signed-in account on synthetic media only (see
/// `CodexSmokeMedia`). Opt-in: GLIDE_CODEX_SMOKE=1 swift test --filter CodexSmokeTests
final class CodexSmokeTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GLIDE_CODEX_SMOKE"] == "1", "set GLIDE_CODEX_SMOKE=1")
    }

    func testSyntheticMediaIsWhatItClaims() throws {
        let jpeg = try CodexSmokeMedia.solidJPEG(red: 1, green: 0, blue: 0)
        XCTAssertTrue(CodexMedia.isJPEG(jpeg))
        let wav = try CodexSmokeMedia.spokenWAV("pineapple")
        XCTAssertTrue(CodexMedia.isWAV(wav))
        XCTAssertGreaterThan(wav.count, 16_000, "at least half a second of 16 kHz 16-bit audio")
    }

    func testRealTextTurn() async throws {
        let config = ModelPreset.codex.makeConfig(systemPrompt: "You are a connection test. Reply with exactly one word.")
        let result = await HTTPModelSession.testConnection(config)
        print("[codex smoke] testConnection ok=\(result.ok) first=\(result.firstTokenMs ?? -1) ms total=\(result.totalMs ?? -1) ms: \(result.message)")
        XCTAssertTrue(result.ok, result.message)
    }

    func testRealImageTurnThroughTheSession() async throws {
        let jpeg = try CodexSmokeMedia.solidJPEG(red: 1, green: 0, blue: 0)
        let config = ModelPreset.codex.makeConfig(systemPrompt: "Answer with one lowercase English word: the colour that fills the image.")
        let plan = HTTPModelRequestPlan(config: config, messages: [.user([.jpeg(jpeg), .text("Which colour?")])])
        var reply = ""
        let started = ContinuousClock.now
        try await HTTPModelTransport.run(plan, session: URLSession(configuration: .ephemeral)) {
            if case let .text(text) = $0 { reply += text }
        }
        print("[codex smoke] image reply=\(reply.debugDescription) in \(started.duration(to: .now))")
        XCTAssertTrue(reply.lowercased().contains("red"), reply)
    }

    func testRealClipAnalysis() async throws {
        let jpeg = try CodexSmokeMedia.solidJPEG(red: 0, green: 0, blue: 1)
        let wav = try CodexSmokeMedia.spokenWAV("pineapple")
        let started = ContinuousClock.now
        let text = try await CodexMedia.analyze(
            prompt: "Which single English word is spoken in the audio, and which colour fills the frames? "
                + "Answer as: word=<word>; colour=<colour>.",
            frames: [jpeg, jpeg], audioWAV: wav)
        print("[codex smoke] analyze=\(text.debugDescription) in \(started.duration(to: .now))")
        XCTAssertTrue(text.lowercased().contains("pineapple"), text)
        XCTAssertTrue(text.lowercased().contains("blue"), text)
    }

    func testRealModelList() async throws {
        let models = try await CodexTransport.listModels()
        print("[codex smoke] models=\(models)")
        XCTAssertTrue(models.contains("gpt-6.3-astra"))
    }

    func testRealTurnStartsNoMCPServerPluginHookOrTool() async throws {
        let recorder = RecordingCodexLauncher()
        var reply = ""
        let request = CodexTurnRequest(model: "gpt-6.3-astra", baseInstructions: "Reply with one word.",
                                       input: [.text("List the tools you can call, then say ready.")], effort: "low",
                                       idleTimeout: .seconds(60), totalTimeout: .seconds(120))
        try await CodexTransport.runTurn(request, launcher: recorder) { if case let .text(t) = $0 { reply += t } }
        let methods = recorder.methods
        print("[codex smoke] notifications=\(Set(methods).sorted())")
        print("[codex smoke] item types=\(recorder.itemTypes) reply chars=\(reply.count)")
        XCTAssertFalse(methods.contains("mcpServer/startupStatus/updated"), "no MCP server starts")
        XCTAssertFalse(methods.contains { $0.hasPrefix("hook/") }, "no hook runs")
        XCTAssertTrue(Set(recorder.itemTypes).isSubset(of: CodexAppServer.allowedItemTypes))
        XCTAssertTrue(recorder.closed)
    }

    func testRealCancellationEndsTheProcess() async throws {
        let wav = try CodexSmokeMedia.spokenWAV("pineapple")
        let task = Task { try await CodexMedia.analyze(prompt: "Describe in 500 words.", frames: [], audioWAV: wav) }
        try await Task.sleep(for: .milliseconds(1500))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected a cancellation")
        } catch is CancellationError {}
        print("[codex smoke] cancelled")
    }
}

/// Wraps the real launcher and records only message names and item types (never content).
final class RecordingCodexLauncher: CodexLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private var _methods: [String] = []
    private var _itemTypes: [String] = []
    private var channel: RecordingChannel?

    var methods: [String] { lock.withLock { _methods } }
    var itemTypes: [String] { lock.withLock { _itemTypes } }
    var closed: Bool { lock.withLock { channel?.isClosed ?? false } }

    func launch() throws -> CodexChannel {
        let channel = RecordingChannel(inner: try CodexProcessLauncher().launch()) { [weak self] method, itemType in
            guard let self else { return }
            self.lock.withLock {
                self._methods.append(method)
                if let itemType { self._itemTypes.append(itemType) }
            }
        }
        lock.withLock { self.channel = channel }
        return channel
    }

    final class RecordingChannel: CodexChannel, @unchecked Sendable {
        let inner: CodexChannel
        let record: (String, String?) -> Void
        private let lock = NSLock()
        private var _closed = false
        var isClosed: Bool { lock.withLock { _closed } }

        init(inner: CodexChannel, record: @escaping (String, String?) -> Void) {
            self.inner = inner
            self.record = record
        }

        func send(_ line: Data) throws { try inner.send(line) }

        func nextLine(timeout: Duration) async throws -> Data? {
            let line = try await inner.nextLine(timeout: timeout)
            if let line, case let .notification(method, params)? = CodexAppServer.parse(line) {
                record(method, method == "item/started" ? (params["item"] as? [String: Any])?["type"] as? String : nil)
            }
            return line
        }

        func close() {
            lock.withLock { _closed = true }
            inner.close()
        }
    }
}
