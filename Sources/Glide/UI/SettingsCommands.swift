import AppKit
import SwiftUI
import GlideCore

/// One spoken phrase in the Commands cheat sheet, in the interface language. `sample` is a full utterance the real parsers
/// (`LocalCommand.recognize`) turn into `expected`, so the sheet can't drift from what Glide understands.
struct SettingsCommandEntry: Identifiable, Equatable {
    struct Wording: Equatable {
        /// What the sheet shows.
        let phrase: String
        /// What a click puts on the clipboard (a prefix for commands that take dictated text).
        let copyText: String

        init(_ phrase: String, copyText: String? = nil) {
            self.phrase = phrase
            self.copyText = copyText ?? phrase
        }
    }

    let id: String
    /// Both are always recognized; the interface language only chooses which one is shown.
    let polish: Wording
    let english: Wording
    /// What the command does, in a few words.
    let detail: String
    /// Words dictated in `sample`, for a command that takes them.
    var dictation = ""
    let expected: LocalCommand
    /// Glide asks before running it (starting a recording).
    var needsConfirmation: Bool = false

    private var wording: Wording { L10n.currentLanguage == .polish ? polish : english }
    var phrase: String { wording.phrase }
    var copyText: String { wording.copyText }
    /// A complete utterance for this command.
    var sample: String { copyText + dictation }

    var acceptsText: Bool { phrase != copyText }

    /// What is turned off and on together with this phrase.
    var family: CommandFamily? { CommandFamily(expected) }

    /// True when `command` is the same local action as this entry (ignoring dictated text payload for prefix commands).
    func matchesAction(_ command: LocalCommand) -> Bool {
        if !acceptsText { return command == expected }
        switch (expected, command) {
        case (.glide(.draftT3), .glide(.draftT3)):
            return true
        case (.glide(.note(.save(let expectedKind, _))), .glide(.note(.save(let actualKind, _)))):
            return expectedKind == actualKind
        default:
            return command == expected
        }
    }
}

struct SettingsCommandGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let systemImage: String
    let entries: [SettingsCommandEntry]

    /// The entries by the command they are variants of, in the order of the sheet. One switch turns off each part.
    var variants: [SettingsCommandVariants] {
        entries.reduce(into: []) { result, entry in
            guard let family = entry.family else { return }
            if result.last?.family == family {
                result[result.count - 1].entries.append(entry)
            } else {
                result.append(SettingsCommandVariants(family: family, entries: [entry]))
            }
        }
    }
}

/// The phrases of one command in the sheet, turned off and on together.
struct SettingsCommandVariants: Identifiable, Equatable {
    let family: CommandFamily
    var entries: [SettingsCommandEntry]

    var id: CommandFamily { family }
    /// The command's own name where the sheet has several phrases for it, else its only phrase.
    var title: String {
        switch family {
        case .model: return L10n.tr("settings.commands.family.model")
        case .saveScreen: return L10n.tr("settings.commands.family.save_screen")
        case .shelfT3: return L10n.tr("settings.commands.family.shelf_t3")
        default: return entries.first?.phrase ?? family.rawValue
        }
    }
}

