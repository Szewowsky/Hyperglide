import Foundation

/// Requests simple enough to run without asking the model: "open Safari", "scroll down", "new tab".
/// They still go through the risk gate and the executor's own checks. Anything this grammar doesn't
/// recognize exactly, or an `open` that fails, goes to the model as usual.
///
/// Shortcuts depend on the app in front: ⌘R is Reload in a browser but Reply in Mail and Run in Xcode,
/// ⌘T is a new tab in a browser but the Fonts panel in Mail, and ⌘W closes the whole window in an app
/// without tabs. Those go to the model unless the frontmost app is one where they mean what was asked.
public enum InstantCommands {

    /// The commands for `instruction`, or nil when it needs the model.
    /// - Parameters:
    ///   - frontmostBundleID: The app that will get the keys (nil when unknown: app-specific
    ///     shortcuts then go to the model).
    ///   - frontIsSelf: Glide itself is in front (after Settings): every key shortcut would land in its
    ///     own windows ("paste" into a Settings field), so they all go to the model, which hands activation
    ///     back first. Scrolls and `open` stay instant.
    ///   - lastScroll: The last instant scroll and when it ran, for "again" / "more".
    ///   - tolerant: Also reads Polish command words written as they sound (`HeardSpelling`). Off, only the words as
    ///     written count: the user's own phrases are checked against those.
    public static func actions(for instruction: String, frontmostBundleID: String? = nil, frontIsSelf: Bool = false,
                               lastScroll: (at: Date, dy: Int)? = nil, now: Date = Date(),
                               tolerant: Bool = false) -> [Action]? {
        func read(_ text: String) -> [Action]? {
            actionsAsWritten(for: text, frontmostBundleID: frontmostBundleID, frontIsSelf: frontIsSelf,
                             lastScroll: lastScroll, now: now)
        }
        if let actions = read(instruction) { return actions }
        guard tolerant, HeardSpelling.isPlain(instruction), let corrected = HeardSpelling.corrected(instruction),
              let actions = read(corrected) else { return nil }
        guard case .open(let target)? = actions.first else { return actions }
        // Only the verb is corrected. The app's name stays as it was said and passes the same checks.
        let said = normalized(instruction).split(separator: " ")
        guard said.count == normalized(corrected).split(separator: " ").count else { return nil }
        let name = said.suffix(target.split(separator: " ").count).joined(separator: " ")
        return open("open \(name)", original: instruction).map { [$0] }
    }

    private static func actionsAsWritten(for instruction: String, frontmostBundleID: String?, frontIsSelf: Bool,
                                         lastScroll: (at: Date, dy: Int)?, now: Date) -> [Action]? {
        let text = normalized(instruction)
        guard !text.isEmpty, text.count <= 60 else { return nil }
        if frontIsSelf, globalShortcuts[text] != nil || tabShortcuts[text] != nil || browserShortcuts[text] != nil {
            return nil
        }
        if let keys = globalShortcuts[text] { return [.key([keys])] }
        // A gated phrase never falls through to `open` or `scroll` ("new tab" in Mail is not "open tab").
        if let keys = tabShortcuts[text] {
            return frontmostBundleID.map(KnownApps.tabbedBundleIDs.contains) == true ? [.key([keys])] : nil
        }
        if let keys = browserShortcuts[text] {
            return frontmostBundleID.map(KnownApps.browserBundleIDs.contains) == true ? [.key([keys])] : nil
        }
        if let repeated = repeatScroll(text, lastScroll: lastScroll, now: now) { return [repeated] }
        if let scroll = scroll(text) { return [scroll] }
        if let open = open(text, original: instruction) { return [open] }
        return nil
    }

    // MARK: Grammar

