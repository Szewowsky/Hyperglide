import CryptoKit
import Foundation
import os

/// Finds the user's Claude Code CLI, reports whether it is installed and signed in, and builds
/// the launch configuration for the agent's backend process.
public enum ClaudeCLI {

    struct Environment: Sendable {
        var homeDirectory: @Sendable () -> String
        var directoryContents: @Sendable (String) -> [String]?
        var isExecutableFile: @Sendable (String) -> Bool
        var fileExists: @Sendable (String) -> Bool
        var fileData: @Sendable (String) -> Data?
        var processEnvironment: @Sendable () -> [String: String]
        var workingDirectory: @Sendable () -> String
        var runProcess: @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String]?, _ workingDirectory: String?, _ timeout: TimeInterval, _ cancellation: ClaudeProcessCancellation?) -> ClaudeProcessOutput?
        var isMainThread: @Sendable () -> Bool
        var now: @Sendable () -> Date

        static let live = Environment(
            homeDirectory: { NSHomeDirectory() },
            directoryContents: { try? FileManager.default.contentsOfDirectory(atPath: $0) },
            isExecutableFile: { ClaudeCLI.isExecutableFile($0) },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            fileData: { FileManager.default.contents(atPath: $0) },
            processEnvironment: { ProcessInfo.processInfo.environment },
            workingDirectory: { ClaudeCLI.defaultWorkingDirectory() },
            runProcess: { ClaudeProcessRunner.run($0, $1, environment: $2, workingDirectory: $3, timeout: $4, cancellation: $5) },
            isMainThread: { Thread.isMainThread },
            now: { Date() }
        )
    }

    public final class Locator: @unchecked Sendable {
        private struct DetectionCache: Sendable {
            var path: String?
            var lastShellMiss: Date?
        }

        private let environment: Environment
        private let detectionCache = OSAllocatedUnfairLock(initialState: DetectionCache())
        private let shellMissCacheInterval: TimeInterval = 60
        private let shellLookupQueue = DispatchQueue(label: "app.hyperglide.claude.locate", qos: .userInitiated)

        init(environment: Environment) {
            self.environment = environment
        }

        public func locate(override: String) -> String? {
            if let path = overridePath(override) { return path }
            return autoDetect(allowLoginShell: !environment.isMainThread())
        }

        /// Checks `override`, the in-memory cache, and well-known install paths (`stat` only; never runs a shell).
        public func cachedOrWellKnown(override: String) -> String? {
            if let path = overridePath(override) { return path }
            return cachedOrWellKnown()
        }

        public func resolve(override: String) async -> String? {
            if let known = cachedOrWellKnown(override: override) { return known }
            return await runOffMain { self.locate(override: override) }
        }

        /// `exactPath`: for a choice the user is about to make. A path in `override` is checked as given, with no other
        /// install in its place. `--version` runs first and must print a Claude Code version number; only then is
        /// `claude auth status` run, and only its JSON on stdout saying `"loggedIn": true` counts (not a stored sign-in,
        /// an API key in the environment, words in its diagnostics or a binary that is only there). This tells a broken
        /// or foreign file from Claude Code; it doesn't prove which program it is. Off by default, as the saved
        /// configuration has always been checked (all three checks at once). Cancelling the calling task stops this
        /// check's own commands only (the lookup of the binary goes on, as it is shared) and never reads as signed in.
        public func status(override: String, exactPath: Bool = false) async -> ClaudeStatus {
            let explicit = exactPath && !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let located: String?
            let cwd: String
            if explicit {
                located = overridePath(override)
                cwd = await runOffMain { self.environment.workingDirectory() }
            } else if let known = cachedOrWellKnown(override: override) {
                located = known
                cwd = await runOffMain { self.environment.workingDirectory() }
            } else {
                (located, cwd) = await runOffMain { (self.locate(override: override), self.environment.workingDirectory()) }
            }
            guard let path = located else {
                return ClaudeStatus(detail: L10n.tr("claude.status.not_installed_detail"))
            }
            let env = ClaudeLaunchConfig.sanitizedEnvironment(environment.processEnvironment())
            if exactPath {
                return await confirmedStatus(path: path, env: env, cwd: cwd)
            }
            // One per command: a cancellation watches one process at a time.
            let cancellations = [ClaudeProcessCancellation(), ClaudeProcessCancellation(), ClaudeProcessCancellation()]
            let (version, auth, saved) = await withTaskCancellationHandler {
                async let version = runOffMain {
                    self.environment.runProcess(path, ["--version"], env, cwd, 5, cancellations[0])
                }
                async let auth = runOffMain {
                    self.environment.runProcess(path, ["auth", "status"], env, cwd, 5, cancellations[1])
                }
                async let saved = runOffMain { self.hasSavedLogin(cancellation: cancellations[2]) }
                return (await version, await auth, await saved)
            } onCancel: {
                for cancellation in cancellations { cancellation.cancel() }
            }
            // What a stopped command said proves nothing.
            guard !cancellations.contains(where: \.isCancelled), !Task.isCancelled else {
                return ClaudeStatus(cliPath: path, detail: L10n.tr("claude.status.unknown_auth"))
            }
            let apiKey = env["ANTHROPIC_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ClaudeCLI.interpretStatus(path: path, version: version, auth: auth, hasAPIKey: !apiKey.isEmpty,
                                             hasSavedLogin: saved)
        }

        /// The `exactPath` check: `--version`, and `auth status` only after a version number came back. Nothing else is
        /// looked at, and a cancel stops whichever of the two is running (the second then never starts).
        private func confirmedStatus(path: String, env: [String: String], cwd: String) async -> ClaudeStatus {
            let versionCancellation = ClaudeProcessCancellation()
            let authCancellation = ClaudeProcessCancellation()
            let stopped = ClaudeStatus(cliPath: path, detail: L10n.tr("claude.status.unknown_auth"))
            return await withTaskCancellationHandler {
                let version = await runOffMain {
                    self.environment.runProcess(path, ["--version"], env, cwd, 5, versionCancellation)
                }
                guard !versionCancellation.isCancelled, !Task.isCancelled else { return stopped }
                guard ClaudeCLI.confirmedVersion(version) != nil else {
                    return ClaudeCLI.interpretStatus(path: path, version: version, auth: nil, hasAPIKey: false,
                                                     requireConfirmedSession: true)
                }
                let auth = await runOffMain {
                    self.environment.runProcess(path, ["auth", "status"], env, cwd, 5, authCancellation)
                }
                guard !authCancellation.isCancelled, !Task.isCancelled else { return stopped }
                return ClaudeCLI.interpretStatus(path: path, version: version, auth: auth, hasAPIKey: false,
                                                 requireConfirmedSession: true)
            } onCancel: {
                versionCancellation.cancel()
                authCancellation.cancel()
            }
        }

        func makeLaunchConfig(settings: AgentSettings, workingDirectory: () -> String) -> ClaudeLaunchConfig? {
            guard let path = locate(override: settings.claudePath) else { return nil }
            let model = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
            let effort = settings.effort.trimmingCharacters(in: .whitespacesAndNewlines)
            return ClaudeLaunchConfig(
                executablePath: path,
                model: model.isEmpty ? "haiku" : model,
                effort: effort.isEmpty ? "low" : effort,
                systemPrompt: SystemPrompt.build(customInstructions: settings.customInstructions),
                workingDirectory: workingDirectory()
            )
        }

        private func overridePath(_ override: String) -> String? {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let path = (trimmed as NSString).expandingTildeInPath
            return environment.isExecutableFile(path) ? path : nil
        }

        func autoDetect(allowLoginShell: Bool) -> String? {
            if let found = cachedOrWellKnown() { return found }
            guard allowLoginShell, !shellRecentlyMissed() else { return nil }
            return shellLookupQueue.sync {
                if let found = cachedOrWellKnown() { return found }
                guard !shellRecentlyMissed() else { return nil }
                if let found = loginShellLookup() {
                    detectionCache.withLock { $0.path = found; $0.lastShellMiss = nil }
                    return found
                }
                detectionCache.withLock { $0.lastShellMiss = environment.now() }
                return nil
            }
        }

        private func cachedOrWellKnown() -> String? {
            if let cached = detectionCache.withLock({ $0.path }) {
                if environment.isExecutableFile(cached) { return cached }
                detectionCache.withLock { $0.path = nil }
            }
            if let found = candidatePaths(home: environment.homeDirectory()).first(where: environment.isExecutableFile) {
                detectionCache.withLock { $0.path = found }
                return found
            }
            return nil
        }

        private func shellRecentlyMissed() -> Bool {
            detectionCache.withLock { cache in
                cache.lastShellMiss.map { environment.now().timeIntervalSince($0) < shellMissCacheInterval } ?? false
            }
        }

        func candidatePaths(home: String) -> [String] {
            var paths = [
                "\(home)/.local/bin/claude",
                "\(home)/.claude/local/claude",
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
                "\(home)/.npm-global/bin/claude",
                "\(home)/.bun/bin/claude",
            ]
            paths += nvmCandidates(home: home)
            return paths
        }

        func nvmCandidates(home: String) -> [String] {
            let root = "\(home)/.nvm/versions/node"
            guard let versions = environment.directoryContents(root) else { return [] }
            return versions
                .filter { !$0.hasPrefix(".") }
                .map { (name: $0, version: ClaudeCLI.versionComponents($0)) }
                .sorted { $1.version.lexicographicallyPrecedes($0.version) }
                .map { "\(root)/\($0.name)/bin/claude" }
        }

        private func loginShellLookup() -> String? {
            let env = ClaudeLaunchConfig.sanitizedEnvironment(environment.processEnvironment())
            guard let output = environment.runProcess("/bin/zsh", ["-lc", "command -v claude"], env, nil, 3, nil),
                  !output.timedOut, output.status == 0
            else { return nil }
            return output.stdout
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .last { $0.hasPrefix("/") && environment.isExecutableFile($0) }
        }

        func hasSavedLogin(cancellation: ClaudeProcessCancellation? = nil) -> Bool {
            let home = environment.homeDirectory()
            let procEnv = environment.processEnvironment()
            let configDir = procEnv["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.claude"
            if environment.fileExists(configDir + "/.credentials.json") { return true }
            let lookup = environment.runProcess("/usr/bin/security",
                                                ["find-generic-password", "-s", "Claude Code-credentials"],
                                                procEnv, home, 3, cancellation)
            if let lookup, !lookup.timedOut, lookup.status == 0 { return true }
            if let data = environment.fileData(home + "/.claude.json"),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let account = obj["oauthAccount"] as? [String: Any], !account.isEmpty {
                return true
            }
            return false
        }
    }

    public static let sharedLocator = Locator(environment: .live)

    // MARK: Locating the binary

    /// The `claude` binary to run: `override` (with `~` expanded) when it names an executable file,
    /// otherwise an auto-detected install. Returns nil when Claude Code can't be found.
    ///
    /// Auto-detection checks the usual install locations first (cheap `stat` calls) and only then
    /// asks a login shell, which can take seconds. The shell is never asked on the main thread: there
    /// this only finds a cached or well-known install, so await ``resolve(override:)`` first (and
    /// after a nil) when a login shell may be needed. Results are cached for later calls.
    public static func locate(override: String) -> String? {
        sharedLocator.locate(override: override)
    }

    /// The cached path or first well-known install (`stat` calls only; never launches a shell).
    public static func cachedOrWellKnown(override: String) -> String? {
        sharedLocator.cachedOrWellKnown(override: override)
    }

    /// ``locate(override:)`` off the main thread, including the login-shell lookup if needed. Later
    /// calls (on any thread) find the result in the cache.
    public static func resolve(override: String) async -> String? {
        await sharedLocator.resolve(override: override)
    }

    /// Searches the cache and the usual install locations, then (if allowed) a login shell's PATH.
    static func autoDetect(allowLoginShell: Bool) -> String? {
        sharedLocator.autoDetect(allowLoginShell: allowLoginShell)
    }

    /// Well-known install locations, most common first.
    static func candidatePaths(home: String = NSHomeDirectory()) -> [String] {
        sharedLocator.candidatePaths(home: home)
    }

    /// `~/.nvm/versions/node/*/bin/claude`, newest Node version first.
    static func nvmCandidates(home: String) -> [String] {
        sharedLocator.nvmCandidates(home: home)
    }

    /// "v20.11.1" → [20, 11, 1]. Non-numeric parts count as 0.
    static func versionComponents(_ name: String) -> [Int] {
        let trimmed = name.hasPrefix("v") ? String(name.dropFirst()) : name
        return trimmed.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    }

    static func isExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    // MARK: Status

    /// Whether the CLI is installed and signed in. Runs `claude --version` and `claude auth status`
    /// concurrently off the main thread (5 s timeout each); with `exactPath`, one after the other (see
    /// ``Locator/status(override:exactPath:)``). Never throws; problems end up in `detail`.
    public static func status(override: String, exactPath: Bool = false) async -> ClaudeStatus {
        await sharedLocator.status(override: override, exactPath: exactPath)
    }

    /// Whether Claude Code has a stored sign-in on this Mac: its Keychain item (looked up by name only;
    /// the secret is never read), a credentials file, or an account in ~/.claude.json. `claude auth status`
    /// can say "not logged in" when it can't read the Keychain from where it was started, even though the
    /// same CLI works in the user's Terminal, so a stored login counts as signed in. A real auth failure
    /// still shows up as an error on the first request.
    static func hasSavedLogin() -> Bool {
        sharedLocator.hasSavedLogin()
    }

    /// Builds a `ClaudeStatus` from the two commands' output (pure; unit-tested). `requireConfirmedSession`: see
    /// `interpretConfirmedStatus`; `hasAPIKey` and `hasSavedLogin` then count for nothing.
    static func interpretStatus(path: String, version: ClaudeProcessOutput?, auth: ClaudeProcessOutput?,
                                hasAPIKey: Bool, hasSavedLogin: Bool = false,
                                requireConfirmedSession: Bool = false) -> ClaudeStatus {
        if requireConfirmedSession {
            return interpretConfirmedStatus(path: path, version: version, auth: auth)
        }
        var status = ClaudeStatus(cliPath: path)
        if let version, !version.timedOut, version.status == 0 {
            status.version = parseVersion(version.stdout)
        }
        let parsed = auth.flatMap { $0.timedOut ? nil : parseAuthStatus(stdout: $0.stdout, stderr: $0.stderr) }
        status.loggedIn = parsed?.loggedIn ?? false
        status.authMethod = parsed?.authMethod
        if !status.loggedIn && hasAPIKey {
            status.loggedIn = true
            status.authMethod = "api_key"
        }
        if !status.loggedIn && hasSavedLogin {
            status.loggedIn = true
            status.authMethod = "claude.ai"
            status.detail = L10n.tr("claude.status.saved_login")
            return status
        }
        if status.loggedIn {
            status.detail = describeSignIn(method: status.authMethod, provider: parsed?.apiProvider)
        } else if parsed?.loggedIn == false {
            status.detail = L10n.tr("claude.status.not_signed_in_detail")
        } else if auth?.timedOut == true {
            status.detail = L10n.tr("claude.status.auth_timed_out")
        } else if version == nil || version?.timedOut == true || version?.status != 0 {
            status.detail = L10n.format("claude.status.broken_install", path)
        } else {
            status.detail = L10n.tr("claude.status.unknown_auth")
        }
        return status
    }

    /// For a choice the user makes: signed in only when `--version` printed a Claude Code version number
    /// (`confirmedVersion`) and `auth status` ended normally with JSON on stdout saying `"loggedIn": true`
    /// (`confirmedSession`). Words on stderr or around the JSON, a failed, stopped or timed-out command and anything
    /// else count for nothing; a "not signed in" in them only picks the message. No name the CLI made up is shown.
    private static func interpretConfirmedStatus(path: String, version: ClaudeProcessOutput?,
                                                 auth: ClaudeProcessOutput?) -> ClaudeStatus {
        var status = ClaudeStatus(cliPath: path)
        guard let number = confirmedVersion(version) else {
            status.detail = L10n.format("claude.status.broken_install", path)
            return status
        }
        status.version = number
        if let auth, !auth.cancelled, !auth.timedOut, auth.status == 0, let session = confirmedSession(auth.stdout),
           session.loggedIn == true {
            status.loggedIn = true
            status.authMethod = session.authMethod
            status.detail = describeSignIn(method: session.authMethod, provider: session.apiProvider, knownOnly: true)
        } else if auth?.timedOut == true, auth?.cancelled != true {
            status.detail = L10n.tr("claude.status.auth_timed_out")
        } else if let auth, !auth.cancelled, parseAuthStatus(stdout: auth.stdout, stderr: auth.stderr)?.loggedIn == false {
            status.detail = L10n.tr("claude.status.not_signed_in_detail")
        } else {
            status.detail = L10n.tr("claude.status.unknown_auth")
        }
        return status
    }

    /// The version a `--version` that ended normally printed, only when its whole output is one Claude Code version
    /// number: "2.1.337 (Claude Code)" or "2.1.337", also with a pre-release ("2.1.337-beta.1") and around blanks or a
    /// line break. Nil for anything else: nothing, other text, a failure, a time-out or a stop.
    static func confirmedVersion(_ output: ClaudeProcessOutput?) -> String? {
        guard let output, output.status == 0, !output.timedOut, !output.cancelled else { return nil }
        var text = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 64, !text.contains(where: \.isNewline) else { return nil }
        let suffix = " (Claude Code)"
        if text.hasSuffix(suffix) { text.removeLast(suffix.count) }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        let isNumber = { (s: Substring) in (1...6).contains(s.count) && s.allSatisfy { $0.isASCII && $0.isNumber } }
        guard numbers.count == 3, numbers.allSatisfy(isNumber) else { return nil }
        if parts.count == 2 {
            let label = parts[1]
            guard !label.isEmpty, label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
            else { return nil }
        }
        return text
    }

    /// `auth status` stdout that is one JSON object, nothing around it, read for a session. `loggedIn` counts only as a
    /// JSON boolean: not a string or a number.
    static func confirmedSession(_ stdout: String) -> AuthInfo? {
        let text = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("{"), text.hasSuffix("}"),
              let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        else { return nil }
        var info = AuthInfo()
        if let flag = obj["loggedIn"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
            info.loggedIn = flag.boolValue
        }
        info.authMethod = (obj["authMethod"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        info.apiProvider = obj["apiProvider"] as? String
        return info
    }

    /// "2.1.337 (Claude Code)" → "2.1.337". Falls back to the first line.
    static func parseVersion(_ output: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty })
        else { return nil }
        if let token = line.split(separator: " ").first(where: { $0.first?.isNumber == true }) {
            return String(token)
        }
        return String(line.prefix(40))
    }

    struct AuthInfo: Equatable {
        var loggedIn: Bool?
        var authMethod: String?
        var apiProvider: String?
    }

    /// Reads `claude auth status` output: JSON (possibly surrounded by noise), else plain text.
    static func parseAuthStatus(stdout: String, stderr: String) -> AuthInfo? {
        if let start = stdout.firstIndex(of: "{"), let end = stdout.lastIndex(of: "}"), start < end,
           let obj = (try? JSONSerialization.jsonObject(with: Data(stdout[start...end].utf8))) as? [String: Any] {
            var info = AuthInfo()
            switch obj["loggedIn"] {
            case let b as Bool: info.loggedIn = b
            case let s as String: info.loggedIn = ["true", "yes", "1"].contains(s.lowercased())
            default: break
            }
            info.authMethod = (obj["authMethod"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            info.apiProvider = obj["apiProvider"] as? String
            return info
        }
        let text = (stdout + "\n" + stderr).lowercased()
        if text.contains("not logged in") || text.contains("not signed in") || text.contains("logged out") {
            return AuthInfo(loggedIn: false)
        }
        if text.contains("logged in") || text.contains("signed in") {
            return AuthInfo(loggedIn: true)
        }
        return nil
    }

    /// `knownOnly`: no provider or method name the CLI made up is shown, only the ones known here.
    static func describeSignIn(method: String?, provider: String?, knownOnly: Bool = false) -> String {
        let names = ["bedrock": "Amazon Bedrock", "vertex": "Google Vertex AI", "foundry": "Microsoft Foundry"]
        if let provider, !provider.isEmpty, provider.lowercased() != "firstparty",
           !knownOnly || names[provider.lowercased()] != nil {
            return L10n.format("claude.signin.provider", names[provider.lowercased()] ?? provider)
        }
        let m = (method ?? "").lowercased()
        if m.contains("claude.ai") || m.contains("claudeai") || m.contains("oauth") || m.contains("subscription") {
            return L10n.tr("claude.signin.claude_ai")
        }
        if m.contains("api") {
            return L10n.tr("claude.signin.api_key")
        }
        if m.contains("console") {
            return L10n.tr("claude.signin.console")
        }
        return m.isEmpty || m == "none" || knownOnly
            ? L10n.tr("claude.signin.generic")
            : L10n.format("claude.signin.generic_method", method ?? "")
    }

    // MARK: Launch configuration

    /// `~/Library/Application Support/Hyperglide/workspace`, created on demand. The CLI runs here so
    /// it never picks up a project's CLAUDE.md or settings.
    public static func workspaceDirectory(in baseDirectory: URL? = nil) -> URL {
        let base = baseDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Hyperglide/workspace", isDirectory: true)
    }

    public static func defaultWorkingDirectory(in directory: URL = ClaudeCLI.workspaceDirectory()) -> String {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.path
        } catch {
            claudeCLILog.error("Couldn't create the workspace directory") // Its description names the path.
            return NSTemporaryDirectory()
        }
    }

    /// The launch configuration for `settings`, or nil when the CLI can't be found. On the main thread
    /// it never runs the login-shell lookup (see ``locate(override:)``); await ``resolve(override:)``
    /// first when that may be needed.
    public static func makeLaunchConfig(settings: AgentSettings) -> ClaudeLaunchConfig? {
        makeLaunchConfig(settings: settings, workingDirectory: { defaultWorkingDirectory() })
    }

    static func makeLaunchConfig(settings: AgentSettings, workingDirectory: () -> String) -> ClaudeLaunchConfig? {
        sharedLocator.makeLaunchConfig(settings: settings, workingDirectory: workingDirectory)
    }

    // MARK: Helpers

    private static func runOffMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    @MainActor
    private static let sharedHandoverAccountReader = ClaudeAccountReader()

    /// Opaque, in-memory-only Claude Code account mark for handover identity verification.
    /// Never exposes any raw account identifier outside `GlideCore`.
    @MainActor
    public static func currentHandoverAccountMark() -> HandoverAccountMark {
        HandoverAccountMark(storage: .claude(sharedHandoverAccountReader.read()))
    }
}

/// Whom Claude Code is signed in as, as far as can be told without its credentials. In memory only.
enum ClaudeAccountMark: Equatable {
    /// Credentials in the environment Hyperglide was started with, and nothing that comes before them: the same for as
    /// long as it runs.
    case environment
    /// An HMAC of the account and organization ids Claude Code notes at a sign-in, under a key made anew at every launch.
    case account(Data)
    /// No account noted, a cloud provider, a key helper, a profile, or no way to look: it could be anyone.
    case unknown
}

/// Works out `ClaudeAccountMark` by the order Claude Code picks its credentials in, from the names of environment
/// variables and settings, and the account noted in `.claude.json`. Files are read again only once they changed. The
/// tokens are in the Keychain (or another file) and are never looked at.
@MainActor
final class ClaudeAccountReader {
    /// Claude Code keeps more in these files than is needed here, and reading them must stay quick.
    static let sizeLimit = 8 * 1024 * 1024
    private static let fixedCredentials = ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"]
    /// A cloud provider's or profile's own sign-in, which can change by itself.
    private static let changingCredentials = ["CLAUDE_CODE_USE_", "ANTHROPIC_PROFILE", "ANTHROPIC_FEDERATION", "ANTHROPIC_IDENTITY"]

    private let accountFile: URL
    private let settingsFiles: [URL]
    private let environmentMark: ClaudeAccountMark?
    private let key = SymmetricKey(size: .bits256)
    private var last: (files: [OpenCodeSignInMark], account: ClaudeAccountMark)?

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         managedSettings: URL = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")) {
        // What the CLI gets to see.
        let environment = ClaudeLaunchConfig.sanitizedEnvironment(environment).filter { !$0.value.isEmpty }
        let home = environment["HOME"] ?? NSHomeDirectory()
        let configFolder = URL(fileURLWithPath: environment["CLAUDE_CONFIG_DIR"] ?? home + "/.claude")
        accountFile = URL(fileURLWithPath: environment["CLAUDE_CONFIG_DIR"] ?? home).appendingPathComponent(".claude.json")
        settingsFiles = [configFolder.appendingPathComponent("settings.json"), managedSettings]
        if environment.keys.contains(where: { Self.isChanging($0) }) {
            environmentMark = .unknown
        } else {
            environmentMark = Self.fixedCredentials.contains { environment[$0] != nil } ? .environment : nil
        }
    }

    func read() -> ClaudeAccountMark {
        if environmentMark == .unknown { return .unknown }
        let files = (settingsFiles + [accountFile]).map { OpenCodeSignInMark(file: $0) }
        if let last, last.files.count == files.count, zip(last.files, files).allSatisfy({ $0.isSame(as: $1) }) { return last.account }
        let account = settingsFiles.contains(where: { mayNameCredentials($0) }) ? .unknown : environmentMark ?? notedAccount()
        last = (files, account)
        return account
    }

    private static func isChanging(_ name: String) -> Bool { changingCredentials.contains { name.hasPrefix($0) } }

    /// Whether a settings file sets credentials of its own, or can't be understood.
    private func mayNameCredentials(_ file: URL) -> Bool {
        if OpenCodeSignInMark(file: file) == .absent { return false }
        guard let settings = Self.object(in: file) else { return true }
        let variables = (settings["env"] as? [String: Any] ?? [:]).keys
        return settings["apiKeyHelper"] != nil
            || variables.contains { Self.isChanging($0) || Self.fixedCredentials.contains($0) }
    }

    private func notedAccount() -> ClaudeAccountMark {
        guard let account = Self.object(in: accountFile)?["oauthAccount"] as? [String: Any],
              let user = account["accountUuid"] as? String, !user.isEmpty,
              let ids = try? JSONEncoder().encode([user, account["organizationUuid"] as? String ?? ""]) else { return .unknown }
        return .account(Data(HMAC<SHA256>.authenticationCode(for: ids, using: key)))
    }

    /// The JSON object in `file`; nil unless it is a regular file of at most `sizeLimit`. Never waits on a pipe or device.
    private static func object(in file: URL) -> [String: Any]? {
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= sizeLimit,
              let data = try? handle.read(upToCount: sizeLimit + 1), data.count <= sizeLimit else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// Coordinates launch-time `claude` discovery, immediate prewarm, and non-blocking status checks.
@MainActor
public final class ClaudeStartupCoordinator {
    private let locator: ClaudeCLI.Locator
    private let prewarm: @MainActor () -> Void
    private let onStatus: @MainActor (ClaudeStatus) -> Void

    private(set) var detectedPath: String?
    private var lookupTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?

    public var isLookingUp: Bool { lookupTask != nil }

    public init(locator: ClaudeCLI.Locator = ClaudeCLI.sharedLocator,
                prewarm: @escaping @MainActor () -> Void,
                onStatus: @escaping @MainActor (ClaudeStatus) -> Void = { _ in }) {
        self.locator = locator
        self.prewarm = prewarm
        self.onStatus = onStatus
    }

    /// Cheap `stat`/cache lookup on the main thread; never spawns a subprocess.
    public func knownPath(override: String) -> String? {
        if let path = locator.cachedOrWellKnown(override: override) {
            detectedPath = path
            return path
        }
        detectedPath = nil
        return nil
    }

    /// Resolves `claude` off the main thread once, then pre-warms immediately if found.
    public func locateInBackground(override: String = "") {
        guard lookupTask == nil else { return }
        lookupTask = Task { [weak self] in
            guard let self else { return }
            let path = await self.locator.resolve(override: override)
            self.lookupTask = nil
            self.detectedPath = path
            if path != nil {
                self.prewarm()
            }
        }
    }

    /// Prepares discovery for launch: cheap `stat` first, falling back to one background lookup only when absent.
    public func prepare(usesClaudeCode: Bool, override: String) {
        guard usesClaudeCode else { return }
        if knownPath(override: override) == nil {
            locateInBackground(override: override)
        }
    }

    /// Pre-warms immediately unless a Claude Code background lookup is still resolving the path.
    public func prewarmIfReady(usesClaudeCode: Bool) {
        guard !usesClaudeCode || !isLookingUp else { return }
        prewarm()
    }

    /// Full launch sequence: cheap `stat` + immediate prewarm, then async non-blocking status check.
    public func launch(usesClaudeCode: Bool, override: String) {
        prepare(usesClaudeCode: usesClaudeCode, override: override)
        prewarmIfReady(usesClaudeCode: usesClaudeCode)
        guard usesClaudeCode else { return }
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            guard let self else { return }
            await self.waitForLookup()
            let status = await self.locator.status(override: override)
            guard !Task.isCancelled else { return }
            self.onStatus(status)
        }
    }

    public func waitForLookup() async {
        await lookupTask?.value
    }

    func waitForStatusForTesting() async {
        await lookupTask?.value
        await statusTask?.value
    }
}

private let claudeCLILog = Logger(subsystem: "app.hyperglide", category: "claude")

// MARK: - Short-lived subprocesses

/// Output of a finished (or timed-out) command.
struct ClaudeProcessOutput: Sendable, Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    /// Stopped (or never started) because its `ClaudeProcessCancellation` was cancelled; not a time-out.
    var cancelled = false
}