/// The voice commands Glide handles locally, grouped for scanning.
enum SettingsCommandCatalog {
    static var groups: [SettingsCommandGroup] {
        [
            SettingsCommandGroup(id: "model", title: L10n.tr("settings.commands.group.model"), systemImage: "cpu", entries: [
                // Same id as `AppSettings.astraClipModelID` (main-actor isolated, so spelled out here; a test checks it).
                entry("astra", "Przełącz na Astrę", "Switch to Astra", L10n.tr("settings.commands.detail.astra"),
                      .glide(.selectModel("codex/gpt-6.3-astra"))),
                entry("sonnet", "Wróć do Sonneta", "Switch back to Sonnet",
                      L10n.tr("settings.commands.detail.sonnet"), .glide(.selectModel("sonnet"))),
                entry("opus", "Przełącz na Opusa", "Switch to Opus",
                      L10n.tr("settings.commands.detail.opus"), .glide(.selectModel("opus"))),
                entry("effort", "Ustaw poziom rozumowania na wysoki", "Set reasoning effort to high",
                      L10n.tr("settings.commands.detail.effort"), .glide(.effort("high"))),
            ]),
            SettingsCommandGroup(id: "notes", title: L10n.tr("settings.commands.group.notes"), systemImage: "bookmark", entries: [
                entry("saveScreen", "Zapisz ekran na półce", "Save a screenshot to the Shelf",
                      L10n.tr("settings.commands.detail.save_screen"), .glide(.note(.save(.screen, "")))),
                SettingsCommandEntry(
                    id: "annotateScreen",
                    polish: .init("Zapisz ekran na półce z opisem…", copyText: "Zapisz ekran na półce z opisem: "),
                    english: .init("Save a screenshot to the Shelf with a caption…",
                                   copyText: "Save a screenshot to the Shelf with a caption: "),
                    detail: L10n.tr("settings.commands.detail.annotate_screen"),
                    dictation: "dobry montaż", expected: .glide(.note(.save(.screen, "dobry montaż")))),
                SettingsCommandEntry(
                    id: "note",
                    polish: .init("Zapisz na półce…", copyText: "Zapisz na półce: "),
                    english: .init("Save to the Shelf…", copyText: "Save to the Shelf: "),
                    detail: L10n.tr("settings.commands.detail.note"),
                    dictation: "nowy odcinek", expected: .glide(.note(.save(.text, "nowy odcinek")))),
                entry("quote", "Zapisz zaznaczenie na półce", "Save the selection to the Shelf",
                      L10n.tr("settings.commands.detail.quote"), .glide(.note(.save(.selection, "")))),
                entry("paste", "Zapisz schowek na półce", "Save the clipboard to the Shelf",
                      L10n.tr("settings.commands.detail.paste"), .glide(.note(.save(.clipboard, "")))),
                entry("recall", "Skopiuj ostatni wpis z półki", "Copy the latest entry from the Shelf",
                      L10n.tr("settings.commands.detail.recall"), .glide(.note(.copyLatest))),
                entry("shelfSecond", "Wklej drugi wpis z półki do T3", "Paste the second entry from the Shelf into T3",
                      L10n.tr("settings.commands.detail.shelf_position"),
                      .glide(.note(.draftT3(newThread: false, position: 2)))),
                entry("shelfSecondImage", "Wklej drugi screen", "Paste the second image",
                      L10n.tr("settings.commands.detail.shelf_short_image"),
                      .glide(.note(.paste(2, content: .image, scope: .images)))),
                entry("shelfFourthImageT3", "Wklej screen 4 do T3 Code", "Paste the fourth image into T3",
                      L10n.tr("settings.commands.detail.shelf_fourth_image_t3"),
                      .glide(.note(.draftT3(newThread: false, position: 4, content: .image, scope: .images, activeT3Only: true)))),
                entry("shelfSecondImageCaption", "Wklej drugi screen z opisem", "Paste the second image with its caption",
                      L10n.tr("settings.commands.detail.shelf_short_image_caption"),
                      .glide(.note(.paste(2, content: .imageWithCaption, scope: .images)))),
                entry("shelfSecondEntryCaption", "Wklej drugi wpis z opisem", "Paste the second entry with its caption",
                      L10n.tr("settings.commands.detail.shelf_short_entry_caption"),
                      .glide(.note(.paste(2, content: .imageWithCaption)))),
                entry("shelfFirstText", "Wklej pierwszy tekst", "Paste the latest text entry",
                      L10n.tr("settings.commands.detail.shelf_short_text"),
                      .glide(.note(.paste(1, content: .text, scope: .texts)))),
                entry("shelfT3Image", "Wklej screen z półki do nowego wątku w T3 Code",
                      "Paste the image from the Shelf into a new T3 thread", L10n.tr("settings.commands.detail.shelf_t3_image"),
                      .glide(.note(.draftT3(newThread: true, content: .image)))),
                entry("shelfT3ImageWithCaption", "Wklej screen z opisem z półki do nowego wątku w T3 Code",
                      "Paste the image with its caption from the Shelf into a new T3 thread",
                      L10n.tr("settings.commands.detail.shelf_t3_caption"),
                      .glide(.note(.draftT3(newThread: true, content: .imageWithCaption)))),
                entry("shelfT3ImageHere", "Wklej screen z półki do T3", "Paste the image from the Shelf into T3",
                      L10n.tr("settings.commands.detail.shelf_t3_image_here"),
                      .glide(.note(.draftT3(newThread: false, content: .image)))),
                entry("shelfT3CaptionHere", "Wklej screen z opisem z półki do T3",
                      "Paste the image with its caption from the Shelf into T3", L10n.tr("settings.commands.detail.shelf_t3_caption_here"),
                      .glide(.note(.draftT3(newThread: false, content: .imageWithCaption)))),
                entry("shelfT3New", "Wklej z półki do nowego wątku w T3", "Paste from the Shelf into a new T3 thread",
                      L10n.tr("settings.commands.detail.shelf_t3"),
                      .glide(.note(.draftT3(newThread: true)))),
                entry("shelfT3", "Wklej z półki do T3", "Paste from the Shelf into T3",
                      L10n.tr("settings.commands.detail.shelf_t3"),
                      .glide(.note(.draftT3(newThread: false)))),
                entry("show", "Pokaż półkę", "Show the Shelf", L10n.tr("settings.commands.detail.show"), .glide(.note(.show))),
            ]),
            SettingsCommandGroup(id: "t3", title: L10n.tr("settings.commands.group.t3"), systemImage: "chevron.left.forwardslash.chevron.right", entries: [
                entry("openT3", "Otwórz T3 Code", "Open T3 Code", L10n.tr("settings.commands.detail.open_t3"), .glide(.openT3)),
                SettingsCommandEntry(
                    id: "draftT3",
                    polish: .init("Wpisz w T3 Code: …", copyText: "Wpisz w T3 Code: "),
                    english: .init("Type in T3 Code: …", copyText: "Type in T3 Code: "),
                    detail: L10n.tr("settings.commands.detail.draft_t3"),
                    dictation: "popraw testy", expected: .glide(.draftT3("popraw testy"))),
            ]),
            SettingsCommandGroup(id: "recording", title: L10n.tr("settings.commands.group.recording"), systemImage: "record.circle", entries: [
                entry("start", "Rozpocznij nagrywanie", "Start recording", L10n.tr("settings.commands.detail.start"),
                      .screenStudio(.start), confirm: true),
                entry("marker", "Dodaj marker", "Add a marker",
                      L10n.tr("settings.commands.detail.marker"), .screenStudio(.marker)),
                entry("pause", "Wstrzymaj nagrywanie", "Pause recording",
                      L10n.tr("settings.commands.detail.pause"), .screenStudio(.pause)),
                entry("resume", "Wznów nagrywanie", "Resume recording",
                      L10n.tr("settings.commands.detail.resume"), .screenStudio(.resume)),
                entry("finish", "Zakończ nagrywanie", "Stop recording",
                      L10n.tr("settings.commands.detail.finish"), .screenStudio(.finish)),
                entry("status", "Status nagrywania", "Am I recording?",
                      L10n.tr("settings.commands.detail.status"), .screenStudio(.status)),
            ]),
            SettingsCommandGroup(id: "bar", title: L10n.tr("settings.commands.group.bar"), systemImage: "rectangle.bottomhalf.inset.filled", entries: [
                entry("openSettings", "Otwórz ustawienia Hyperglide", "Open Hyperglide settings",
                      L10n.tr("settings.commands.detail.open_settings"), .settings),
                entry("newConversation", "Nowy wątek", "New thread",
                      L10n.tr("settings.commands.detail.new_conversation"), .glide(.newConversation)),
                entry("startConversation", "Włącz rozmowę", "Turn on conversation mode",
                      L10n.tr("settings.commands.detail.start_conversation"), .glide(.conversation(true))),
                entry("endConversation", "Zakończ rozmowę", "Turn off conversation mode",
                      L10n.tr("settings.commands.detail.end_conversation"), .glide(.conversation(false))),
                entry("hideBar", "Ukryj pasek", "Hide the bar", L10n.tr("settings.commands.detail.hide_bar"), .glide(.hideBar)),
                entry("clearDrawings", "Wyczyść adnotacje", "Clear annotations",
                      L10n.tr("settings.commands.detail.clear_drawings"), .glide(.clearDrawings)),
                entry("help", "Pokaż komendy", "Show commands", L10n.tr("settings.commands.detail.help"), .help),
            ]),
        ]
    }