    /// Shortcuts that mean the same in nearly every Mac app.
    static let globalShortcuts: [String: KeyCombo] = [
        "new window": KeyCombo(modifiers: [.command], key: "n"),
        "open a new window": KeyCombo(modifiers: [.command], key: "n"),
        "nowe okno": KeyCombo(modifiers: [.command], key: "n"),
        "otworz nowe okno": KeyCombo(modifiers: [.command], key: "n"),
        "undo": KeyCombo(modifiers: [.command], key: "z"),
        "cofnij": KeyCombo(modifiers: [.command], key: "z"),
        "cofnij to": KeyCombo(modifiers: [.command], key: "z"),
        "cofnac": KeyCombo(modifiers: [.command], key: "z"),
        "redo": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "ponow": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "ponow to": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "ponowic": KeyCombo(modifiers: [.command, .shift], key: "z"),
        "copy": KeyCombo(modifiers: [.command], key: "c"),
        "copy that": KeyCombo(modifiers: [.command], key: "c"),
        "kopiuj": KeyCombo(modifiers: [.command], key: "c"),
        "kopiuj to": KeyCombo(modifiers: [.command], key: "c"),
        "skopiuj": KeyCombo(modifiers: [.command], key: "c"),
        "skopiuj to": KeyCombo(modifiers: [.command], key: "c"),
        "skopiowac": KeyCombo(modifiers: [.command], key: "c"),
        "paste": KeyCombo(modifiers: [.command], key: "v"),
        "paste it": KeyCombo(modifiers: [.command], key: "v"),
        "wklej": KeyCombo(modifiers: [.command], key: "v"),
        "wklej to": KeyCombo(modifiers: [.command], key: "v"),
        "wkleic": KeyCombo(modifiers: [.command], key: "v"),
        "select all": KeyCombo(modifiers: [.command], key: "a"),
        "zaznacz wszystko": KeyCombo(modifiers: [.command], key: "a"),
        "zaznacz calosc": KeyCombo(modifiers: [.command], key: "a"),
        "zaznaczyc wszystko": KeyCombo(modifiers: [.command], key: "a"),
        "save": KeyCombo(modifiers: [.command], key: "s"),
        "save it": KeyCombo(modifiers: [.command], key: "s"),
        "zapisz": KeyCombo(modifiers: [.command], key: "s"),
        "zapisac": KeyCombo(modifiers: [.command], key: "s"),
        "find": KeyCombo(modifiers: [.command], key: "f"),
        "znajdz": KeyCombo(modifiers: [.command], key: "f"),
        "szukaj": KeyCombo(modifiers: [.command], key: "f"),
        "wyszukaj": KeyCombo(modifiers: [.command], key: "f"),
        "znalezc": KeyCombo(modifiers: [.command], key: "f"),
        "zoom in": KeyCombo(modifiers: [.command], key: "="),
        "powieksz": KeyCombo(modifiers: [.command], key: "="),
        "przybliz": KeyCombo(modifiers: [.command], key: "="),
        "powieksz widok": KeyCombo(modifiers: [.command], key: "="),
        "przybliz widok": KeyCombo(modifiers: [.command], key: "="),
        "powiekszyc": KeyCombo(modifiers: [.command], key: "="),
        "przyblizyc": KeyCombo(modifiers: [.command], key: "="),
        "zoom out": KeyCombo(modifiers: [.command], key: "-"),
        "pomniejsz": KeyCombo(modifiers: [.command], key: "-"),
        "oddal": KeyCombo(modifiers: [.command], key: "-"),
        "pomniejsz widok": KeyCombo(modifiers: [.command], key: "-"),
        "oddal widok": KeyCombo(modifiers: [.command], key: "-"),
        "pomniejszyc": KeyCombo(modifiers: [.command], key: "-"),
        "oddalic": KeyCombo(modifiers: [.command], key: "-"),
    ]

