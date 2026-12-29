import Foundation

/// An app on this Mac, as its bundle describes it.
public struct InstalledApp: Equatable, Sendable {
    public let id: String
    /// In the language of the system.
    public let name: String
    /// Of the program, without `.app`.
    public let fileName: String
    /// Schemes of the addresses it says it opens (`CFBundleURLTypes`).
    public let schemes: Set<String>
    /// Its own bundle says that it is a page a browser saved as an app.
    public let isWebApp: Bool

    public init(id: String, name: String, fileName: String, schemes: Set<String> = [], isWebApp: Bool = false) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.schemes = schemes
        self.isWebApp = isWebApp
    }

    var handlesWeb: Bool { schemes.contains { ["http", "https"].contains($0.lowercased()) } }
}

/// Apps tasks from agents never work in, whatever the user chose. The only place that decides it: Settings and `task_start` ask
/// through `AllowedApps`. The user's own tasks don't.
public enum ClosedApps {
    /// Why, as the user is told.
    public enum Reason: String, CaseIterable, Sendable {
        case agent, terminal, editor, browser, webApp, web, system, passwords, automation, remoteScreen
    }

    /// - Parameter installed: the app with this identifier. For a page saved as an app whose bundle doesn't say so: its browser does.
    public static func reason(for app: InstalledApp, installed: (String) -> InstalledApp?) -> Reason? {
        // First: such an identifier begins as the browser's own.
        if app.isWebApp { return .webApp }
        if possibleBrowsers(ofWebApp: app.id).contains(where: { covers(KnownApps.browserBundleIDs, $0) || installed($0)?.handlesWeb == true }) { return .webApp }
        if let group = groups.first(where: { covers($0.ids, app.id) }) { return group.reason }
        // Last: some of the above open web addresses as well.
        return app.handlesWeb ? .web : nil
    }

    /// Everything before an `.app.` (Chromium) or a `.WebApp.` (Safari) in the identifier. A browser's own may have one too.
    private static func possibleBrowsers(ofWebApp id: String) -> [String] {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return parts.indices.dropFirst().dropLast().filter { ["app", "webapp"].contains(parts[$0].lowercased()) }
            .map { parts[..<$0].joined(separator: ".") }
    }

    /// Also what a maker derives from an identifier: `.beta`, `-nightly`, `-setapp`, a shortcut or a page saved as an app. macOS
    /// doesn't tell letters of identifiers apart by case.
    private static func covers(_ ids: Set<String>, _ id: String) -> Bool {
        let id = id.lowercased()
        return ids.contains {
            let known = $0.lowercased()
            return id == known || id.hasPrefix(known + ".") || id.hasPrefix(known + "-")
        }
    }

    /// Identifiers come from this app's code, from `Info.plist` of the real programs or from their makers.
    private static let groups: [(reason: Reason, ids: Set<String>)] = [
        (.agent, [
            MCPBridge.appIdentifier, "com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.openai.codex", "com.raycast.agents",
            "com.stablyai.orca", "app.openbot.desktop",
            // Grok Bot.
            "com.anysphere.sand",
            // Cursor and its Nightly.
            "com.todesktop.230313mzl4w4u92", "co.anysphere.cursor",
            // Windsurf, now called Devin.
            "com.exafunction.windsurf", "com.exafunction.windsurfNext",
            "com.google.antigravity", "dev.kiro.desktop", "ai.opencode.desktop",
        ]),
        (.terminal, KnownApps.terminalBundleIDs.union(["dev.warp.Warp", "dev.warp.WarpOss"])),
        (.editor, ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.apple.dt.Xcode", "dev.zed.Zed", "com.jetbrains"]),
        (.browser, KnownApps.browserBundleIDs),
        (.system, ["com.apple.finder", "com.apple.systempreferences"]),
        (.passwords, [
            "com.apple.Passwords", "com.apple.keychainaccess",
            // 1Password 8 and later, and 7 and earlier.
            "com.1password", "com.agilebits",
            "com.bitwarden", "com.dashlane", "com.lastpass", "org.keepassxc", "org.keepassx", "me.proton.pass",
        ]),
        (.automation, [
            "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts", "com.raycast", "com.stairways.keyboardmaestro",
            "org.pqrs", "com.runningwithcrayons.Alfred", "com.hegenberg.BetterTouchTool", "org.hammerspoon",
        ]),
        (.remoteScreen, [
            "com.apple.ScreenContinuity", "com.apple.ScreenSharing", "com.teamviewer", "com.philandro.anydesk",
            // Windows App and the earlier Remote Desktop.
            "com.microsoft.rdc",
        ]),
    ]
}