    static var allEntries: [SettingsCommandEntry] { groups.flatMap(\.entries) }
    static var targets: [SettingsCommandEntry] { allEntries + effortTargets }
    static func basicEntry(id: String) -> SettingsCommandEntry? { allEntries.first { $0.id == id } }
    static var effortTargets: [SettingsCommandEntry] {
        [
            ("low", "niski", "low"), ("medium", "średni", "medium"), ("xhigh", "bardzo wysoki", "extra high"),
            ("ultra", "ultra", "ultra"), ("persistent", "persistent", "persistent"), ("max", "maksymalny", "max")
        ].map {
            entry("effort-\($0.0)", "Ustaw poziom rozumowania na \($0.1)", "Set reasoning effort to \($0.2)",
                  L10n.tr("settings.commands.detail.effort_target"), .glide(.effort($0.0)))
        }
    }

    private static func entry(_ id: String, _ polish: String, _ english: String, _ detail: String, _ expected: LocalCommand,
                              confirm: Bool = false) -> SettingsCommandEntry {
        SettingsCommandEntry(id: id, polish: .init(polish), english: .init(english), detail: detail,
                             expected: expected, needsConfirmation: confirm)
    }
}

/// Copies a command to the clipboard and keeps a short confirmation on screen. It never runs the command.
@MainActor
final class SettingsCommandClipboard: ObservableObject {
    @Published private(set) var lastCopiedID: String?
    @Published private(set) var toast: String?