    /// Tab shortcuts, only for apps with tabs (`KnownApps.tabbedBundleIDs`).
    static let tabShortcuts: [String: KeyCombo] = [
        "new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open a new tab": KeyCombo(modifiers: [.command], key: "t"),
        "open new tab": KeyCombo(modifiers: [.command], key: "t"),
        "nowa karta": KeyCombo(modifiers: [.command], key: "t"),
        "otworz nowa karte": KeyCombo(modifiers: [.command], key: "t"),
        "otworz karte": KeyCombo(modifiers: [.command], key: "t"),
        "otworzyc nowa karte": KeyCombo(modifiers: [.command], key: "t"),
        "nowa zakladka": KeyCombo(modifiers: [.command], key: "t"),
        "otworz nowa zakladke": KeyCombo(modifiers: [.command], key: "t"),
        "close tab": KeyCombo(modifiers: [.command], key: "w"),
        "close this tab": KeyCombo(modifiers: [.command], key: "w"),
        "close the tab": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij ta karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij te karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij obecna karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij biezaca karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij aktywna karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknac karte": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij zakladke": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij ta zakladke": KeyCombo(modifiers: [.command], key: "w"),
        "zamknij te zakladke": KeyCombo(modifiers: [.command], key: "w"),
        "reopen closed tab": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "otworz ponownie zamknieta karte": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "przywroc zamknieta karte": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "przywroc karte": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "otworz zamknieta karte": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "cofnij zamkniecie karty": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "przywroc zamknieta zakladke": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "przywroc zakladke": KeyCombo(modifiers: [.command, .shift], key: "t"),
        "next tab": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "nastepna karta": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "kolejna karta": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "przelacz na nastepna karte": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "przejdz do nastepnej karty": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "nastepna zakladka": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "kolejna zakladka": KeyCombo(modifiers: [.command, .shift], key: "]"),
        "previous tab": KeyCombo(modifiers: [.command, .shift], key: "["),
        "poprzednia karta": KeyCombo(modifiers: [.command, .shift], key: "["),
        "wczesniejsza karta": KeyCombo(modifiers: [.command, .shift], key: "["),
        "przelacz na poprzednia karte": KeyCombo(modifiers: [.command, .shift], key: "["),
        "przejdz do poprzedniej karty": KeyCombo(modifiers: [.command, .shift], key: "["),
        "poprzednia zakladka": KeyCombo(modifiers: [.command, .shift], key: "["),
    ]

    /// Browser shortcuts, only for browsers (`KnownApps.browserBundleIDs`).
    static let browserShortcuts: [String: KeyCombo] = [
        "reload": KeyCombo(modifiers: [.command], key: "r"),
        "reload the page": KeyCombo(modifiers: [.command], key: "r"),
        "refresh": KeyCombo(modifiers: [.command], key: "r"),
        "refresh the page": KeyCombo(modifiers: [.command], key: "r"),
        "odswiez": KeyCombo(modifiers: [.command], key: "r"),
        "odswiez strone": KeyCombo(modifiers: [.command], key: "r"),
        "odswiezyc": KeyCombo(modifiers: [.command], key: "r"),
        "odswiezyc strone": KeyCombo(modifiers: [.command], key: "r"),
        "przeladuj": KeyCombo(modifiers: [.command], key: "r"),
        "przeladuj strone": KeyCombo(modifiers: [.command], key: "r"),
        "przeladowac": KeyCombo(modifiers: [.command], key: "r"),
        "przeladowac strone": KeyCombo(modifiers: [.command], key: "r"),
        "go back": KeyCombo(modifiers: [.command], key: "["),
        "wroc": KeyCombo(modifiers: [.command], key: "["),
        "wstecz": KeyCombo(modifiers: [.command], key: "["),
        "cofnij strone": KeyCombo(modifiers: [.command], key: "["),
        "poprzednia strona": KeyCombo(modifiers: [.command], key: "["),
        "wroc do poprzedniej strony": KeyCombo(modifiers: [.command], key: "["),
        "go forward": KeyCombo(modifiers: [.command], key: "]"),
        "do przodu": KeyCombo(modifiers: [.command], key: "]"),
        "naprzod": KeyCombo(modifiers: [.command], key: "]"),
        "nastepna strona": KeyCombo(modifiers: [.command], key: "]"),
        "przejdz dalej": KeyCombo(modifiers: [.command], key: "]"),
        "idz dalej": KeyCombo(modifiers: [.command], key: "]"),
    ]

