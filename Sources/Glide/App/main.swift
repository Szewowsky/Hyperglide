import AppKit

if CommandLine.arguments.contains("--version") {
    print("\(Brand.name) \(Brand.versionString())")
    exit(0)
}

if CommandLine.arguments.contains("--limit-demo") {
    #if DEBUG
    // Never run SettingsGuard, LegacyDataMigration, Keychain or AppSettings.shared in the demo.
    MainActor.assumeIsolated { run { LimitDemoDelegate() } }
    exit(0)
    #else
    if let message = DebugOptions.releaseRejection(for: CommandLine.arguments) {
        FileHandle.standardError.write(Data(message.utf8))
    }
    exit(2)
    #endif
}

// Nothing may read or write a setting before this check: settings that macOS doesn't return look like a new user's.
let settingsGuard = SettingsGuard.live
SettingsGuard.start(settingsGuard, carryOver: { startedFresh in
    // Carry settings, API keys and app files over from earlier app identities (Glide / Freefall) before anything reads them.
    // `--panel-snapshot` must never touch the Keychain.
    var context = LegacyDataMigration.Context.live
    context.startedFresh = startedFresh
    LegacyDataMigration.runIfNeeded(context: context, touchKeychain: !CommandLine.arguments.contains("--panel-snapshot"))
}, launch: {
    settingsGuard?.watchNewSettings()
    // After start check and legacy migration, and before `AppSettings.shared` is created: privacy markers win.
    SettingsPersistenceLaunch.prepareAndStoreLive()
    MainActor.assumeIsolated { run { AppDelegate() } }
}, showProblem: { problem in
    // Without `AppDelegate` there is no menu bar icon, model or shortcut, and nothing that saves.
    MainActor.assumeIsolated { run { SettingsProblemDelegate(problem: problem, settingsGuard: settingsGuard) } }
})

@MainActor
func run(_ makeDelegate: () -> NSApplicationDelegate) {
    // First: a delegate may create windows.
    let app = NSApplication.shared
    let delegate = makeDelegate()
    app.delegate = delegate
    // Menu-bar utility: no Dock icon, and the panel never steals focus from the app you're using.
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) {
        app.run()
    }
}