    private let write: @MainActor (String) -> Void
    private let toastDuration: Duration
    private var clearTask: Task<Void, Never>?

    init(toastDuration: Duration = .seconds(2),
         write: @escaping @MainActor (String) -> Void = SettingsCommandClipboard.writeToPasteboard) {
        self.write = write
        self.toastDuration = toastDuration
    }

    func copy(_ entry: SettingsCommandEntry, phrase: String? = nil, copyText: String? = nil) {
        let textToCopy = copyText ?? entry.copyText
        let displayPhrase = phrase ?? entry.phrase
        write(textToCopy)
        lastCopiedID = entry.id
        toast = L10n.format("settings.commands.toast.copied", displayPhrase)
        clearTask?.cancel()
        let duration = toastDuration
        clearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
            self?.lastCopiedID = nil
        }
    }

    static func writeToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// The Commands cheat sheet: grouped phrases in the interface language, a click copies one.
struct SettingsCommandsSectionView: View {
    @ObservedObject var settings: AppSettings
    var compact: Bool = false
    var onOpenSkills: (() -> Void)? = nil
    @State private var edited: CommandAlias?
    @State private var editedBuiltin: SettingsCommandEntry?
    @State private var deleting: CommandAlias?
    /// Turning a command on, or all of them back to default, that takes phrases of the user's own: asked first.
    @State private var enabling: PendingCommandChange?
    @State private var restoring: PendingCommandChange?
    @State private var sample = ""
    @StateObject private var clipboard = SettingsCommandClipboard()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        catalog
            .alert(l10n.tr("settings.commands.conflict_alert.title"), isPresented: Binding(
                get: { enabling != nil }, set: { if !$0 { enabling = nil } }
            ), presenting: enabling) { pending in
                Button(l10n.tr("settings.commands.conflict_alert.enable"), role: .destructive) {
                    if let family = pending.family { settings.enableCommand(family, removing: pending.conflicts) }
                }
                Button(l10n.tr("settings.commands.conflict_alert.keep_off"), role: .cancel) {}
            } message: { pending in
                Text(l10n.format("settings.commands.conflict_alert.message", pending.phrases))
            }
            .alert(l10n.tr("settings.commands.restore_all_alert.title"), isPresented: Binding(
                get: { restoring != nil }, set: { if !$0 { restoring = nil } }
            ), presenting: restoring) { pending in
                Button(l10n.tr("settings.commands.restore_all_alert.restore"), role: .destructive) {
                    settings.restoreDefaultCommands(removing: pending.conflicts)
                }
                Button(l10n.tr("settings.commands.delete_alert.cancel"), role: .cancel) {}
            } message: { pending in
                Text(pending.conflicts.isEmpty
                    ? l10n.tr("settings.commands.restore_all_alert.message")
                    : l10n.format("settings.commands.restore_all_alert.message_conflicts", pending.phrases))
            }
    }

    /// The switch stays off when the command's phrase now belongs to the user: the alert asks which of them to keep.
    private func setCommand(_ family: CommandFamily, enabled: Bool) {
        guard enabled else {
            settings.disableCommand(family)
            return
        }
        if !settings.enableCommand(family) {
            enabling = PendingCommandChange(family: family, conflicts: settings.conflicts(enabling: family))
        }
    }

    private var catalog: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if let onOpenSkills {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Color.uiAccent)
                                .frame(width: 28, height: 28)
                                .background(SettingsTheme.well, in: Circle())
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l10n.tr("settings.commands.skills.title"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SettingsTheme.ink)
                                Text(l10n.tr("settings.commands.skills.subtitle"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Button(l10n.tr("settings.commands.skills.open"), action: onOpenSkills)
                                .buttonStyle(.bordered)
                                .fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l10n.tr("settings.commands.skills.title"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(SettingsTheme.ink)
                                Text(l10n.tr("settings.commands.skills.subtitle"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SettingsTheme.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button(l10n.tr("settings.commands.skills.open"), action: onOpenSkills)
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SettingsCardBackground())
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(l10n.tr("settings.commands.my_commands")).font(.headline)
                        Spacer()
                        Button(l10n.tr("settings.commands.add"), systemImage: "plus") { edited = CommandAlias() }
                    }
                    ForEach(settings.additionalAliases) { alias in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(alias.displayPhrase).fontWeight(.medium)
                                Text(alias.title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            Button { edited = alias } label: { Image(systemName: "pencil") }
                                .help(l10n.tr("settings.commands.edit.help")).accessibilityLabel(l10n.format("settings.commands.edit.a11y", alias.phrase))
                            Button { deleting = alias } label: { Image(systemName: "trash") }
                                .help(l10n.tr("settings.commands.delete.help")).accessibilityLabel(l10n.format("settings.commands.delete.a11y", alias.phrase))
                        }.padding(.vertical, 3)
                    }
                    TextField(l10n.tr("settings.commands.test_placeholder"), text: $sample)
                        .textFieldStyle(.roundedBorder)
                    Text(sample.isEmpty ? l10n.tr("settings.commands.test_hint")
                                        : settings.commandPreview(for: sample))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(14).background(SettingsCardBackground())
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(l10n.tr("settings.commands.interpret.toggle"), isOn: $settings.modelInterpretsCommands)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(Color.uiAccent)
                        .accessibilityHint(l10n.tr("settings.commands.interpret.detail"))
                    Text(l10n.tr("settings.commands.interpret.detail"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).background(SettingsCardBackground())
                ForEach(SettingsCommandCatalog.groups) { group in
                    SettingsCommandGroupCard(
                        settings: settings,
                        group: group,
                        compact: compact,
                        clipboard: clipboard,
                        editBuiltin: { editedBuiltin = $0 },
                        restoreBuiltin: { settings.restoreBuiltinCommand(targetID: $0.id) },
                        setEnabled: { setCommand($0, enabled: $1) },
                        addAlias: { edited = CommandAlias(targetID: $0.id) }
                    )
                }
                if settings.hasChangedBuiltins {
                    Button(l10n.tr("settings.commands.restore_all"), systemImage: "arrow.uturn.backward") {
                        restoring = PendingCommandChange(family: nil, conflicts: settings.conflictsRestoringDefaults())
                    }
                    .help(l10n.tr("settings.commands.restore_all.help"))
                }
                Text(l10n.tr("settings.commands.footer"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, compact ? 16 : 26)
            .padding(.top, 6)
            .padding(.bottom, 56)
        }
        .scrollIndicators(.automatic)
        .sheet(item: $edited) { alias in
            CommandAliasEditor(settings: settings, alias: alias)
        }
        .sheet(item: $editedBuiltin) { entry in
            BuiltinCommandPhraseEditor(settings: settings, entry: entry)
        }
        .alert(l10n.tr("settings.commands.delete_alert.title"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { alias in
            Button(l10n.tr("settings.commands.delete_alert.delete"), role: .destructive) { settings.commandAliases.removeAll { $0.id == alias.id } }
            Button(l10n.tr("settings.commands.delete_alert.cancel"), role: .cancel) {}
        } message: { alias in Text(alias.phrase) }
        .overlay(alignment: .bottom) {
            if let toast = clipboard.toast {
                SettingsCopyToast(text: toast)
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : SettingsTheme.selectionSpring, value: clipboard.toast)
    }
}

/// A change that removes `conflicts`, exactly the phrases the user was shown. `family` is nil for all the commands.
private struct PendingCommandChange {
    let family: CommandFamily?
    let conflicts: [CommandAlias]

    var phrases: String { conflicts.map(\.displayPhrase).joined(separator: ", ") }
}

private struct SettingsCommandGroupCard: View {
    @ObservedObject var settings: AppSettings
    let group: SettingsCommandGroup
    let compact: Bool
    @ObservedObject var clipboard: SettingsCommandClipboard
    let editBuiltin: (SettingsCommandEntry) -> Void
    let restoreBuiltin: (SettingsCommandEntry) -> Void
    let setEnabled: (CommandFamily, Bool) -> Void
    let addAlias: (SettingsCommandEntry) -> Void

    @State private var hoveredID: String?
    @Namespace private var hoverSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: group.systemImage)
                    .font(.system(size: 10.5, weight: .medium))
                Text(group.title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.8)
            }
            .foregroundStyle(SettingsTheme.inkSecondary)
            .padding(.horizontal, 6)

            VStack(spacing: 2) {
                ForEach(group.variants) { variants in
                    commandRows(variants)
                }
            }
            .padding(5)
            .background(SettingsCardBackground())
        }
    }

    /// One command: its only phrase with the switch beside it, or a heading with the switch above its phrases.
    private func commandRows(_ variants: SettingsCommandVariants) -> some View {
        let isOff = settings.disabledCommands.contains(variants.family)
        let hasHeading = variants.entries.count > 1
        return VStack(alignment: .leading, spacing: 2) {
            if hasHeading {
                HStack(spacing: 7) {
                    Text(variants.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isOff ? SettingsTheme.inkTertiary : SettingsTheme.inkSecondary)
                    if isOff {
                        SettingsBadgePill(text: l10n.tr("settings.commands.off_badge"))
                    }
                    Spacer(minLength: 4)
                    commandSwitch(variants, isOff: isOff)
                }
                .padding(.horizontal, Self.rowInset)
                .padding(.top, 6)
                // About the whole command: under its name, not under its last phrase.
                if isOff { conflictLabel(variants.family) }
            }
            ForEach(variants.entries) { entry in
                HStack(spacing: 2) {
                    entryControls(entry, isOff: isOff, showsOffBadge: isOff && !hasHeading)
                    if !hasHeading { commandSwitch(variants, isOff: isOff) }
                }
                .padding(.trailing, Self.rowInset)
            }
            if isOff && !hasHeading { conflictLabel(variants.family) }
        }
    }

    @ViewBuilder
    private func conflictLabel(_ family: CommandFamily) -> some View {
        let conflicts = settings.conflicts(enabling: family)
        if !conflicts.isEmpty {
            Text(l10n.format("settings.commands.conflict", conflicts.map(\.displayPhrase).joined(separator: ", ")))
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsBadgeTone.warning.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Self.rowInset)
                .padding(.bottom, 6)
        }
    }

    private static let switchWidth: CGFloat = 34
    /// The margin of the text on the left, and of the switches and buttons on the right.
    private static let rowInset: CGFloat = 11

    @ViewBuilder
    private func commandSwitch(_ variants: SettingsCommandVariants, isOff: Bool) -> some View {
        let family = variants.family
        if family.canBeDisabled {
            Toggle(variants.title, isOn: Binding(
                get: { !settings.disabledCommands.contains(family) },
                set: { setEnabled(family, $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .tint(Color.uiAccent)
            .frame(width: Self.switchWidth, alignment: .trailing)
            .help(l10n.tr(isOff ? "settings.commands.turn_on.help" : "settings.commands.turn_off.help"))
            .accessibilityLabel(l10n.format("settings.commands.switch.a11y", variants.title))
        } else {
            Image(systemName: "lock.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(SettingsTheme.inkTertiary)
                .frame(width: Self.switchWidth, height: 24, alignment: .trailing)
                .help(l10n.tr("settings.commands.always_on.help"))
                .accessibilityLabel(l10n.format("settings.commands.always_on.a11y", variants.title))
        }
    }

    @ViewBuilder
    private func entryControls(_ entry: SettingsCommandEntry, isOff: Bool, showsOffBadge: Bool) -> some View {
        let replacement = settings.builtinReplacement(for: entry.id)
        row(entry, replacement: replacement, isOff: isOff, showsOffBadge: showsOffBadge)
        if entry.family?.canBeDisabled == false {
            Color.clear.frame(width: 24, height: 24) // What stops something keeps its phrase; the lock says why.
        } else {
            Button { editBuiltin(entry) } label: {
                Image(systemName: "pencil").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(replacement != nil ? Color.uiAccent : .secondary)
            .disabled(isOff) // A command that is off keeps its phrase until it is turned on again.
            .help(l10n.tr("settings.commands.edit_builtin.help"))
            .accessibilityLabel(l10n.format("settings.commands.edit_builtin.a11y", entry.phrase))
        }
        if replacement != nil {
            Button { restoreBuiltin(entry) } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(l10n.tr("settings.commands.restore_builtin.help"))
            .accessibilityLabel(l10n.format("settings.commands.restore_builtin.a11y", entry.phrase))
        }
        Button { addAlias(entry) } label: {
            Image(systemName: "plus.circle").frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(l10n.tr("settings.commands.add_custom_help"))
        .accessibilityLabel(l10n.format("settings.commands.add_custom_a11y", entry.phrase))
    }

    private func row(_ entry: SettingsCommandEntry, replacement: CommandAlias?, isOff: Bool,
                     showsOffBadge: Bool) -> some View {
        let copied = clipboard.lastCopiedID == entry.id
        let hovered = hoveredID == entry.id
        let activePhrase = replacement?.displayPhrase ?? entry.phrase
        let activeCopyText = replacement?.copyText ?? entry.copyText
        let isCustomized = replacement != nil
        let name = isCustomized
            ? "\(activePhrase), \(l10n.tr("settings.commands.custom_badge")), \(l10n.format("settings.commands.default_phrase_caption", entry.phrase))"
            : entry.phrase
        return Button { clipboard.copy(entry, phrase: activePhrase, copyText: activeCopyText) } label: {
            HStack(alignment: compact ? .top : .center, spacing: 10) {
                if compact {
                    VStack(alignment: .leading, spacing: 3) {
                        phraseLabel(entry, activePhrase: activePhrase, isCustomized: isCustomized,
                                    isOff: isOff, showsOffBadge: showsOffBadge)
                        if isCustomized {
                            defaultPhraseCaption(entry)
                        }
                        detailLabel(entry)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        phraseLabel(entry, activePhrase: activePhrase, isCustomized: isCustomized,
                                    isOff: isOff, showsOffBadge: showsOffBadge)
                        if isCustomized {
                            defaultPhraseCaption(entry)
                        }
                    }
                    Spacer(minLength: 12)
                    detailLabel(entry)
                }
                if compact { Spacer(minLength: 6) }
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? Color.green : SettingsTheme.inkTertiary)
                    .opacity(copied || hovered ? 1 : 0)
                    .frame(width: 16)
            }
            .padding(.horizontal, Self.rowInset)
            .padding(.vertical, compact ? 8 : 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if hovered {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(SettingsTheme.rowHover)
                        .matchedGeometryEffect(id: "hover", in: hoverSpace)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SettingsTheme.hoverSpring) {
                if inside { hoveredID = entry.id } else if hoveredID == entry.id { hoveredID = nil }
            }
        }
        .help(l10n.format("settings.commands.copy_help", activeCopyText.trimmingCharacters(in: .whitespaces)))
        .accessibilityLabel(isOff ? "\(name), \(l10n.tr("settings.commands.off_badge"))" : name)
        .accessibilityHint(isCustomized
            ? l10n.format("settings.commands.custom_copy_a11y_hint", entry.phrase, entry.detail)
            : l10n.format("settings.commands.copy_a11y_hint", entry.detail))
    }

    @ViewBuilder
    private func phraseLabel(_ entry: SettingsCommandEntry, activePhrase: String, isCustomized: Bool, isOff: Bool,
                             showsOffBadge: Bool) -> some View {
        let hasBadges = isCustomized || entry.needsConfirmation || showsOffBadge
        let ink = isOff ? SettingsTheme.inkTertiary : SettingsTheme.ink
        if compact && hasBadges {
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.format("settings.commands.quoted_phrase", activePhrase))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if showsOffBadge {
                        SettingsBadgePill(text: l10n.tr("settings.commands.off_badge"))
                    }
                    if isCustomized {
                        SettingsBadgePill(text: l10n.tr("settings.commands.custom_badge"), tone: .accent)
                    }
                    if entry.needsConfirmation {
                        SettingsBadgePill(text: l10n.tr("settings.commands.confirmation_badge"), tone: .accent)
                    }
                }
            }
        } else {
            HStack(spacing: 7) {
                Text(l10n.format("settings.commands.quoted_phrase", activePhrase))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ink)
                    .fixedSize(horizontal: false, vertical: true)
                if showsOffBadge {
                    SettingsBadgePill(text: l10n.tr("settings.commands.off_badge"))
                }
                if isCustomized {
                    SettingsBadgePill(text: l10n.tr("settings.commands.custom_badge"), tone: .accent)
                }
                if entry.needsConfirmation {
                    SettingsBadgePill(text: l10n.tr("settings.commands.confirmation_badge"), tone: .accent)
                }
            }
        }
    }

    private func defaultPhraseCaption(_ entry: SettingsCommandEntry) -> some View {
        Text(l10n.format("settings.commands.default_phrase_caption", entry.phrase))
            .font(.system(size: 10.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func detailLabel(_ entry: SettingsCommandEntry) -> some View {
        Text(entry.detail)
            .font(.system(size: 11.5))
            .foregroundStyle(SettingsTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct BuiltinCommandPhraseEditor: View {
    @ObservedObject var settings: AppSettings
    let entry: SettingsCommandEntry
    @State private var phrase: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = AppLocalization.shared

    init(settings: AppSettings, entry: SettingsCommandEntry) {
        self.settings = settings
        self.entry = entry
        let existing = settings.builtinReplacement(for: entry.id)
        _phrase = State(initialValue: existing?.phrase ?? "")
    }

    private var existingReplacement: CommandAlias? {
        settings.builtinReplacement(for: entry.id)
    }

    private var candidate: CommandAlias {
        CommandAlias(
            id: existingReplacement?.id ?? UUID(),
            phrase: phrase,
            targetID: entry.id,
            instruction: "",
            replacesBuiltin: true
        )
    }

    var body: some View {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let problem = settings.problem(for: candidate)
        let preview = settings.builtinReplacementPreview(for: candidate)
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.tr("settings.commands.builtin_editor.title"))
                .font(.title2.bold())
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(entry.detail)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(SettingsTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if entry.needsConfirmation {
                        SettingsBadgePill(text: l10n.tr("settings.commands.confirmation_badge"), tone: .accent)
                    }
                }
                Text(l10n.format("settings.commands.builtin_editor.default_phrase", entry.phrase))
                    .font(.caption)
                    .foregroundStyle(SettingsTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(SettingsTheme.well)
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsTheme.hairline))
            )
            TextField(l10n.tr("settings.alias.phrase_placeholder"), text: $phrase)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(l10n.tr("settings.commands.builtin_editor.phrase_a11y"))
            if let preview {
                Text(preview)
                    .font(.callout)
                    .foregroundStyle(SettingsTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let problem, !trimmed.isEmpty {
                SettingsFieldError(problem)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.format("settings.commands.builtin_editor.scope_note", entry.phrase))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.needsConfirmation {
                    Text(l10n.tr("settings.alias.confirm_note"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if entry.acceptsText {
                    Text(l10n.tr("settings.alias.tail_note"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                if existingReplacement != nil {
                    Button(l10n.tr("settings.commands.restore_builtin.action")) {
                        settings.restoreBuiltinCommand(targetID: entry.id)
                        dismiss()
                    }
                    .help(l10n.tr("settings.commands.restore_builtin.help"))
                    .accessibilityLabel(l10n.format("settings.commands.restore_builtin.a11y", entry.phrase))
                }
                Spacer()
                Button(l10n.tr("settings.alias.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(l10n.tr("settings.alias.save")) {
                    if settings.setBuiltinPhrase(phrase, for: entry.id) {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 430)
        .preferredColorScheme(.dark)
    }
}

struct CommandAliasEditor: View {
    @ObservedObject var settings: AppSettings
    @State var alias: CommandAlias
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        let problem = settings.problem(for: alias)
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n.tr(settings.commandAliases.contains { $0.id == alias.id } ? "settings.alias.edit_title" : "settings.alias.new_title"))
                .font(.title2.bold())
            TextField(l10n.tr("settings.alias.phrase_placeholder"), text: $alias.phrase).textFieldStyle(.roundedBorder)
            Picker(l10n.tr("settings.alias.action_picker"), selection: $alias.targetID) {
                Text(l10n.tr("settings.alias.custom_assistant")).tag(CommandAlias.agent)
                Divider()
                ForEach(SettingsCommandCatalog.groups) { group in
                    Section(group.title) {
                        ForEach(group.entries) { entry in Text(entry.phrase).tag(entry.id) }
                    }
                }
                Section(l10n.tr("settings.commands.detail.effort_target")) {
                    ForEach(SettingsCommandCatalog.effortTargets) { entry in Text(entry.phrase).tag(entry.id) }
                }
            }
            if alias.targetID == CommandAlias.agent {
                TextField(l10n.tr("settings.alias.instruction_placeholder"), text: $alias.instruction, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...5)
                Text(l10n.tr("settings.alias.instruction_note"))
                    .font(.callout).foregroundStyle(.secondary)
            } else if let target = alias.target {
                let isOff = target.family.map { settings.disabledCommands.contains($0) } == true
                Text(target.detail).fixedSize(horizontal: false, vertical: true)
                if target.needsConfirmation || alias.acceptsText || !isOff {
                    Text(l10n.tr(target.needsConfirmation ? "settings.alias.confirm_note"
                         : alias.acceptsText ? "settings.alias.tail_note"
                         : "settings.alias.whole_note"))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if isOff {
                    Text(l10n.tr("settings.alias.target_off_note"))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let problem, !alias.phrase.isEmpty {
                SettingsFieldError(problem)
            }
            HStack {
                Spacer()
                Button(l10n.tr("settings.alias.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l10n.tr("settings.alias.save")) { settings.saveAlias(alias); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 430).preferredColorScheme(.dark)
    }
}

private struct SettingsCopyToast: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
            Text(text)
                .foregroundStyle(SettingsTheme.ink)
                .lineLimit(1)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            Capsule(style: .continuous)
                .fill(SettingsTheme.elevated)
                .overlay(Capsule(style: .continuous).strokeBorder(SettingsTheme.hairline))
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        )
        .accessibilityElement(children: .combine)
    }
}