    /// How long after an instant scroll "again" or "more" repeats it.
    static let repeatScrollWindow: TimeInterval = 15

    /// "again" / "more" repeat the last instant scroll, "a little more" by half, shortly after it.
    private static func repeatScroll(_ text: String, lastScroll: (at: Date, dy: Int)?, now: Date) -> Action? {
        guard let lastScroll, lastScroll.dy != 0, now.timeIntervalSince(lastScroll.at) <= repeatScrollWindow else { return nil }
        switch text {
        case "again", "more", "jeszcze", "jeszcze raz", "wiecej":
            return .scroll(nil, dx: 0, dy: lastScroll.dy)
        case "a little more", "a bit more", "troche wiecej", "jeszcze troche", "odrobine wiecej", "lekko wiecej":
            let half = lastScroll.dy / 2
            return .scroll(nil, dx: 0, dy: half == 0 ? lastScroll.dy.signum() : half)
        default: return nil
        }
    }

    /// Lines in a "page down".
    static let pageLines = 25

    static let scrollCommands: [String: Action] = {
        var map: [String: Action] = [:]
        let enAmounts: [String: Int] = ["": 5, " a bit": 2, " a little": 2, " a lot": 15, " more": 5, " a page": pageLines]
        for (direction, sign) in [("down", 1), ("up", -1)] {
            map["page \(direction)"] = .scroll(nil, dx: 0, dy: sign * pageLines)
            for (suffix, lines) in enAmounts {
                map["scroll \(direction)\(suffix)"] = .scroll(nil, dx: 0, dy: sign * lines)
            }
        }

        let plDirections: [(phrases: [String], bareDir: String, extraVerbs: [String], sign: Int)] = [
            (["w dol", "na dol", "do dolu"], "dol", ["zjedz"], 1),
            (["w gore", "do gory", "na gore"], "gore", [], -1),
        ]
        let plModifiers: [([String], Int, Bool)] = [
            (["troche", "odrobine", "kawalek", "lekko"], 2, true),
            (["mocno", "duzo", "bardzo", "szybko"], 15, true),
            (["dalej", "wiecej", "jeszcze"], 5, false),
        ]
        for entry in plDirections {
            let base = Action.scroll(nil, dx: 0, dy: entry.sign * 5)
            let page = Action.scroll(nil, dx: 0, dy: entry.sign * pageLines)
            let verbs = ["przewin", "przewinac"] + entry.extraVerbs
            for dir in entry.phrases {
                map[dir] = base
                for verb in verbs {
                    map["\(verb) \(dir)"] = base
                }
                for (mods, lines, allowBare) in plModifiers {
                    let action = Action.scroll(nil, dx: 0, dy: entry.sign * lines)
                    for mod in mods {
                        if allowBare { map["\(mod) \(dir)"] = action }
                        map["przewin \(mod) \(dir)"] = action
                        map["przewinac \(mod) \(dir)"] = action
                        map["przewin \(dir) \(mod)"] = action
                    }
                }
                map["strona \(dir)"] = page
                map["strone \(dir)"] = page
                map["przewin strone \(dir)"] = page
                map["przewin o strone \(dir)"] = page
            }
            map["przewin \(entry.bareDir)"] = base
        }
        return map
    }()

    private static func scroll(_ text: String) -> Action? {
        scrollCommands[text]
    }

    private static let addressOnlyOpenVerbs: Set<String> = [
        "go to ",
        "przejdz do ", "przejdz na ", "przejsc do ", "przejsc na ",
        "idz do ", "idz na ",
        "wejdz na ", "wejdz do ", "wejsc na ", "wejsc do ",
        "otworz strone ", "otworzyc strone ",
    ]

