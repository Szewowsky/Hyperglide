import os
import XCTest
@testable import GlideCore

/// The tools for tasks: who sees them, who may call them and what a refusal says. Controlled clients in place of Claude Code,
/// Codex and Gemini, real helper processes, no T3.
final class MCPTaskToolsTests: MCPTestCase {
    private static let tasks = ["task_start", "task_wait", "task_stop", "task_view"]
    private static let good: [String: MCPJSON] = ["app": .string("Notatki"), "instruction": .string("Dopisz PRYWATNE"), "request_key": .string("1")]
    private static let someID: [String: MCPJSON] = ["task_id": .string("7d5c1d9e-7a5e-4a3e-8f4f-0b0a3b1c2d3e")]

    private var access: MCPAccess!
    private var server: MCPServer!
    private var storage: MCPTestStorage!
    private let shelf = ControlledShelfStore()
    private let lock = NSLock()
    private var cards: [MCPPairingCard?] = []
    private var clients: [MCPTestClient] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        storage = MCPTestStorage()
        try launch()
    }

    override func tearDownWithError() throws {
        clients.forEach { $0.close() }
        server.stop()
        try super.tearDownWithError()
    }

    /// The app with everything it offers, and what the last one left in its stores.
    /// - Parameter tools: instead of all of them, for what can't be turned on yet.
    private func launch(tools: [MCPTool]? = nil) throws {
        server?.stop()
        access = MCPAccess(storage: storage, supportedProjects: [.all])
        if let tools {
            server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), version: MCPBridge.version, tools: tools,
                               clock: MCPClock.now, makeCode: MCPPairing.randomCode, cardLifetime: MCPPairing.cardLifetime) { _ in }
            return try server.start()
        }
        server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: shelf, skills: ControlledSkillStore()) { [weak self] card in
            self?.lock.withLock { self?.cards.append(card) }
        }
        try server.start()
    }

    private var card: MCPPairingCard? { lock.withLock { cards.last ?? nil } }

    /// The connection made in “Connect T3 Code”.
    private func t3(_ grants: Set<MCPGrant>) throws -> (id: UUID, secret: String) {
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .all))
        let channel = UUID()
        access.open(channel, name: "claude-code", connectionID: made.id.uuidString, secret: made.secret)
        XCTAssertTrue(access.approve(channel, grants: grants))
        access.close(channel)
        return made
    }

    private func client(_ connection: (id: UUID, secret: String)? = nil, name: String = "claude-code", version: String? = "2.1.358", capabilities: MCPJSON = MCPTestClient.cards,
                        thread: String? = "watek-1", era: MCPTestClient.Era = .initialize) throws -> MCPTestClient {
        let client = try MCPTestClient(directory, name: name, version: version, capabilities: capabilities, connection: connection?.id.uuidString ?? "wspolne-id",
                                       era: era, secret: connection?.secret, thread: thread)
        clients.append(client)
        return client
    }

    private func pair(_ client: MCPTestClient, _ grants: Set<MCPGrant>) throws {
        let status = client.pairStatus()
        XCTAssertTrue(eventually { self.card?.code == status.code })
        XCTAssertTrue(server.answer(try XCTUnwrap(card).id, approve: true, grants: grants))
    }

    private func arguments(_ tool: String) -> [String: MCPJSON] { tool == "task_start" ? Self.good : Self.someID }
    /// The code whatever way it came: an error for the agent, plain data for the card.
    private func code(_ client: MCPTestClient, _ tool: String, _ arguments: [String: MCPJSON]? = nil) -> String? {
        let answer = client.call(tool, arguments ?? self.arguments(tool))
        XCTAssertEqual(answer.isError, tool != "task_view", tool)
        return tool == "task_view" ? answer.body["error"]?.string : answer.code
    }
    private func tools(_ client: MCPTestClient) -> [MCPJSON] {
        guard case .array(let tools)? = client.request("tools/list")["result"]?["tools"] else { return [] }
        return tools
    }
    private func names(_ client: MCPTestClient) -> [String] { tools(client).compactMap { $0["name"]?.string } }

    // MARK: What there is

    func testFourToolsWithTheirArgumentsAndMetadataAfterTheUnchangedOnes() throws {
        let all = tools(try client())
        XCTAssertEqual(Array(all.prefix(MCPBridge.tools.count)), MCPBridge.tools, "the earlier ones as they were")
        let tasks = Dictionary(uniqueKeysWithValues: all.dropFirst(MCPBridge.tools.count).map { ($0["name"]?.string ?? "", $0) })
        XCTAssertEqual(all.dropFirst(MCPBridge.tools.count).compactMap { $0["name"]?.string }, Self.tasks)
        for (name, required) in [("task_start", ["app", "instruction", "request_key"]), ("task_wait", ["task_id"]), ("task_stop", ["task_id"]), ("task_view", ["task_id"])] {
            let schema = try XCTUnwrap(tasks[name]?["inputSchema"])
            XCTAssertEqual(schema["required"], .array(required.map(MCPJSON.string)), name)
            XCTAssertEqual(schema["additionalProperties"], .bool(false), name)
            guard case .object(let properties)? = schema["properties"] else { return XCTFail(name) }
            XCTAssertEqual(properties.keys.sorted(), required, name)
            XCTAssertFalse(tasks[name]?["description"]?.string?.isEmpty ?? true, name)
        }
        func ui(_ visibility: [String], _ uri: String? = nil) -> MCPJSON {
            var ui: [String: MCPJSON] = ["visibility": .array(visibility.map(MCPJSON.string))]
            ui["resourceUri"] = uri.map(MCPJSON.string)
            return .object(["ui": .object(ui)])
        }
        XCTAssertEqual(tasks["task_start"]?["_meta"], ui(["model"], "ui://hyperglide/zadanie.html"))
        XCTAssertEqual(tasks["task_wait"]?["_meta"], ui(["model"]))
        XCTAssertEqual(tasks["task_stop"]?["_meta"], ui(["model", "app"]))
        XCTAssertEqual(tasks["task_view"]?["_meta"], ui(["app"]))
        for (name, isReadOnly) in [("task_start", false), ("task_wait", true), ("task_stop", false), ("task_view", true)] {
            XCTAssertEqual(tasks[name]?["annotations"]?["readOnlyHint"], .bool(isReadOnly), name)
        }
    }

    func testInstructionsFitAndTheDescriptionRepeatsTheirFirstParagraph() throws {
        let client = try client()
        let text = try XCTUnwrap(client.greeting?["result"]?["instructions"]?.string)
        XCTAssertLessThanOrEqual(text.count, 4096)
        let first = try XCTUnwrap(text.components(separatedBy: "\n\n").first)
        XCTAssertLessThanOrEqual(first.count, 512, "enough by itself")
        for name in ["task_start", "task_wait"] { XCTAssertTrue(first.contains(name), name) }
        let start = tools(client).first { $0["name"] == .string("task_start") }
        XCTAssertEqual(start?["description"]?.string?.hasPrefix(first), true)
    }

    // MARK: Who sees them

    func testOnlyClaudeCodeWithCardsInAConversationOfT3SeesThem() throws {
        let made = try t3([.shelf, .tasks])
        func ui(_ value: MCPJSON) -> MCPJSON { .object(["extensions": .object(["io.modelcontextprotocol/ui": value])]) }
        for version in ["2.1.358", "2.1.1000", "2.2", "2.10.0", "3.0.0", "10.0.1"] {
            let client = try client(made, version: version)
            XCTAssertEqual(names(client).suffix(4), Self.tasks, version)
            XCTAssertEqual(code(client, "task_start"), "access_off", version)
        }
        var others: [(String, () throws -> MCPTestClient)] = [
            ("Codex", { try self.client(made, name: "codex-mcp-client") }),
            ("Gemini", { try self.client(made, name: "gemini-cli-mcp-client") }),
            ("Gemini in T3", { try self.client(made, name: "antigravity-client", version: "v1.0.0", capabilities: .object([:])) }),
            ("another spelling", { try self.client(made, name: "Claude Code") }),
            ("a name around it", { try self.client(made, name: "claude-code-x") }),
            ("a long name", { try self.client(made, name: "claude-code" + String(repeating: "\u{200B}", count: 300)) }),
            ("a version cut to a good one", { try self.client(made, version: "2.1." + String(repeating: "0", count: 249) + "358-beta") }),
            ("a version too long", { try self.client(made, version: "2.1." + String(repeating: "0", count: 249) + "358") }),
            ("no cards", { try self.client(made, capabilities: .object([:])) }),
            ("cards without types", { try self.client(made, capabilities: ui(.object([:]))) }),
            ("cards of another type", { try self.client(made, capabilities: ui(.object(["mimeTypes": .array([.string("text/html")])]))) }),
            ("no conversation", { try self.client(made, thread: nil) }),
            ("an empty conversation", { try self.client(made, thread: "") }),
            ("a conversation too long to be one", { try self.client(made, thread: String(repeating: "w", count: 1000)) }),
        ]
        let badVersions: [String?] = ["2.1.357", "2.1.99", "2.0.999", "1.9.999", "2.1", "2", "", "2.1.x", "2.1.358-beta.1", "+2.1.358", "2..358", nil]
        for version in badVersions {
            others.append(("version \(version ?? "none")", { try self.client(made, version: version) }))
        }
        for (name, make) in others {
            let client = try make()
            XCTAssertEqual(tools(client), MCPBridge.tools, name)
            XCTAssertNil(client.greeting?["result"]?["instructions"], name)
            XCTAssertEqual(client.greeting?["result"]?["capabilities"], .object(["tools": .object([:])]), name)
            for method in ["resources/list", "resources/read"] { XCTAssertEqual(client.request(method)["error"]?["code"], .int(-32601), name) }
            for tool in Self.tasks { XCTAssertEqual(code(client, tool), "client_unsupported", "\(name): \(tool)") }
            XCTAssertFalse(client.call("shelf_list").isError, name)
        }
    }

    /// A helper of another build, or another program with a helper's signature.
    func testTheAppChecksTheClientItself() throws {
        let made = try t3([.tasks])
        let right = #"{"name":"claude-code","version":"2.1.358","showsCards":true,"conversation":"watek-1"}"#
        for (greeted, caller, expected) in [
            ("claude-code", right, "access_off"),
            // The channel was opened by somebody else, also when the card shows both names alike.
            ("codex-mcp-client", right, "client_unsupported"), (nil, right, "client_unsupported"), ("claude-code\u{200B}", right, "client_unsupported"),
            ("claude-code", right.replacingOccurrences(of: "2.1.358", with: "2.1." + String(repeating: "0", count: 300) + "358"), "client_unsupported"),
            ("claude-code", right.replacingOccurrences(of: "watek-1", with: String(repeating: "w", count: 257)), "client_unsupported"),
        ] + [
            (nil, "client_unsupported"),
            (right.replacingOccurrences(of: "claude-code", with: "codex"), "client_unsupported"),
            (right.replacingOccurrences(of: "2.1.358", with: "2.1.357"), "client_unsupported"),
            (right.replacingOccurrences(of: "true", with: "false"), "client_unsupported"),
            (right.replacingOccurrences(of: "watek-1", with: ""), "client_unsupported"),
            (right.replacingOccurrences(of: #","conversation":"watek-1""#, with: ""), "client_unsupported"),
        ].map { ("claude-code", $0.0, $0.1) } as [(String?, String?, String)] {
            let socket = try XCTUnwrap(try MCPSocket.connect(in: directory))
            defer { close(socket) }
            MCPSocket.setTimeout(10, SO_RCVTIMEO, on: socket)
            XCTAssertTrue(MCPSocket.send(MCPJSON.line(MCPFrame(kind: .hello, version: MCPBridge.version, client: greeted,
                                                               connection: made.id.uuidString, secret: made.secret)), to: socket))
            func next() throws -> MCPJSON {
                guard case .data(let data) = MCPSocket.receive(from: socket) else { return .null }
                return try JSONDecoder().decode(MCPJSON.self, from: data)
            }
            XCTAssertEqual(try next()["kind"], .string("welcome"))
            let more = caller.map { #","caller":\#($0)"# } ?? ""
            let call = #"{"kind":"call","id":1,"tool":"task_start","arguments":\#(String(decoding: MCPJSON.line(Self.good), as: UTF8.self))\#(more)}"#
            XCTAssertTrue(MCPSocket.send(Data(call.utf8), to: socket))
            XCTAssertEqual(try next()["reply"]?["body"]?["code"], .string(expected), "\(greeted ?? "nobody"), \(caller?.prefix(90) ?? "nobody")")
        }
    }

    // MARK: Greeting

    func testInT3EveryClientGoesThroughInitializeAndTheShelfAndSkillsWorkAsBefore() throws {
        let note = shelf.addUserText("Syntetyczna notatka")
        let made = try t3([.shelf, .skills])
        for (name, thread) in [("claude-code", "watek-1"), ("codex-mcp-client", "watek-2"), ("claude-code", nil), ("codex-mcp-client", nil)] as [(String, String?)] {
            for era in MCPTestClient.Era.allCases {
                let what = "\(name), \(thread ?? "outside T3"), \(era)"
                let client = try client(made, name: name, thread: thread, era: era)
                if era == .metadata {
                    let discovered = client.request("server/discover")
                    if thread == nil {
                        XCTAssertEqual(discovered["result"]?["supportedVersions"], .array(["2026-07-28", "2025-11-25", "2025-06-18", "2024-11-05"].map(MCPJSON.string)), what)
                        XCTAssertEqual(discovered["result"]?["capabilities"], .object(["tools": .object([:])]), what)
                    } else {
                        XCTAssertEqual(discovered["error"]?["code"], .int(-32601), what)
                        XCTAssertEqual(discovered["error"]?["message"], .string("Method not found"), what)
                        client.initialize()
                        XCTAssertEqual(client.greeting?["result"]?["protocolVersion"], .string("2025-11-25"), what)
                    }
                }
                XCTAssertEqual(names(client).count, MCPBridge.tools.count + (name == "claude-code" && thread != nil ? 4 : 0), what)
                let status = client.pairStatus()
                XCTAssertEqual(status.state, "paired", what)
                XCTAssertEqual(status.body["access"], .object(["shelf": .bool(true), "skills": .bool(true)]), what)
                XCTAssertEqual(client.call("shelf_get", ["id": .string(note.uuidString)]).body["text"], .string("Syntetyczna notatka"), what)
                XCTAssertFalse(client.call("skills_list").isError, what)
                let add: [String: MCPJSON] = ["session": .string(status.session), "request_key": .string("1"), "text": .string("Od agenta")]
                let added = client.call("shelf_add", add)
                XCTAssertEqual(added.state, "done", what)
                XCTAssertEqual(client.call("shelf_add", add).body["result_ids"], added.body["result_ids"], what)
                XCTAssertEqual(client.call("no_such_tool").code, "-32602", what)
            }
        }
    }

    func testInT3TheFirstInitializeIsFinal() throws {
        let made = try t3([.shelf, .tasks])
        func greet(_ client: MCPTestClient, as name: String) -> MCPJSON {
            client.request("initialize", ["protocolVersion": .string("2025-11-25"), "capabilities": MCPTestClient.cards,
                                          "clientInfo": .object(["name": .string(name), "version": .string("2.1.358")])])
        }
        for (first, second, code) in [("codex-mcp-client", "claude-code", "client_unsupported"), ("claude-code", "codex-mcp-client", "access_off"),
                                      ("claude-code", "claude-code", "access_off")] {
            // Before the channel to the app is open, and after.
            for isOpen in [false, true] {
                let client = try client(made, name: first), before = names(client)
                if isOpen { XCTAssertEqual(self.code(client, "task_start"), code, first) }
                for _ in 0..<2 {
                    let again = greet(client, as: second)
                    XCTAssertEqual(again["error"]?["code"], .int(-32600), "\(first), \(second)")
                    XCTAssertNil(again["result"], "\(first), \(second)")
                }
                XCTAssertEqual(names(client), before, "\(first), \(second)")
                XCTAssertEqual(self.code(client, "task_start"), code, "\(first), \(second)")
                XCTAssertFalse(client.call("shelf_list").isError, "\(first), \(second)")
            }
        }
        // Outside T3 as before.
        let outside = try client(made, name: "codex-mcp-client", thread: nil)
        XCTAssertEqual(greet(outside, as: "claude-code")["result"], outside.greeting?["result"])
        XCTAssertFalse(outside.call("shelf_list").isError)
        XCTAssertEqual(code(outside, "task_start"), "client_unsupported")
    }

    /// What the helper would have to cut isn't sent at all: a part could look like another value.
    func testTheAppGetsWholeValuesOrNone() {
        let long = String(repeating: "0", count: 257)
        let cut = MCPTaskCaller(name: long, version: long, showsCards: true, conversation: long)
        XCTAssertEqual(MCPJSON.line(cut), Data(#"{"showsCards":true}"#.utf8))
        let whole = MCPTaskCaller(name: "claude-code", version: "2.1.358", showsCards: true, conversation: String(repeating: "w", count: 256))
        XCTAssertEqual(whole.conversation?.count, 256)
        XCTAssertTrue(whole.isSupported)
    }

    func testDiscoveryIsRefusedInT3AlsoWithoutMetadata() throws {
        let client = try MCPTestClient(directory, era: .metadata, thread: "watek-1")
        clients.append(client)
        client.writeRaw(#"{"jsonrpc":"2.0","id":"probe:1","method":"server/discover"}"#)
        XCTAssertEqual(client.message(id: .string("probe:1"))?["error"]?["code"], .int(-32601))
        XCTAssertNil(card)
    }

    // MARK: Consent

    func testOnlyThePermanentConnectionWithT3CanHaveTheConsent() throws {
        // One-time, on the card and from the list.
        let once = try client()
        try pair(once, [.shelf, .tasks])
        XCTAssertEqual(lock.withLock { cards.compactMap { $0 } }.last?.offered, [.shelf, .skills], "the card doesn't show it")
        let channel = try XCTUnwrap(access.connections.first { $0.isApproved })
        XCTAssertEqual(channel.grants, [.shelf])
        XCTAssertFalse(channel.admits(.tasks))
        XCTAssertFalse(access.set(.tasks, true, for: channel.id))
        for tool in Self.tasks { XCTAssertEqual(code(once, tool), "permission_required", tool) }
        XCTAssertFalse(once.call("shelf_list").isError)
        XCTAssertFalse(storage.registry.contains("tasks"), "not even as a reminder")

        // Permanent, but not the one for T3.
        for (name, projects) in [("Codex", nil), ("Codex", .all), ("T3 Code", nil)] as [(String, MCPProjects?)] {
            let made = try XCTUnwrap(access.addPermanent(name: name, projects: projects))
            let client = try client(made)
            try pair(client, [.shelf, .tasks])
            let known = try XCTUnwrap(access.connections.first { $0.id == .permanent(made.id) })
            XCTAssertEqual(known.grants, [.shelf], name)
            XCTAssertFalse(known.admits(.tasks), name)
            XCTAssertFalse(access.set(.tasks, true, for: known.id), name)
            for tool in Self.tasks { XCTAssertEqual(code(client, tool), "permission_required", "\(name): \(tool)") }
            access.disconnect(known.id)
        }

        // The right one: on its card, off until chosen.
        let made = try XCTUnwrap(access.addPermanent(name: "T3 Code", projects: .all))
        let right = try client(made)
        let status = right.pairStatus()
        XCTAssertTrue(eventually { self.card?.code == status.code })
        XCTAssertEqual(card?.offered, [.shelf, .skills, .tasks])
        XCTAssertTrue(server.answer(try XCTUnwrap(card).id, approve: true, grants: [.shelf]))
        XCTAssertEqual(code(right, "task_start"), "permission_required")
        XCTAssertTrue(access.set(.tasks, true, for: .permanent(made.id)))
        XCTAssertEqual(code(right, "task_start"), "access_off")
        // Its own: the others neither bring it nor go with it.
        XCTAssertTrue(access.set(.shelf, false, for: .permanent(made.id)))
        XCTAssertEqual(code(right, "task_start"), "access_off")
        XCTAssertTrue(access.set(.shelf, true, for: .permanent(made.id)))
        XCTAssertTrue(access.set(.tasks, false, for: .permanent(made.id)))
        for tool in Self.tasks { XCTAssertEqual(code(right, tool), "permission_required", tool) }
        XCTAssertFalse(right.call("shelf_list").isError)
        access.disconnect(.permanent(made.id))
        for tool in Self.tasks { XCTAssertEqual(code(right, tool), "pairing_required", tool) }
    }

    /// Saved by a version that had no such consent.
    func testAnEarlierConnectionWorksOnAndDoesNotHaveTheConsent() throws {
        let made = try t3([.shelf, .skills])
        XCTAssertTrue(storage.registry.contains(#""grants":["shelf","skills"]"#), storage.registry)
        try launch()
        XCTAssertNil(access.problem)
        let known = try XCTUnwrap(access.connections.first)
        XCTAssertEqual(known.grants, [.shelf, .skills])
        XCTAssertTrue(known.admits(.tasks))
        let client = try client(made)
        XCTAssertFalse(client.call("shelf_list").isError)
        XCTAssertEqual(code(client, "task_start"), "permission_required")
        XCTAssertTrue(access.set(.tasks, true, for: known.id))
        try launch()
        XCTAssertEqual(access.connections.first?.grants, [.shelf, .skills, .tasks], "and it outlives a restart")
        XCTAssertEqual(code(client, "task_start"), "access_off")
    }

    // MARK: Refusals

    func testBadArgumentsAreRefusedAtTheirLimits() throws {
        let client = try client(try t3([.tasks]))
        func start(_ changes: [String: MCPJSON?]) -> [String: MCPJSON] { changes.reduce(into: Self.good) { $0[$1.key] = $1.value } }
        let bad: [(String, [String: MCPJSON])] = [
            ("no app", start(["app": nil])), ("no instruction", start(["instruction": nil])), ("no key", start(["request_key": nil])),
            ("blank app", start(["app": .string(" \n")])), ("blank instruction", start(["instruction": .string("")])),
            ("empty key", start(["request_key": .string("")])),
            ("a number", start(["app": .int(1)])), ("null", start(["instruction": .null])),
            ("one more", start(["session": .string("x")])),
            ("4097 bytes", start(["instruction": .string(String(repeating: "ż", count: 2048) + "a")])),
            ("a key of 129 bytes", start(["request_key": .string(String(repeating: "ż", count: 64) + "a")])),
        ]
        for (name, arguments) in bad { XCTAssertEqual(code(client, "task_start", arguments), "invalid_arguments", name) }
        let atLimit = start(["instruction": .string(String(repeating: "ż", count: 2048)), "request_key": .string(String(repeating: "ż", count: 64))])
        XCTAssertEqual(code(client, "task_start", atLimit), "access_off")
        for tool in Self.tasks.dropFirst() {
            for arguments: [String: MCPJSON] in [[:], ["task_id": .int(1)], ["task_id": .string("")], Self.someID.merging(["x": .bool(true)]) { $1 }] {
                XCTAssertEqual(code(client, tool, arguments), "invalid_arguments", "\(tool) \(arguments)")
            }
            // No task exists yet, and whose it would be is never told apart from that.
            for id in ["7d5c1d9e-7a5e-4a3e-8f4f-0b0a3b1c2d3e", "nie-uuid"] {
                XCTAssertEqual(code(client, tool, ["task_id": .string(id)]), "task_not_found", tool)
            }
        }
    }

    func testTheFirstUnmetConditionDecides() throws {
        let without = try t3([.shelf])
        let bad: [String: MCPJSON] = ["app": .string("")]
        XCTAssertEqual(code(try client(without, name: "codex-mcp-client"), "task_start", bad), "permission_required")
        let unpaired = try client(name: "codex-mcp-client")
        XCTAssertEqual(code(unpaired, "task_start", bad), "pairing_required")
        XCTAssertTrue(access.set(.tasks, true, for: .permanent(without.id)))
        XCTAssertEqual(code(try client(without, name: "codex-mcp-client"), "task_start", bad), "client_unsupported")
        XCTAssertEqual(code(try client(without), "task_start", bad), "invalid_arguments")
        let keyless = try MCPTestClient(directory, name: "claude-code", version: "2.1.358", capabilities: MCPTestClient.cards,
                                        connection: without.id.uuidString, thread: "watek-1")
        clients.append(keyless)
        for tool in Self.tasks { XCTAssertEqual(code(keyless, tool), "missing_secret", tool) }
    }

    /// Remote access as the test plays it.
    @MainActor
    private final class Gate: MCPTaskGate {
        nonisolated init() {}
        var isOn = true
        var onAccess: (@MainActor () -> Void)?
        var isAccessOn: Bool {
            onAccess?()
            return isOn
        }
        var inTheWay: [MCPTaskObstacle] = []
        /// While it looks for what is in the way.
        var onAsk: (@MainActor () -> Void)?
        var obstacle: MCPTaskObstacle? {
            onAsk?()
            return MCPTaskObstacle.allCases.first(where: inTheWay.contains)
        }
        var started: [String] = []
        var ends: [AgentTaskReason] = []
        var appsRevision = 0
        var looks = 0
        func lookAtApps() { looks += 1 }
        lazy var tasks: MCPTaskRegistry? = MCPTaskRegistry { [weak self] _, copy, _ in
            XCTAssertEqual(copy.path, "/Notes.app")
            self?.started.append(copy.app.id)
        }
    }

    @MainActor
    func testOneTaskAcrossHelpersAndOnlyInItsOwnConversation() async throws {
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let one = try client(made), two = try client(made), other = try client(made, thread: "other")
        gate.inTheWay = [.busy]
        let busy = await start(one)
        XCTAssertEqual(busy.code, "busy")
        gate.inTheWay = []
        async let a = start(one), b = start(two)
        let (first, again) = await (a, b)
        XCTAssertEqual(first, again)
        XCTAssertEqual(first.state, "running")
        XCTAssertEqual(gate.started.count, 1)
        let id = try XCTUnwrap(first.body["task_id"]?.string.flatMap(UUID.init))
        let args = ["task_id": MCPJSON.string(id.uuidString)]
        one.close()
        let back = try client(made)
        for state in ["running", "interrupted"] {
            if state == "interrupted" {
                gate.tasks?.finish(id, reason: .accessEnded)
                gate.isOn = false
            }
            let repeated = await start(back)
            XCTAssertEqual(repeated.state, state)
            XCTAssertEqual(repeated.body["task_id"], first.body["task_id"])
            let conflict = await start(back, ["instruction": .string("other")])
            XCTAssertEqual(conflict.code, "request_conflict")
            for name in ["task_wait", "task_stop", "task_view"] {
                let code = await away { self.code(other, name, args) }
                XCTAssertEqual(code, "task_not_found")
            }
        }
        XCTAssertEqual(gate.started.count, 1)
        gate.isOn = true
        let separate = await start(other)
        XCTAssertNotEqual(separate.body["task_id"], first.body["task_id"])
        XCTAssertEqual(gate.started.count, 2)
        XCTAssertTrue(access.set(.tasks, false, for: .permanent(made.id)))
        gate.isOn = false
        XCTAssertTrue(access.set(.tasks, true, for: .permanent(made.id)))
        let denied = await start(back)
        XCTAssertEqual(denied.code, "access_off")
        let missing = await away { self.code(back, "task_view", args) }
        XCTAssertEqual(missing, "task_not_found")
    }

    // MARK: The agent's side stops it

    /// A gate whose tasks end as the loop ends them, and the reasons in their order.
    @MainActor
    private func stoppable(removing: Bool = false) throws -> (gate: Gate, made: (id: UUID, secret: String)) {
        if removing { access.connections.forEach { access.disconnect($0.id) } }
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        gate.tasks?.onEnd = { [unowned gate] reason in
            gate.ends.append(reason)
            if let id = gate.tasks?.runningID { gate.tasks?.finish(id, reason: reason) }
        }
        return (gate, made)
    }

    private struct Missed: Error {}

    /// What doesn't come within five seconds ends the test.
    @MainActor
    private func soon(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let end = Date(timeIntervalSinceNow: 5)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(2)) }
        guard condition() else {
            XCTFail(what, file: file, line: line)
            throw Missed()
        }
    }

    private func ask(_ client: MCPTestClient, _ tool: String, _ arguments: [String: MCPJSON], file: StaticString = #filePath, line: UInt = #line) async throws -> MCPTestClient.Answer {
        let answer = await away { () -> MCPTestClient.Answer? in
            let id = client.sendCall(tool, arguments)
            return client.message(id: .int(Int64(id)), timeout: 5) == nil ? nil : client.answer(to: id, file: file, line: line)
        }
        guard let answer else {
            XCTFail("no answer to \(tool)", file: file, line: line)
            throw Missed()
        }
        return answer
    }

    private func id(_ answer: MCPTestClient.Answer) -> [String: MCPJSON] { ["task_id": answer.body["task_id"] ?? .null] }

    @MainActor
    func testACancelledWaitStopsTheTask() async throws {
        let (gate, made) = try stoppable(), client = try client(made)
        let task = id(try await ask(client, "task_start", Self.good))
        let wait = client.sendCall("task_wait", task)
        try await soon("waits") { gate.tasks?.waiterCount == 1 }
        // Another request, one that never was and one that is over.
        let view = client.sendCall("task_view", task)
        _ = await away { client.message(id: .int(Int64(view)), timeout: 5) }
        for other in [view, 999] { client.cancel(other) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gate.ends, [])
        client.cancel(wait)
        try await soon("stopped") { !gate.ends.isEmpty }
        XCTAssertEqual(gate.ends, [.stopped])
        XCTAssertNil(client.message(id: .int(Int64(wait)), timeout: 0), "a cancelled request gets no answer")
        // The channel goes on, and what is over stays as it was.
        let later = try await ask(client, "task_wait", task)
        XCTAssertEqual(later.body["reason"], .string("stopped"))
        client.cancel(wait)
        client.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gate.ends, [.stopped], "the first reason counts")
    }

    /// The numbers of calls belong to their channel: the same number of another conversation stops nothing here.
    @MainActor
    func testANumberOfAnotherChannelStopsNothing() async throws {
        let (gate, made) = try stoppable(), mine = try client(made), other = try client(made, thread: "other")
        let task = id(try await ask(mine, "task_start", Self.good))
        let waits = [mine, other].map { $0.sendCall("task_wait", task) }
        try await soon("waits") { gate.tasks?.waiterCount == 1 }
        XCTAssertEqual(waits[0], waits[1] + 1)
        other.cancel(waits[1])
        for number in 1...5 { other.cancel(number) }
        other.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gate.ends, [])
        XCTAssertNotNil(gate.tasks?.runningID)
    }

    func testTheChannelThatAskedEndsTheTaskDuringAWait() async throws { try await closeTheChannel(waits: true) }
    func testTheChannelThatAskedEndsTheTaskBetweenWaits() async throws { try await closeTheChannel(waits: false) }

    @MainActor
    private func closeTheChannel(waits: Bool) async throws {
        let (gate, made) = try stoppable(), mine = try client(made), second = try client(made)
        let first = try await ask(mine, "task_start", Self.good), task = id(first)
        // A later channel of the same conversation reads it, but isn't the one that asked.
        let known = try await ask(second, "task_start", Self.good)
        XCTAssertEqual(known, first)
        second.close()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gate.ends, [])
        if waits {
            _ = mine.sendCall("task_wait", task)
            try await soon("waits") { gate.tasks?.waiterCount == 1 }
            mine.kill()
        } else {
            mine.close()
        }
        try await soon("closed") { !gate.ends.isEmpty }
        XCTAssertEqual(gate.ends, [.channelClosed])
        let back = try client(made)
        let read = try await ask(back, "task_wait", task)
        XCTAssertEqual(read.state, "interrupted")
        XCTAssertEqual(read.body["reason"], .string("channel_closed"))
        back.close()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(gate.ends, [.channelClosed])
    }

    /// The disk hangs while the time of the last use is saved. The end of the task doesn't wait for it, and neither does anybody else.
    @MainActor
    func testADiskThatHangsDoesNotHoldUpAClosedChannel() async throws {
        let (gate, made) = try stoppable(), mine = try client(made), second = try client(made)
        let task = id(try await ask(mine, "task_start", Self.good))
        let disk = DispatchSemaphore(value: 0)
        storage.onUse = { _ = disk.wait(timeout: .now() + 3) }
        defer { for _ in 0..<5 { disk.signal() } }
        let start = ContinuousClock.now
        mine.kill()
        try await soon("closed") { !gate.ends.isEmpty }
        let read = try await ask(second, "task_wait", task)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertEqual(gate.ends, [.channelClosed])
        XCTAssertEqual(read.body["reason"], .string("channel_closed"))
        XCTAssertNil(storage[.lastUsed], "still being written")
        disk.signal()
        try await soon("saved") { storage[.lastUsed] != nil }
    }

    /// The order in which they were sent decides, without waiting for the answer in between.
    @MainActor
    func testAStopRightBeforeTheEndOfTheChannelIsTheReason() async throws {
        for round in 0..<5 {
            let (gate, made) = try stoppable(removing: round > 0), mine = try client(made)
            let task = id(try await ask(mine, "task_start", Self.good))
            _ = mine.sendCall("task_stop", task)
            mine.close()
            try await soon("ended") { !gate.ends.isEmpty }
            XCTAssertEqual(gate.ends, [.stopped], "\(round)")
        }
        let (gate, made) = try stoppable(removing: true), mine = try client(made), second = try client(made)
        let task = id(try await ask(mine, "task_start", Self.good))
        mine.kill()
        try await soon("closed") { !gate.ends.isEmpty }
        let late = try await ask(second, "task_stop", task)
        XCTAssertEqual(late.body["reason"], .string("channel_closed"))
        XCTAssertEqual(gate.ends, [.channelClosed])
    }

    /// The channel closes while the start is decided: before the task is there, nothing starts, and right after it, it ends.
    @MainActor
    func testAChannelClosedDuringTheStartLeavesNoTaskAlone() async throws {
        let (gate, made) = try stoppable()
        for isLate in [false, true] {
            let mine = try client(made)
            var asked = 0
            gate.onAsk = {
                asked += 1
                // The main thread stands here until the server has seen the end of the channel.
                if isLate { DispatchQueue.main.async { mine.kill() } } else { mine.kill(); usleep(200_000) }
            }
            _ = mine.sendCall("task_start", Self.good.merging(["request_key": .string("late \(isLate)")]) { $1 })
            try await soon("asked") { asked > 0 }
            gate.onAsk = nil
            if isLate { try await soon("closed") { gate.ends == [.channelClosed] } }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(gate.tasks?.runningID, "late: \(isLate)")
            XCTAssertEqual(gate.started.count, isLate ? 1 : 0)
        }
    }

    /// A helper from before the update and a newer app, and the other way round: today's refusal, never silence.
    @MainActor
    func testAnOlderHelperIsRefused() throws {
        _ = try t3([.tasks])
        let socket = try XCTUnwrap(MCPSocket.connect(in: directory))
        defer { Darwin.close(socket) }
        MCPSocket.setTimeout(5, SO_RCVTIMEO, on: socket)
        XCTAssertTrue(MCPSocket.send(MCPJSON.line(MCPFrame(kind: .hello, version: 10)), to: socket))
        guard case .data(let data) = MCPSocket.receive(from: socket) else { return XCTFail("silence") }
        let frame = try JSONDecoder().decode(MCPFrame.self, from: data)
        XCTAssertEqual(frame.kind, .refused)
        XCTAssertEqual(frame.code, "version_mismatch")
        XCTAssertEqual(frame.version, 11)
    }

    /// The client waits away from the main thread, where the tool decides.
    private func away<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: body()) } }
    }

    private func start(_ client: MCPTestClient, _ changes: [String: MCPJSON] = [:]) async -> MCPTestClient.Answer {
        await away { client.call("task_start", Self.good.merging(changes) { $1 }) }
    }

    /// Off, it comes before the app, whatever the app is.
    @MainActor
    func testAnAppThatIsNotAllowedIsRefusedOnlyOnceRemoteAccessIsOn() async throws {
        let made = try t3([.tasks]), mac = ControlledApps(), gate = Gate()
        let apps = mac.list(), reader = AllowedAppsReader(apps)
        for app in [ControlledApps.notes, ControlledApps.mail] { XCTAssertEqual(apps.add(app), .added) }
        XCTAssertTrue(apps.setChecked(true, for: "com.apple.Notes", at: "/Notes.app"))
        func code(_ client: MCPTestClient, _ app: String) async -> String? { await start(client, ["app": .string(app)]).code }

        let withoutStart = Gate()
        withoutStart.tasks = nil
        // Nothing to ask, nothing to start with, and off.
        for (name, tools) in [
            ("no gate", MCPTaskTools.make(apps: reader)),
            ("no start", MCPTaskTools.make(apps: reader, gate: { withoutStart })),
            ("off", MCPTaskTools.make(apps: reader, gate: { gate })),
        ] {
            gate.isOn = name != "off"
            try launch(tools: tools)
            for app in ["Notatki"] + (name == "no start" ? [] : ["Poczta", "Safari", "Nie ma takiej"]) {
                let code = await code(try client(made), app)
                XCTAssertEqual(code, "access_off", "\(name): \(app)")
            }
        }
        XCTAssertEqual(gate.started, [])

        gate.isOn = true
        let client = try client(made)
        for name in ["Notes", "notatki", "com.apple.Notes"] {
            let answer = await start(client, ["app": .string(name), "request_key": .string(name)])
            if let id = gate.tasks?.runningID { gate.tasks?.finish(id, reason: .appFailed) }
            XCTAssertFalse(answer.isError, name)
        }
        XCTAssertEqual(gate.started, Array(repeating: "com.apple.Notes", count: 3))
        // Not checked, closed, unknown and nearly right: the same answer, so nothing else about the Mac is told.
        var answers: [MCPTestClient.Answer] = []
        for app in ["Poczta", "com.apple.mail", "Safari", "com.apple.finder", "Nie ma takiej", "Note"] { answers.append(await start(client, ["app": .string(app)])) }
        for answer in answers {
            XCTAssertTrue(answer.isError)
            XCTAssertEqual(answer.code, "app_not_allowed")
            XCTAssertEqual(answer, answers[0])
            guard case .object(let body) = answer.body else { return XCTFail() }
            XCTAssertEqual(body.keys.sorted(), ["apps", "code", "message"])
            XCTAssertEqual(body["apps"], .array([.object(["name": .string("Notatki"), "id": .string("com.apple.Notes")])]))
        }
        // Bad arguments come first, and the other tools don't ask about apps.
        let blank = await code(client, " ")
        XCTAssertEqual(blank, "invalid_arguments")
        let missing = await away { self.code(client, "task_view") }
        XCTAssertEqual(missing, "task_not_found")
        // The list is asked anew every time.
        XCTAssertTrue(apps.remove("com.apple.Notes"))
        let empty = await start(client)
        XCTAssertEqual(empty.code, "app_not_allowed")
        XCTAssertEqual(empty.body["apps"], .array([]))
        XCTAssertEqual(gate.started.count, 3)
    }

    private func notes() -> (mac: ControlledApps, list: AllowedApps) {
        let mac = ControlledApps(), list = mac.list(needsCheck: false)
        XCTAssertEqual(list.add(ControlledApps.notes), .added)
        return (mac, list)
    }

    /// Everything is wrong at once, and gets right from the first condition of section 2 to the last. Condition 4, a known key, comes
    /// with the tasks themselves.
    @MainActor
    func testTheRefusalsComeInTheOrderOfTheContract() async throws {
        let made = try t3([.shelf]), gate = Gate(), (_, list) = notes()
        gate.isOn = false
        gate.inTheWay = MCPTaskObstacle.allCases
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let known = MCPConnection.ID.permanent(made.id)
        let codex = try client(made, name: "codex-mcp-client"), claude = try client(made)
        let bad: [String: MCPJSON] = ["app": .string("Safari"), "instruction": .string("")], other: [String: MCPJSON] = ["app": .string("Safari")]
        let steps: [(String, MCPTestClient, [String: MCPJSON], () -> Void)] = [
            ("permission_required", codex, bad, {}), ("client_unsupported", codex, bad, { XCTAssertTrue(self.access.set(.tasks, true, for: known)) }),
            ("invalid_arguments", claude, bad, {}), ("access_off", claude, other, {}), ("app_not_allowed", claude, other, { gate.isOn = true }),
            ("mac_locked", claude, [:], {}), ("not_ready", claude, [:], { gate.inTheWay.removeFirst() }),
            ("not_ready", claude, [:], { gate.inTheWay.removeFirst() }), ("busy", claude, [:], { gate.inTheWay.removeFirst() }),
        ]
        for (number, (code, client, changes, fix)) in steps.enumerated() {
            fix()
            let answer = await start(client, changes)
            XCTAssertEqual(answer.code, code, "\(number)")
            XCTAssertTrue(answer.isError, "T3 opens no card: \(code)")
            XCTAssertEqual(gate.started, [], code)
        }
        gate.inTheWay = []
        let started = await start(claude)
        XCTAssertFalse(started.isError, "the key of all those refusals is still new")
        XCTAssertEqual(gate.started, ["com.apple.Notes"])
    }

    @MainActor
    func testARefusalSaysWhatIsMissingAndNothingElse() async throws {
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let client = try client(made)
        var texts: Set<String> = []
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            for (obstacle, code, missing) in [(.macLocked, "mac_locked", nil), (.modelNotReady, "not_ready", "model"),
                                              (.planLimit, "not_ready", "plan_limit"), (.busy, "busy", nil)] as [(MCPTaskObstacle, String, String?)] {
                gate.inTheWay = [obstacle]
                let answer = await start(client)
                guard case .object(let body) = answer.body else { return XCTFail() }
                XCTAssertEqual(body.keys.sorted(), ["code", "message"] + (missing == nil ? [] : ["missing"]), code)
                XCTAssertEqual(body["code"], .string(code))
                XCTAssertEqual(body["missing"], missing.map(MCPJSON.string))
                let text = try XCTUnwrap(body["message"]?.string)
                XCTAssertTrue(text.contains(language == .polish ? "Niczego nie uruchomiono" : "Nothing was started"), text)
                texts.insert(text)
            }
        }
        L10n.setSelection(.system)
        XCTAssertEqual(texts.count, 8)
    }

    /// After `busy` the same key works, unlike for skills, whose refusal stays under its key.
    @MainActor
    func testBusyDoesNotAskForAnotherKey() async throws {
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let client = try client(made)
        gate.inTheWay = [.busy]
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            let text = await start(client).body["message"]?.string ?? ""
            XCTAssertFalse(text.contains("nowym request_key") || text.contains("new request_key"), text)
            XCTAssertTrue(text.contains("request_key"), "it says that the same one works: \(text)")
        }
        L10n.setSelection(.system)
        XCTAssertTrue(MCPErrorCode.busy.text(in: .english).contains("new request_key"), "skills as before")
        gate.inTheWay = []
        let again = await start(client)
        XCTAssertFalse(again.isError)
        XCTAssertEqual(gate.started.count, 1)
    }

    /// What was true at the first question may not be at the last one.
    @MainActor
    func testWhatEndsWhileTheConditionsAreCheckedStartsNothing() async throws {
        let made = try t3([.tasks]), gate = Gate(), (mac, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let client = try client(made)
        // The time runs out while the apps are read from the disk.
        mac.onRead = { _ in Self.onMain { gate.isOn = false } }
        let over = await start(client)
        XCTAssertEqual(over.code, "access_off")
        mac.onRead = nil
        gate.isOn = true
        gate.onAsk = { gate.isOn = false }
        let later = await start(client)
        XCTAssertEqual(later.code, "access_off")
        // The user takes the consent back.
        gate.isOn = true
        gate.onAsk = { XCTAssertTrue(self.access.set(.tasks, false, for: .permanent(made.id))) }
        let withdrawn = await start(client)
        XCTAssertEqual(withdrawn.code, "permission_required")
        XCTAssertEqual(gate.started, [])
    }

    /// From where the apps are read. Nothing happens when that is the main thread itself: it can't do two things at once.
    private static func onMain(_ body: @escaping @MainActor () -> Void) {
        guard !Thread.isMainThread else { return }
        DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }

    @MainActor
    func testTheAppsAreReadAwayFromTheMainThread() async throws {
        let made = try t3([.tasks]), gate = Gate(), (mac, list) = notes(), onMain = OSAllocatedUnfairLock(initialState: false)
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        mac.onRead = { _ in if Thread.isMainThread { onMain.withLock { $0 = true } } }
        let answer = await start(try client(made))
        XCTAssertFalse(answer.isError)
        XCTAssertFalse(onMain.withLock { $0 })
    }

    @MainActor
    func testTheSelectedAppMovesWhileTheNextBundleIsRead() async throws {
        let made = try t3([.tasks]), gate = Gate(), mac = ControlledApps(), list = mac.list()
        let notes = ControlledApps.notes, mail = ControlledApps.mail
        for app in [notes, mail] {
            XCTAssertEqual(list.add(app), .added)
            XCTAssertTrue(list.setChecked(true, for: app.id, at: "/\(app.fileName).app"))
        }
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        mac.onRead = { [weak mac] id in
            XCTAssertFalse(Thread.isMainThread)
            if id == mail.id { mac?.install(InstalledApp(id: notes.id, name: notes.name, fileName: "Moved")) }
        }
        let answer = await start(try client(made))
        XCTAssertEqual(answer.code, "app_not_allowed")
        XCTAssertEqual(answer.body["apps"], .array([.object(["name": .string(mail.name), "id": .string(mail.id)])]))
        XCTAssertTrue(gate.started.isEmpty)
    }

    /// The user takes the app off the list while it is being read. What was read before that doesn't count.
    @MainActor
    func testAChangeOfTheListDuringTheReadingCounts() async throws {
        let made = try t3([.tasks]), gate = Gate(), (mac, list) = notes(), isFirst = OSAllocatedUnfairLock(initialState: true)
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let client = try client(made)
        // After the matching itself: only the revision tells.
        gate.onAccess = {
            guard gate.appsRevision == 0, isFirst.withLock({ let first = $0; $0 = false; return !first }) else { return }
            list.remove("com.apple.Notes")
            gate.appsRevision += 1
        }
        _ = mac
        let answer = await start(client)
        XCTAssertEqual(answer.code, "app_not_allowed")
        XCTAssertEqual(gate.started, [])
        XCTAssertEqual(gate.looks, 1, "remote access learns that an app is gone")
    }

    @MainActor
    func testStartDuringPeriodicRead() async throws {
        let made = try t3([.tasks]), gate = Gate(), (mac, list) = notes()
        let reader = AllowedAppsReader(list)
        try launch(tools: MCPTaskTools.make(apps: reader, gate: { gate }))
        let client = try client(made)
        for locked in [false, true] {
            gate.inTheWay = locked ? [.macLocked] : []
            let reading = expectation(description: "periodic read")
            mac.onRead = { _ in
                reading.fulfill()
                Thread.sleep(forTimeInterval: 0.05)
            }
            let check = Task { await reader.read { $0.apps } }
            await fulfillment(of: [reading], timeout: 1)
            mac.onRead = nil
            let answer = await start(client, ["request_key": .string(String(locked))])
            XCTAssertEqual(answer.code, locked ? "mac_locked" : nil)
            _ = await check.value
        }
        XCTAssertEqual(gate.started.count, 1)
    }

    /// A disk that doesn't answer: the agent hears soon that it may ask again, and nothing piles up.
    @MainActor
    func testADiskThatIsSilentRefusesInTimeAndTheKeyStaysNew() async throws {
        let made = try t3([.tasks]), gate = Gate(), (mac, list) = notes(), disk = DispatchSemaphore(value: 0)
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list, limit: 0.1), gate: { gate }))
        let client = try client(made)
        mac.onRead = { _ in _ = disk.wait(timeout: .now() + 3) }
        for _ in 0..<2 {
            let begun = Date(), answer = await start(client)
            XCTAssertEqual(answer.code, "busy")
            XCTAssertLessThan(Date().timeIntervalSince(begun), 1.5)
        }
        // Turned off meanwhile: that comes first.
        gate.isOn = false
        let off = await start(client)
        XCTAssertEqual(off.code, "access_off")
        gate.isOn = true
        mac.onRead = nil
        for _ in 0..<4 { disk.signal() }
        try await Task.sleep(for: .milliseconds(50))
        let again = await start(client)
        XCTAssertFalse(again.isError)
        XCTAssertEqual(gate.started.count, 1)
    }

    /// The app's own server, with the gate it gets once remote access exists.
    @MainActor
    func testTheServerAsksTheGateItWasGiven() async throws {
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        server.stop()
        server = MCPServer(directory: directory, access: access, trust: MCPPeerTrust(requirement: nil), shelf: shelf, skills: ControlledSkillStore(), apps: list) { _ in }
        try server.start()
        let client = try client(made)
        let before = await start(client)
        XCTAssertEqual(before.code, "access_off")
        gate.tasks = nil
        server.setTaskGate(gate)
        gate.inTheWay = [.macLocked]
        let locked = await start(client)
        XCTAssertEqual(locked.code, "mac_locked")
        gate.inTheWay = []
        let after = await start(client)
        XCTAssertEqual(after.code, "access_off", "nothing starts tasks yet")
    }

    /// An error of a tool would reach the card as one text without the code, and an error of the start keeps the card closed.
    func testTheCardGetsEveryCodeAsPlainDataAndNoRefusalRepeatsTheRequest() throws {
        let made = try t3([.tasks])
        let secret = "PRYWATNE"
        func check(_ client: MCPTestClient, _ expected: [String: String], _ arguments: [String: MCPJSON]? = nil, line: UInt = #line) {
            for tool in Self.tasks {
                var arguments = arguments ?? self.arguments(tool)
                if tool != "task_start" { arguments["task_id"] = arguments["task_id"] ?? .string(secret) }
                let message = client.message(id: .int(Int64(client.sendCall(tool, arguments)))) ?? .null
                XCTAssertFalse(String(decoding: MCPJSON.line(message), as: UTF8.self).contains(secret), "\(tool): \(message)", line: line)
                let result = message["result"], code = MCPJSON.string(expected[tool] ?? expected["*"] ?? "")
                if tool == "task_view" {
                    XCTAssertEqual(result, .object(["structuredContent": .object(["error": code]),
                                                    "content": .array([.object(["type": .string("text"), "text": .string("Dane dla karty")])])]), line: line)
                } else {
                    XCTAssertEqual(result?["isError"], .bool(true), tool, line: line)
                    XCTAssertEqual(result?["structuredContent"]?["code"], code, tool, line: line)
                    guard case .object(let body)? = result?["structuredContent"] else { return XCTFail(tool, line: line) }
                    XCTAssertEqual(body.keys.sorted(), ["code", "message"], tool, line: line)
                }
            }
        }
        check(try client(made), ["task_start": "access_off", "*": "task_not_found"])
        check(try client(made), ["*": "invalid_arguments"], ["x": .string(secret)])
        check(try client(made, name: "codex-mcp-client"), ["*": "client_unsupported"])
        check(try client(), ["*": "pairing_required"])
        XCTAssertTrue(access.set(.tasks, false, for: .permanent(made.id)))
        check(try client(made), ["*": "permission_required"])
        server.stop()
        check(try client(made), ["*": "app_not_running"])
        let newer = try MCPTestApp(directory, version: MCPBridge.version + 1)
        check(try client(made), ["*": "version_mismatch"])
        newer.server.stop()
    }

    /// The words of a task are in one place of one answer: `structuredContent` of `task_view`.
    @MainActor
    func testTheCardsDataHaveNoCopyAndReachNobodyElse() async throws {
        let made = try t3([.tasks]), gate = Gate(), (_, list) = notes()
        try launch(tools: MCPTaskTools.make(apps: AllowedAppsReader(list), gate: { gate }))
        let client = try client(made), started = await start(client)
        let id = try XCTUnwrap(started.body["task_id"]?.string.flatMap(UUID.init)), args = ["task_id": MCPJSON.string(id.uuidString.lowercased())]
        var task = AgentTask(app: TaskApp(bundleID: "com.apple.Notes", name: "Notatki", otherNames: ["Notes"]))
        task.willDo(.key([KeyCombo(modifiers: [.command], key: "k")]), on: nil)
        task.didDo(ActionStepRecord(kind: .key, outcome: .succeeded))
        gate.tasks?.live = { task }
        // As large as one may be. Something from its middle must be nowhere else.
        let jpeg = Data((0..<120_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 7) }), encoded = jpeg.base64EncodedString()
        let middle = String(encoded.dropFirst(encoded.count / 2).prefix(60))
        gate.tasks?.picture = { asked in
            XCTAssertEqual(asked, id)
            return .frame(jpeg, age: 320)
        }
        func raw(_ tool: String) async -> MCPJSON { await away { client.message(id: .int(Int64(client.sendCall(tool, args)))) ?? .null } }
        for isRunning in [true, false] {
            if !isRunning {
                task.hear("PRYWATNA ODPOWIEDŹ")
                task.end(.done, changed: .unknown)
                gate.tasks?.finish(id, result: task)
            }
            let result = await raw("task_view")["result"]
            guard case .object(let fields)? = result else { return XCTFail() }
            XCTAssertEqual(fields.keys.sorted(), ["content", "structuredContent"], "no isError")
            XCTAssertEqual(fields["content"], .array([.object(["type": .string("text"), "text": .string("Dane dla karty")])]))
            XCTAssertEqual(fields["structuredContent"]?["state"], .string(isRunning ? "running" : "done"))
            XCTAssertEqual(fields["structuredContent"]?["answer"], isRunning ? .null : .string("PRYWATNA ODPOWIEDŹ"))
            XCTAssertEqual(fields["structuredContent"]?["frame"], isRunning ? .object(["jpeg": .string(encoded), "age_ms": .int(320)]) : .null)
            XCTAssertEqual(fields["structuredContent"]?["frame_note"], isRunning ? .null : .string("off"))
            XCTAssertEqual(String(decoding: MCPJSON.line(result ?? .null), as: UTF8.self).components(separatedBy: middle).count, isRunning ? 2 : 1, "once")
            guard case .array(let steps)? = fields["structuredContent"]?["steps"] else { return XCTFail() }
            XCTAssertEqual(steps.count, 1)
            var others = [await raw("task_stop"), await away { client.request("resources/list") }, await away { client.request("resources/read", ["uri": .string("ui://hyperglide/zadanie.html")]) }]
            if !isRunning { others += [await raw("task_wait"), await away { client.message(id: .int(Int64(client.sendCall("task_start", Self.good)))) ?? .null }] }
            for other in others {
                let text = String(decoding: MCPJSON.line(other), as: UTF8.self)
                for word in ["PRYWATN", "⌘K", middle] { XCTAssertFalse(text.contains(word), word) }
            }
        }
    }

    // MARK: The card's document

    func testTheDocumentIsListedAndReadAndHoldsNoData() throws {
        let client = try client()
        let capabilities = client.greeting?["result"]?["capabilities"]
        XCTAssertEqual(capabilities?["tools"], .object([:]))
        XCTAssertEqual(capabilities?["resources"], .object([:]))
        guard case .array(let listed)? = client.request("resources/list")["result"]?["resources"] else { return XCTFail("no list") }
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed.first?["uri"], .string("ui://hyperglide/zadanie.html"))
        XCTAssertEqual(listed.first?["mimeType"], .string("text/html;profile=mcp-app"))
        guard case .array(let contents)? = client.request("resources/read", ["uri": .string("ui://hyperglide/zadanie.html")])["result"]?["contents"] else { return XCTFail("no document") }
        XCTAssertEqual(contents.count, 1)
        XCTAssertEqual(contents.first?["uri"], .string("ui://hyperglide/zadanie.html"))
        XCTAssertEqual(contents.first?["mimeType"], .string("text/html;profile=mcp-app"))
        let page = try XCTUnwrap(contents.first?["text"]?.string)
        XCTAssertEqual(page, MCPTaskTools.document, "whole, through a real helper")
        XCTAssertTrue(page.hasPrefix("<!doctype html>\n") && page.hasSuffix("</html>"), "T3 puts its own script after the first line")
        XCTAssertEqual(client.request("resources/read", ["uri": .string("ui://hyperglide/inne.html")])["error"]?["code"], .int(-32002))
        XCTAssertEqual(client.request("resources/read")["error"]?["code"], .int(-32002))
        XCTAssertNil(card, "the app isn't even asked")
    }
}
