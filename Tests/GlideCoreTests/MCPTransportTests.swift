import Security
import XCTest
@testable import GlideCore

/// The socket, who may be on its other end, and what the pure rules say about names and requests.
final class MCPTransportTests: MCPTestCase {
    private var socketFile: URL { directory.appending(path: MCPSocket.name) }

    func testOnlyThisUserCanReachTheSocket() throws {
        // A folder left open to others is closed first.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        chmod(directory.path, 0o755)
        let app = try MCPTestApp(directory)
        XCTAssertEqual(mode(directory), 0o700)
        XCTAssertEqual(mode(socketFile), 0o600)
        XCTAssertEqual(mode(directory.appending(path: MCPSocket.lockName)), 0o600)

        // The helper doesn't use a socket or folder others could have prepared.
        for (url, open, closed) in [(socketFile, mode_t(0o666), mode_t(0o600)), (directory, 0o755, 0o700)] {
            chmod(url.path, open)
            let client = try MCPTestClient(directory)
            XCTAssertEqual(client.pairStatus().code, "app_untrusted")
            client.close()
            chmod(url.path, closed)
        }
        XCTAssertTrue(app.shown.isEmpty)
        app.server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketFile.path))
    }

    func testRefusesALinkAndAnyFileThatIsNotItsOwnSocket() throws {
        let elsewhere = root.appending(path: "x", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        XCTAssertEqual(symlink(elsewhere.path, directory.path), 0)
        XCTAssertThrowsError(try MCPTestApp(directory)) { XCTAssertEqual($0 as? MCPSocketError, .unsafe("m")) }
        unlink(directory.path)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("note".utf8).write(to: socketFile)
        XCTAssertThrowsError(try MCPTestApp(directory)) { XCTAssertEqual($0 as? MCPSocketError, .unsafe("app.sock")) }
        XCTAssertEqual(try Data(contentsOf: socketFile), Data("note".utf8))

        let long = root.appending(path: String(repeating: "d", count: 100), directoryHint: .isDirectory)
        XCTAssertThrowsError(try MCPTestApp(long)) { XCTAssertEqual($0 as? MCPSocketError, .pathTooLong) }
    }

    func testShutdownLeavesARegularFileAtTheSocketPathAlone() throws {
        let app = try MCPTestApp(directory)
        try FileManager.default.moveItem(at: socketFile, to: root.appending(path: "old.sock"))
        try Data("note".utf8).write(to: socketFile)
        app.server.stop()
        XCTAssertEqual(try Data(contentsOf: socketFile), Data("note".utf8))
    }

    func testSecondAppDoesNotTakeOverAndALeftoverSocketIsReplaced() throws {
        let app = try MCPTestApp(directory)
        XCTAssertThrowsError(try MCPTestApp(directory)) { XCTAssertEqual($0 as? MCPSocketError, .alreadyRunning) }
        let client = try MCPTestClient(directory)
        XCTAssertEqual(client.pairStatus().state, "waiting")
        client.close()
        app.server.stop()

        // As after a crash: a socket file nobody listens on.
        close(try MCPSocket.listen(in: directory))
        let late = try MCPTestClient(directory)
        XCTAssertEqual(late.pairStatus().code, "app_not_running")
        let next = try MCPTestApp(directory)
        XCTAssertEqual(late.pairStatus().state, "waiting")
        late.close()
        next.server.stop()
    }

    func testNeitherSideOpensANetworkPort() throws {
        func network(_ process: Int32) throws -> String {
            let lsof = Process(), output = Pipe()
            lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            lsof.arguments = ["-nP", "-a", "-p", String(process), "-i"]
            lsof.standardOutput = output
            lsof.standardError = FileHandle.nullDevice
            try lsof.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            lsof.waitUntilExit()
            return text
        }
        let before = try network(getpid())
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        XCTAssertEqual(app.answer(client, approve: true).state, "paired")
        XCTAssertEqual(try network(client.process.processIdentifier), "")
        XCTAssertEqual(try network(getpid()), before)
        client.close()
    }

    // MARK: Signature

    /// The debug helper is signed ad hoc, so its own hash stands in for the publisher's certificate.
    private func helperHash() throws -> String {
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(MCPTestClient.helper as CFURL, [], &code), errSecSuccess)
        return try requirement(of: XCTUnwrap(code))
    }

    private func requirement(of code: SecStaticCode) throws -> String {
        var info: CFDictionary?
        XCTAssertEqual(SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info), errSecSuccess)
        let hash = try XCTUnwrap((info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
        return "cdhash H\"\(hash.map { String(format: "%02x", $0) }.joined())\""
    }

    private var publisher: String {
        PackageSigner.developerID(bundleID: MCPBridge.helperIdentifier, teamID: "TESTTEAM00")!.requirement
    }

    func testOutdatedHelperGetsUpdateAdviceEvenWhenItsSignatureWasRefused() throws {
        let app = try MCPTestApp(directory, version: MCPBridge.version + 1, trust: MCPPeerTrust(requirement: publisher))
        let client = try MCPTestClient(directory)
        XCTAssertEqual(client.pairStatus().code, "version_mismatch")
        XCTAssertTrue(app.shown.isEmpty)
        client.close()
    }

    func testAppAcceptsOnlyTheHelperWithTheRightSignature() throws {
        var app = try MCPTestApp(directory, trust: MCPPeerTrust(requirement: helperHash()))
        var client = try MCPTestClient(directory)
        let status = client.pairStatus()
        XCTAssertEqual(status.state, "waiting")
        XCTAssertEqual(client.call("test_effect", Self.change(status, key: "1")).code, "pairing_required", "a signature is no consent")

        // Another program of the same user that knows the whole protocol: this test itself.
        let socket = try XCTUnwrap(try MCPSocket.connect(in: directory))
        MCPSocket.setTimeout(5, SO_RCVTIMEO, on: socket)
        _ = MCPSocket.send(MCPJSON.line(MCPFrame(kind: .hello, version: MCPBridge.version)), to: socket)
        guard case .data(let answer) = MCPSocket.receive(from: socket) else { return XCTFail("no answer") }
        XCTAssertEqual(try JSONDecoder().decode(MCPFrame.self, from: answer).code, "helper_untrusted")
        close(socket)
        client.close()
        app.server.stop()

        // The rule of a release: a helper signed ad hoc isn't the publisher's.
        app = try MCPTestApp(directory, trust: MCPPeerTrust(requirement: publisher))
        client = try MCPTestClient(directory)
        XCTAssertEqual(client.pairStatus().code, "helper_untrusted")
        XCTAssertTrue(app.shown.isEmpty)
        client.close()
        app.server.stop()
    }

    func testHelperTalksOnlyToTheAppWithTheRightSignature() throws {
        let app = try MCPTestApp(directory)
        var code: SecCode?
        var own: SecStaticCode?
        XCTAssertEqual(SecCodeCopySelf([], &code), errSecSuccess)
        XCTAssertEqual(SecCodeCopyStaticCode(try XCTUnwrap(code), [], &own), errSecSuccess)
        let right = try MCPTestClient(directory, appRequirement: requirement(of: XCTUnwrap(own)))
        XCTAssertEqual(right.pairStatus().state, "waiting")
        right.close()
        XCTAssertTrue(eventually { app.card == nil })

        let wrong = try MCPTestClient(directory, appRequirement: publisher)
        XCTAssertEqual(wrong.pairStatus().code, "app_untrusted")
        XCTAssertEqual(app.shown.count, 1)
        wrong.close()
        app.server.stop()
        // A build without a publisher trusts nobody instead of everybody.
        XCTAssertNil(MCPPeerTrust.samePublisher(identifier: MCPBridge.appIdentifier))
    }

    /// Every code, from the helper itself, from a refused greeting and from the app: T3 would turn `isError` into one general text,
    /// and a copy in `content` would go to the phone twice.
    func testTheCardGetsEveryCodeInOneShape() throws {
        let card: [String: MCPJSON] = ["task_id": .string(UUID().uuidString)]
        func check(_ code: String, _ client: MCPTestClient, _ arguments: [String: MCPJSON]? = nil, line: UInt = #line) {
            let message = client.message(id: .int(Int64(client.sendCall("task_view", arguments ?? card))))
            XCTAssertEqual(message?["result"], .object(["structuredContent": .object(["error": .string(code)]),
                                                        "content": .array([.object(["type": .string("text"), "text": .string("Dane dla karty")])])]), code, line: line)
        }
        func client() throws -> MCPTestClient {
            try MCPTestClient(directory, name: "claude-code", version: "2.1.358", capabilities: MCPTestClient.cards, thread: "watek-1")
        }
        let first = try client()
        check("app_not_running", first)
        first.close()

        // An app that only answers what the test tells it to.
        try MCPSocket.prepare(directory)
        let listener = try MCPSocket.listen(in: directory)
        defer { close(listener) }
        func serve(_ answer: @escaping @Sendable (Int32) -> Void) {
            Thread.detachNewThread {
                var peer: Int32?
                guard eventually(timeout: 5, { peer = MCPSocket.accept(listener); return peer != nil }), let peer else { return }
                defer { close(peer) }
                _ = Self.line(from: peer) // The greeting.
                answer(peer)
            }
        }
        @Sendable func send(_ frame: MCPFrame, _ peer: Int32) { _ = MCPSocket.send(MCPJSON.line(frame), to: peer) }
        let welcome = MCPFrame(kind: .welcome, version: MCPBridge.version)

        for code in [MCPErrorCode.versionMismatch, .helperUntrusted, .verificationUnavailable, .missingSecret] {
            serve { send(MCPFrame(kind: .refused, version: MCPBridge.version + (code == .versionMismatch ? 1 : 0), code: code.rawValue), $0) }
            let client = try client()
            check(code.rawValue, client)
            client.close()
        }
        serve { _ in }
        let silent = try client()
        check("not_connected", silent)
        // The next call opens a channel of its own, and the app goes away in the middle of it.
        serve { peer in
            send(welcome, peer)
            _ = Self.line(from: peer)
        }
        check("channel_lost", silent)
        silent.close()
        chmod(socketFile.path, 0o666)
        let wary = try client()
        check("app_untrusted", wary)
        chmod(socketFile.path, 0o600)
        wary.close()

        serve { peer in
            send(welcome, peer)
            for code in MCPErrorCode.allCases {
                guard let data = Self.line(from: peer), let call = try? JSONDecoder().decode(MCPFrame.self, from: data) else { return }
                send(MCPFrame(kind: .result, id: call.id, reply: .failure(code)), peer)
            }
            _ = Self.line(from: peer)
        }
        let last = try client()
        for code in MCPErrorCode.allCases { check(code.rawValue, last) }
        check("request_too_large", last, ["task_id": .string(String(repeating: "x", count: MCPBridge.frameLimit))])
        last.close()
        MCPSocket.remove(in: directory)
    }

    /// One frame of a peer that is asked for nothing else meanwhile. nil at the end.
    private static func line(from socket: Int32) -> Data? {
        var data = Data()
        let end = Date(timeIntervalSinceNow: 5)
        while Date() < end {
            switch MCPSocket.receive(from: socket) {
            case .data(let more):
                data += more
                if data.last == UInt8(ascii: "\n") { return data.dropLast() }
            case .nothingYet: usleep(1000)
            case .end: return nil
            }
        }
        return nil
    }

    // MARK: What comes over the socket

    func testNonsenseClosesOnlyItsOwnChannel() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        XCTAssertEqual(app.answer(client, approve: true).state, "paired")
        let hello = MCPJSON.line(MCPFrame(kind: .hello, version: MCPBridge.version))
        let call = MCPJSON.line(MCPFrame(kind: .call, id: 1, tool: "pair_status"))
        for lines in [[Data("nonsense".utf8)], [call], [hello, hello], [hello, Data(repeating: 65, count: MCPBridge.frameLimit + 1)]] {
            let socket = try XCTUnwrap(try MCPSocket.connect(in: directory))
            MCPSocket.setTimeout(10, SO_RCVTIMEO, on: socket)
            MCPSocket.setTimeout(10, SO_SNDTIMEO, on: socket)
            for line in lines where !MCPSocket.send(line, to: socket) { break }
            var closed = false
            while !closed {
                switch MCPSocket.receive(from: socket) {
                case .data: continue
                case .nothingYet: return XCTFail("the channel stayed open")
                case .end: closed = true
                }
            }
            close(socket)
        }
        XCTAssertEqual(client.pairStatus().state, "paired")
        XCTAssertEqual(app.shown.count, 1)

        client.close()
    }

    func testSizeErrorsDoNotInterruptWorkOrRevokePairing() throws {
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        let status = app.answer(client, approve: true)
        let slow = client.sendCall("test_slow", Self.change(status, key: "slow"))
        XCTAssertTrue(eventually { app.done("first step") == 1 })
        let oversized = String(repeating: "a", count: 3 * MCPHelper.messageLimit / 2)
        _ = client.sendCall("test_read", ["x": .string(oversized)])
        XCTAssertEqual(client.message(id: .null)?["error"]?["code"], .int(-32700))
        let large = String(repeating: "a", count: MCPBridge.frameLimit)
        XCTAssertEqual(client.call("test_read", ["x": .string(large)]).code, "request_too_large")
        XCTAssertEqual(app.done("read"), 0)
        XCTAssertEqual(client.call("test_large").code, "result_too_large")
        let escaped = String(repeating: "\u{1B}", count: 64 * 1024)
        XCTAssertFalse(client.call("test_read", ["x": .string(escaped)]).isError)
        XCTAssertEqual(app.done("read"), 1)
        XCTAssertEqual(client.pairStatus().session, status.session)
        XCTAssertEqual(client.pairStatus().state, "paired")
        app.letSlowFinish()
        XCTAssertEqual(client.answer(to: slow).state, "done")
        client.close()
    }

    func testLinesAreCutWhateverTheyArriveIn() throws {
        var buffer = MCPLineBuffer(limit: 4)
        XCTAssertEqual(try buffer.append(Data("ab".utf8)), [])
        XCTAssertEqual(try buffer.append(Data("c\n\nde\nf".utf8)), [Data("abc".utf8), Data("de".utf8)])
        XCTAssertEqual(try buffer.append(Data("\n".utf8)), [Data("f".utf8)])
        XCTAssertThrowsError(try buffer.append(Data("12345".utf8)))
    }

    func testOversizedStdioLineIsSkippedEvenAcrossReads() {
        var buffer = MCPLineBuffer(limit: 4)
        var errors = 0
        let before = buffer.append(Data("ok\n12345".utf8)) { errors += 1 }
        let after = buffer.append(Data("67890\nnext\n".utf8)) { errors += 1 }
        XCTAssertEqual(before + after, [Data("ok".utf8), Data("next".utf8)])
        XCTAssertEqual(errors, 1)
    }

    func testServerUsesTheAppsLanguageForPairingAndErrors() throws {
        let previous = L10n.currentSelection
        defer { L10n.setSelection(previous) }
        let app = try MCPTestApp(directory)
        let client = try MCPTestClient(directory)
        defer { client.close() }
        for language in [InterfaceLanguage.polish, .english] {
            L10n.setSelection(language)
            let status = client.pairStatus()
            XCTAssertEqual(status.state, "waiting")
            XCTAssertTrue(status.body["message"]?.string?.hasPrefix(language == .polish ? "Porównaj" : "Compare") == true)
            XCTAssertEqual(client.call("test_read").body["message"]?.string, MCPErrorCode.pairingRequired.text(in: language.resolved()))
        }
        XCTAssertEqual(app.shown.count, 1)
    }

    // MARK: Rules

    func testNameFromOutsideCannotDisguiseTheCard() {
        XCTAssertEqual(MCPPairing.displayable(" Claude\nCode\u{202E}\u{200B}\u{0} "), "ClaudeCode")
        XCTAssertEqual(MCPPairing.displayable("Zażółć 日本"), "Zażółć 日本")
        XCTAssertEqual(MCPPairing.displayable(String(repeating: "a", count: 500))?.count, 64)
        XCTAssertNil(MCPPairing.displayable("\u{200B}\n"))
        XCTAssertNil(MCPPairing.displayable(nil))
    }

    func testCodesHaveSixDigitsAndRequestsALimit() {
        for _ in 0..<1000 {
            let code = MCPPairing.randomCode()
            XCTAssertTrue(code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }, code)
        }
        var ledger = MCPRequestLedger()
        for index in 0..<MCPRequestLedger.limit {
            guard case .new = ledger.register(key: "\(index)", tool: "t", arguments: .null) else { return XCTFail("\(index)") }
        }
        XCTAssertEqual(ledger.register(key: "next", tool: "t", arguments: .null), .full)
        guard case .known(let first) = ledger.register(key: "0", tool: "t", arguments: .null) else { return XCTFail("not known") }
        XCTAssertEqual(first.state, .running)
        for code in MCPErrorCode.allCases {
            XCTAssertNotEqual(code.text(in: .polish), code.text(in: .english), code.rawValue)
        }
    }
}