    private static let openVerbs: [String] = [
        "open ", "launch ", "start ", "switch to ", "go to ", "open up ",
        "otworz ", "otworzyc ", "otworz aplikacje ", "otworzyc aplikacje ",
        "uruchom ", "uruchomic ", "uruchom aplikacje ", "uruchomic aplikacje ",
        "wlacz ", "wlaczyc ", "wlacz aplikacje ", "wlaczyc aplikacje ",
        "odpal ", "odpalic ",
        "przelacz na ", "przelaczyc na ", "przelacz do ", "przelaczyc do ",
        "przelacz sie na ", "przelaczyc sie na ",
        "przejdz do ", "przejdz na ", "przejsc do ", "przejsc na ",
        "idz do ", "idz na ",
        "wejdz na ", "wejdz do ", "wejsc na ", "wejsc do ",
        "otworz strone ", "otworzyc strone ",
    ]

    private static let blockedOpenWords: Set<Substring> = [
        // English
        "the", "my", "a", "an", "this", "that", "it", "new", "and", "then", "in", "on",
        "with", "for", "to", "from", "of", "all", "last", "latest", "first", "next",
        "previous", "settings", "preferences", "file", "folder", "tab", "window", "email",
        "message", "link", "page", "document",
        // Polish pronouns, determiners, ordinals, conjunctions, prepositions, generic UI nouns
        "ten", "ta", "te", "to", "tym", "tej", "tego", "moj", "moja", "moje", "moim", "mojej", "mojego",
        "twoj", "twoja", "twoje", "nasz", "nasza", "nasze", "jakis", "jakas", "jakies",
        "nowy", "nowa", "nowe", "nowego", "nowej",
        "ostatni", "ostatnia", "ostatnie", "ostatniego", "ostatniej",
        "pierwszy", "pierwsza", "pierwsze", "pierwszego", "pierwszej",
        "nastepny", "nastepna", "nastepne", "nastepnego", "nastepnej",
        "kolejny", "kolejna", "kolejne", "kolejnego", "kolejnej",
        "poprzedni", "poprzednia", "poprzednie", "poprzedniego", "poprzedniej",
        "wszystkie", "wszystkich", "wszystko",
        "i", "oraz", "lub", "albo", "a", "ale", "potem", "nastepnie",
        "w", "we", "na", "z", "ze", "dla", "do", "od", "po", "o", "u", "nad", "pod", "przed", "przez", "bez", "za",
        "czy", "jak", "gdzie", "kiedy",
        "ustawienia", "ustawien", "ustawienie", "preferencje", "preferencji",
        "plik", "pliki", "pliku", "plikow", "folder", "foldery", "folderu", "folderow", "katalog", "katalogu",
        "karta", "karte", "karty", "kart", "zakladka", "zakladke", "zakladki",
        "okno", "okna", "okien", "email", "emaile", "emaila", "e-mail", "maila", "maile",
        "wiadomosc", "link", "linki", "linka", "linkow", "strona", "strone", "strony", "stron",
        "dokument", "dokumenty", "dokumentu", "dokumentow", "efekt", "efekty", "efektow", "tryb", "trybu",
        // Negations: "otwórz nie Safari" or "open Safari not Chrome" is not a plain request to open something.
        "nie", "nigdy", "zamiast", "not", "never", "dont", "instead",
    ]

