import Darwin
import Foundation
import GlideCore

// hyperglide-mcp [--connection <public name>]
//
// Started by an MCP client, which talks to it over stdin and stdout. See MCPHelper. A permanent connection has its secret
// in HYPERGLIDE_MCP_SECRET, set by the client from its own private storage: arguments can be seen by other programs.

signal(SIGPIPE, SIG_IGN)

let arguments = CommandLine.arguments
guard arguments.count == 1 || (arguments.count == 3 && arguments[1] == "--connection" && !arguments[2].isEmpty) else {
    let message = L10n.currentLanguage == .polish
        ? "Uruchom pomocnika bez argumentów albo podaj --connection i identyfikator połączenia."
        : "Run the helper without arguments or supply --connection followed by the connection ID."
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
let connection = arguments.count == 3 ? arguments[2] : nil

var directory = MCPBridge.directory
var trust = MCPPeerTrust.samePublisher(identifier: MCPBridge.appIdentifier)
#if DEBUG
// Tests run their own server in their own folder. A release build has no such way around the signature.
let environment = ProcessInfo.processInfo.environment
if let test = environment["HYPERGLIDE_MCP_TEST_DIRECTORY"] {
    directory = URL(fileURLWithPath: test, isDirectory: true)
    trust = .controlled(requirement: environment["HYPERGLIDE_MCP_TEST_REQUIREMENT"])
}
#endif

let secret = ProcessInfo.processInfo.environment[MCPBridge.secretVariable].flatMap { $0.isEmpty ? nil : $0 }
MCPHelper(directory: directory, trust: trust, connection: connection, secret: secret,
          conversation: ProcessInfo.processInfo.environment[MCPBridge.conversationVariable]).run()
exit(0)