/// Stops one `ClaudeProcessRunner.run` from another thread (a cancelled task): only the process that run started. A
/// cancel that comes before the process starts keeps it from starting.
final class ClaudeProcessCancellation: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var wake: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var isCancelled: Bool { state.withLockUnchecked { $0.cancelled } }

    func cancel() {
        let wake = state.withLockUnchecked { state -> (@Sendable () -> Void)? in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            defer { state.wake = nil }
            return state.wake
        }
        wake?()
    }

    /// Calls `wake` at a later cancel. False, without a call, when it was cancelled already.
    fileprivate func watch(_ wake: @escaping @Sendable () -> Void) -> Bool {
        state.withLockUnchecked { state in
            guard !state.cancelled else { return false }
            state.wake = wake
            return true
        }
    }

    fileprivate func endWatch() {
        state.withLockUnchecked { $0.wake = nil }
    }
}

/// Runs short helper commands (`claude --version`, a login shell) with a hard timeout.
enum ClaudeProcessRunner {
    /// Runs `executable` synchronously and returns its output, or nil if it couldn't be started.
    /// Blocks the calling thread for at most about `timeout` + 2.5 s; never call it on the main thread.
    /// `cancellation` ends it sooner: the process is stopped like at the time limit, and the output says `cancelled`.
    /// `stopsDescendants`: stopping it also stops what it started (an npm or bun wrapper's real program), each process
    /// only while its record matches (`OpenCodeProcessRecord`); off for everything else.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil,
                    workingDirectory: String? = nil, timeout: TimeInterval,
                    cancellation: ClaudeProcessCancellation? = nil, stopsDescendants: Bool = false) -> ClaudeProcessOutput? {
        if cancellation?.isCancelled == true {
            return ClaudeProcessOutput(status: -1, stdout: "", stderr: "", timedOut: false, cancelled: true)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true) }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // `exited` only ever means the process ended; `woken` also means a cancel. Only the first wait may end on a
        // cancel: stopping waits for the real exit, so a late cancel can't skip the SIGKILL.
        let exited = DispatchSemaphore(value: 0)
        let woken = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exited.signal()
            woken.signal()
        }
        do {
            try process.run()
        } catch {
            claudeCLILog.error("Couldn't start a helper command") // Neither the path nor the description, which names it.
            return nil
        }
        let stdout = ClaudePipeCollector(stdoutPipe.fileHandleForReading)
        let stderr = ClaudePipeCollector(stderrPipe.fileHandleForReading)

        // A cancel from here on ends the wait at once; one that came while it was starting, too.
        let watching = cancellation?.watch { woken.signal() } ?? true
        defer { cancellation?.endWatch() }
        var timedOut = false
        var cancelled = !watching
        let ended = watching && woken.wait(timeout: .now() + timeout) == .success
        if process.isRunning, !ended || cancellation?.isCancelled == true {
            cancelled = cancellation?.isCancelled == true
            timedOut = !cancelled
            let children = stopsDescendants ? OpenCodeProcessRecord.descendants(of: process.processIdentifier) : []
            process.terminate()
            OpenCodeServerProcess.signalEach(children, SIGTERM)
            if exited.wait(timeout: .now() + 1) == .timedOut {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = exited.wait(timeout: .now() + 1)
            }
            if !OpenCodeServerProcess.isGone(children, within: 1) {
                OpenCodeServerProcess.signalEach(children, SIGKILL)
                _ = OpenCodeServerProcess.isGone(children, within: 1)
            }
        }
        // A grandchild could keep the pipes open; don't wait for EOF forever.
        let out = stdout.collect(waitingUpTo: 0.25)
        let err = stderr.collect(waitingUpTo: 0.25)
        let status: Int32 = process.isRunning ? -1 : process.terminationStatus
        return ClaudeProcessOutput(status: status, stdout: out, stderr: err, timedOut: timedOut, cancelled: cancelled)
    }
}

/// Drains a pipe on a background thread into memory.
private final class ClaudePipeCollector: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: Data())
    private let finished = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .userInitiated).async { [state, finished] in
            ClaudePipeReading.readUntilEOF(handle) { chunk in
                let data = Data(chunk)
                state.withLock { $0.append(data) }
            }
            try? handle.close()
            finished.signal()
        }
    }

    func collect(waitingUpTo seconds: TimeInterval) -> String {
        _ = finished.wait(timeout: .now() + seconds)
        return state.withLock { String(decoding: $0, as: UTF8.self) }
    }
}

/// Blocking pipe reads with POSIX `read(2)`: returns as soon as any bytes arrive (unlike
/// `FileHandle.read(upToCount:)`, which waits for the full count) and never raises Objective-C exceptions.
enum ClaudePipeReading {
    static func readUntilEOF(_ handle: FileHandle, bufferSize: Int = 64 * 1024,
                             _ onChunk: (UnsafeRawBufferPointer) -> Void) {
        withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                let n = read(fd, buffer.baseAddress, bufferSize)
                if n > 0 {
                    onChunk(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }
}