    /// "open Safari", "launch Notes", "switch to Slack", "go to github.com" (and Polish equivalents).
    /// Only a short name or address: "open the settings", "open Safari and search for…" or "open my last email" need the model.
    /// A file name ("raport.pdf", "README.md") needs the model too: it is not a web address to load.
    private static func open(_ text: String, original: String) -> Action? {
        guard let verb = openVerbs.filter({ text.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return nil }
        let target = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        let words = target.split(separator: " ")
        guard !target.isEmpty, words.count <= 3, !FileNameCheck.looksLikeFileName(target) else { return nil }
        let looksLikeAddress = isAddress(target)
        if addressOnlyOpenVerbs.contains(verb) && !looksLikeAddress { return nil }
        if !looksLikeAddress {
            guard words.allSatisfy({ !blockedOpenWords.contains($0) }),
                  target.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "." }) else { return nil }
        }
        // The user's own spelling (the app name's case matters for display, not for launching).
        let said = extractOriginalTarget(from: original, foldedTarget: target)
        // Anything the launcher may take for an address (“straße.digital” too) and that can't be read back as written
        // could be another site.
        if looksLikeAddress || target.contains("."), !original.contains(said) { return nil }
        return .open(said)
    }

    private static func isAddress(_ target: String) -> Bool {
        guard !target.contains(" ") else { return false }
        if target.hasPrefix("http://") || target.hasPrefix("https://") { return true }
        let parts = target.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last, (2...6).contains(tld.count), tld.allSatisfy(\.isLetter) else { return false }
        return parts.allSatisfy { !$0.isEmpty }
    }

    // MARK: Normalizing

    private static let polishFoldMap: [Character: Character] = [
        "ą": "a", "ć": "c", "ę": "e", "ł": "l", "ń": "n", "ó": "o", "ś": "s", "ź": "z", "ż": "z",
        "Ą": "a", "Ć": "c", "Ę": "e", "Ł": "l", "Ń": "n", "Ó": "o", "Ś": "s", "Ź": "z", "Ż": "z",
    ]

    private static let politePrefixes: [String] = {
        let polite = ["please, ", "please ", "can you ", "could you ", "prosze, ", "prosze ", "czy mozesz ", "mozesz "]
        let names = ProductName.spokenForms.flatMap { name in
            ["", "hey ", "hej "].flatMap { ["\($0)\(name), ", "\($0)\(name) "] }
        }
        return (polite + names).sorted { $0.count > $1.count }
    }()

    private static let politeSuffixes = [
        ", please", " please", " for me",
        ", prosze", " prosze", ", dla mnie", " dla mnie",
    ].sorted { $0.count > $1.count }

    static func normalized(_ instruction: String) -> String {
        let trimmed = stripTrailingPunctuation(instruction.trimmingCharacters(in: .whitespacesAndNewlines))
        var t = foldAndLowercase(trimmed)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        while let prefix = politePrefixes.first(where: { t.hasPrefix($0) }) {
            t.removeFirst(prefix.count)
        }
        while let suffix = politeSuffixes.first(where: { t.hasSuffix($0) }) {
            t.removeLast(suffix.count)
            t = stripTrailingPunctuation(t)
        }
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func extractOriginalTarget(from original: String, foldedTarget: String) -> String {
        var trimmed = stripTrailingPunctuation(original.trimmingCharacters(in: .whitespacesAndNewlines))
        while true {
            var removed = false
            for suffix in politeSuffixes where trimmed.count >= suffix.count {
                let tail = String(trimmed.suffix(suffix.count))
                if foldAndLowercase(tail) == suffix {
                    trimmed.removeLast(suffix.count)
                    trimmed = stripTrailingPunctuation(trimmed).trimmingCharacters(in: .whitespaces)
                    removed = true
                    break
                }
            }
            if !removed { break }
        }
        guard trimmed.count >= foldedTarget.count else { return foldedTarget }
        let candidate = String(trimmed.suffix(foldedTarget.count))
        return foldAndLowercase(candidate) == foldedTarget ? candidate : foldedTarget
    }

    private static func foldAndLowercase(_ s: String) -> String {
        var result = String()
        result.reserveCapacity(s.utf8.count)
        for ch in s {
            if let mapped = polishFoldMap[ch] {
                result.append(mapped)
            } else if ch.isASCII {
                if let ascii = ch.asciiValue, ascii >= 65 && ascii <= 90 {
                    result.append(Character(UnicodeScalar(ascii + 32)))
                } else {
                    result.append(ch)
                }
            } else {
                result.append(contentsOf: String(ch).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased())
            }
        }
        return result
    }

    private static func stripTrailingPunctuation(_ s: String) -> String {
        var t = s
        while let last = t.last, ".!?,…".contains(last) { t.removeLast() }
        return t
    }
}

