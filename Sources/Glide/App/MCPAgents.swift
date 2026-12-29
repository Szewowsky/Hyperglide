import AppKit
import Security
import GlideCore

/// Everything about connected agents in one place: the server, the card with the code, T3 Code and the pane in Settings.
@MainActor
final class MCPAgents {
    let connections: MCPConnections
    let card: MCPPairingWindowController
    let t3: T3Connection

    init(connections: MCPConnections, card: MCPPairingWindowController, t3: T3Connection) {
        self.connections = connections
        self.card = card
        self.t3 = t3
    }

    /// nil when this copy can't connect anyone: the package has no helper at a lasting place,
    /// or the app isn't signed by its publisher, so the helper couldn't be recognized.
    static func live(bundle: URL = Bundle.main.bundleURL, folder: URL?,
                     settings: AppSettings, shelf: @autoclosure () -> MCPShelfStore, skills: @autoclosure () -> MCPSkillStore,
                     starter: @autoclosure () -> MCPSkillStarter? = nil,
                     trust: () -> MCPPeerTrust? = { .samePublisher(identifier: MCPBridge.helperIdentifier) }) -> MCPAgents? {
        guard let folder, let helper = helper(in: bundle), let trust = trust() else { return nil }
        let access = MCPAccess(storage: MCPAccessStore(folder: folder, settings: settings), supportedProjects: [.all])
        let shelf = shelf(), skills = skills(), starter = starter()
        let apps = AllowedApps(storage: .file(in: folder, defaults: .live), needsCheck: PermissionOSVersion.current.hasPerAppAccessibilityScope, installed: InstalledApps.installed)
        let connections = MCPConnections(access: access, taskApps: TaskApps(list: apps)) {
            MCPServer(access: access, trust: trust, shelf: shelf, skills: skills, starter: starter, apps: apps, onCard: $0)
        }
        let clipboard = SecretClipboard(board: NSPasteboard.general)
        let t3 = T3Connection(connections: connections, clipboard: clipboard, helper: helper)
        return MCPAgents(connections: connections, card: MCPPairingWindowController(connections: connections), t3: t3)
    }

    /// A client keeps this path for good, so not one from a disk image or a folder macOS runs a fresh download from.
    static func helper(in bundle: URL) -> URL? {
        let helper = bundle.appending(path: "Contents/Helpers/hyperglide-mcp")
        guard !bundle.path.contains("/AppTranslocation/"), !bundle.path.hasPrefix("/Volumes/"),
              FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        return helper
    }

    /// Before handing over a key, check the file T3 will launch. The socket checks both running peers separately.
    static func signedHelper(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard let team = PackageSigner.running()?.teamID,
              let helper = PackageSigner.developerID(bundleID: MCPBridge.helperIdentifier, teamID: team),
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(helper.requirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    func start() { connections.start() }

    /// Also takes a secret that still waits on the clipboard: nobody would after the app ends.
    func stop() {
        t3.restart()
        connections.stop()
    }
}