/// Names like "raport.pdf", "README.md" or "main.swift": a file, not a web address, even where the
/// extension is also a top-level domain (.md, .py, .sh, .zip, .mov). The one check for instant commands
/// and `AppLauncher` (bare domains, also in the browser's current tab), so neither turns a spoken file
/// name into `https://…` and sends it to whoever owns that domain. An explicit scheme
/// (`https://readme.md`), a `host:port`, a path (`/…`, `~/…`) and a file in a URL path
/// (`github.com/x/README.md`) are not file names here.
public enum FileNameCheck {
    /// Common document, code, image, media and archive extensions. Not those used mostly as domains
    /// (.ai, .io, .pl, .me, .co, .tv, .app, .dev).
    static let extensions: Set<String> = [
        // Documents and text
        "pdf", "txt", "md", "markdown", "rtf", "rtfd", "doc", "docx", "xls", "xlsx", "csv", "tsv", "ppt", "pptx",
        "key", "pages", "numbers", "pub", "odt", "ods", "odp", "epub", "log",
        // Data and configuration
        "json", "xml", "yaml", "yml", "toml", "ini", "cfg", "conf", "plist", "env", "lock", "sql", "ipynb",
        // Code
        "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "java", "kt", "cpp", "hpp", "cs", "rb", "go",
        "rs", "php", "sh", "zsh", "bash", "html", "htm", "css", "scss",
        // Images and design
        "png", "jpg", "jpeg", "gif", "heic", "webp", "svg", "tif", "tiff", "bmp", "ico", "psd", "sketch", "fig",
        // Audio, video and subtitles
        "mp3", "mp4", "mov", "m4a", "m4v", "wav", "aac", "flac", "aiff", "avi", "mkv", "webm", "srt", "vtt",
        "fcpxml", "screenstudio",
        // Archives, disk images and leftovers
        "zip", "rar", "tar", "gz", "tgz", "dmg", "pkg", "iso", "bak", "tmp",
    ]

    /// True when `target`, with no scheme, port or path in front, names a file by its extension.
    public static func looksLikeFileName(_ target: String) -> Bool {
        let text = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(":"), !text.hasPrefix("/"), !text.hasPrefix("~") else { return false }
        let host = text[..<(text.firstIndex(where: { "/?#".contains($0) }) ?? text.endIndex)]
        guard let dot = host.lastIndex(of: "."), host.index(after: dot) < host.endIndex,
              host[..<dot].contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        return extensions.contains(host[host.index(after: dot)...].lowercased())
    }
}

/// Bundle ids of apps whose shortcuts instant commands rely on.
public enum KnownApps {
    /// Browsers: ⌘R reloads, ⌘[ and ⌘] go back and forward, and ⌘L focuses the address bar. The one
    /// list for both instant commands and `AppLauncher.frontmostBrowserWithWindow` (loading pages in
    /// the current tab).
    public static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.mozilla.firefox",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen", "org.chromium.Chromium",
    ]

    /// Apps where ⌘T, ⌘W and ⇧⌘[ ] mean tabs: the browsers, Finder and the terminals.
    public static let tabbedBundleIDs: Set<String> = browserBundleIDs.union([
        "com.apple.finder", "com.apple.Terminal", "com.googlecode.iterm2",
    ])

    /// Apps where a line break runs what was typed.
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview",
        "co.zeit.hyper", "org.tabby", "com.raphaelamorim.rio", "dev.commandline.waveterm",
        "com.superlogical.rex", "dev.herdr.app",
    ]

    /// Web chats where Return sends, by exact host. An empty list means every page of the host; otherwise only
    /// these paths and what is under them.
    private static let browserChatPages: [String: [String]] = [
        "web.whatsapp.com": [], "web.telegram.org": [], "app.slack.com": [], "chat.google.com": [],
        "teams.microsoft.com": [], "teams.live.com": [], "teams.cloud.microsoft": [],
        "messenger.com": [], "www.messenger.com": [],
        "discord.com": ["/channels", "/app"],
        "facebook.com": ["/messages"], "www.facebook.com": ["/messages"],
        "messages.google.com": ["/web"],
        "mail.google.com": ["/chat"],
        "instagram.com": ["/direct"], "www.instagram.com": ["/direct"],
        "x.com": ["/messages", "/i/chat"],
        "linkedin.com": ["/messaging"], "www.linkedin.com": ["/messaging"],
    ]

    /// Whether `url` is a page of a known web chat. The host must match exactly, so a chat's address inside
    /// another host, a path or a query doesn't count.
    public static func isBrowserChat(_ url: URL) -> Bool {
        guard ["https", "http"].contains(url.scheme?.lowercased()), let host = url.host?.lowercased(),
              let paths = browserChatPages[host] else { return false }
        // Gmail keeps its address and shows the open chat after the #.
        if host == "mail.google.com", let fragment = url.fragment, fragment == "chat" || fragment.hasPrefix("chat/") { return true }
        return paths.isEmpty || paths.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
    }
}

/// Short tips about an app's quirks, shown to the model in the `<screen>` block while that app is in front.
/// Built in for common apps; `custom` (from the user's AppNotes.json, keyed by bundle id) adds to or
/// replaces them.
public enum AppNotes {
    private static let terminalNote = "Return runs the typed command: check commands before sending Return"

    public static let builtIn: [String: String] = [
        "com.apple.Safari": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "com.google.Chrome": "⌘L focuses the address bar; ⌘T opens a tab; type a URL then Return to load it",
        "company.thebrowser.Browser": "⌘L opens the command bar for URLs and search; ⌘T opens a new tab",
        "org.mozilla.firefox": "⌘L focuses the address bar; ⌘T opens a tab",
        "com.apple.finder": "⇧⌘G opens Go to Folder (type a path); to delete, select the files and press ⌘⌫ (destructive), never through a menu, which gets refused; Return renames",
        "com.apple.mail": "⌘N starts a message; ⌘R replies and ⇧⌘F forwards, each in a draft; ⇧⌘D sends it (needs confirmation); the To field takes Return between addresses",
        "com.apple.MobileSMS": "Return sends a message; ⌘N starts a new conversation",
        "com.tinyspeck.slackmacgap": "⌘K jumps to a channel or person; Return sends a message; ⇧Return adds a line break",
        "com.hnc.Discord": "⌘K jumps to a channel or server; Return sends a message",
        "com.apple.Notes": "⌘N makes a note; the first line becomes its title",
        "com.apple.iCal": "⌘N makes an event; type a natural phrase like 'Lunch tomorrow at 1pm'",
        "com.apple.reminders": "⌘N adds a reminder to the selected list",
        "com.apple.Music": "Space plays or pauses; ⌘F searches the library",
        "com.spotify.client": "Space plays or pauses; ⌘L focuses search",
        "com.apple.systempreferences": "⌘F or the sidebar search field finds a setting by name",
        "com.apple.Terminal": terminalNote,
        "com.googlecode.iterm2": terminalNote,
        "com.superlogical.rex": terminalNote,
        "dev.herdr.app": terminalNote,
        "com.microsoft.VSCode": "⇧⌘P opens the command palette; ⌘P opens a file by name",
        "com.apple.TextEdit": "⌘N makes a document; ⌘S saves",
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var customNotes: [String: String] = [:]

    /// Notes from the user, keyed by bundle id. An empty string hides a built-in note.
    public static var custom: [String: String] {
        get { lock.withLock { customNotes } }
        set { lock.withLock { customNotes = newValue } }
    }

    public static func note(forBundleID bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        let note = custom[bundleID] ?? builtIn[bundleID]
        return note?.isEmpty == false ? note : nil
    }

    /// Parses an AppNotes.json file: `{"com.apple.Safari": "…"}`. Invalid files give no notes.
    public static func parse(_ data: Data) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
