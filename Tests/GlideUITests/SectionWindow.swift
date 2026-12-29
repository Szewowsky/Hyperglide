import GlideCore

/// A made-up window with a long history and one small form with Send, Delete or Buy, and a made-up clock. It shows the rules, not
/// how any real app builds its windows. No app is started and nothing is read from the screen.
final class SectionWindow {
    typealias Section = OperationSection

    var elements: [String: Section.Element<String>] = [:]
    var silent: Set<String> = []
    /// In milliseconds; `cost` for every element that has none of its own.
    var costs: [String: UInt64] = [:]
    var cost: UInt64 = 2
    var topsCost: UInt64 = 2
    var topCost: UInt64 = 2
    /// Other windows and open menus of the app, as it lists them. Nil when it doesn't say.
    var tops: [String]? = []
    var pid: Int32 = 4242
    var top: String? = "button"
    var time: UInt64 = 5_000_000_000
    var asked: [String] = []
    /// What the last read was charged for.
    private(set) var visits = 0

    /// 13 elements are read with one attachment: the window, the page, its heading and history, the form and what is in it.
    init(_ operation: ConsentOperation, polish: Bool = true) {
        add("window", "AXWindow", in: nil, label: "Test")
        add("page", "AXWebArea", in: "window")
        add("heading", "AXHeading", in: "page", label: "Test")
        add("history", "AXList", in: "page")
        elements["history"]?.isHistory = true
        elements["history"]?.historyHasLayers = false
        for index in 0..<400 { add("old-\(index)", "AXStaticText", in: "history", value: .text("Usuń / Delete \(index)")) }
        add("form", "AXGroup", in: "page", isSection: true)
        switch operation {
        case .send:
            add("to", "AXTextField", in: "form", label: polish ? "Do" : "To", value: .text("anna@example.test"), part: .recipient)
            add("cc", "AXTextField", in: "form", label: polish ? "DW" : "Cc", value: .text("jan@example.test"), part: .recipient)
            add("subject", "AXTextField", in: "form", label: polish ? "Temat" : "Subject", value: .text("Raport"), part: .subject)
            add("message", "AXTextArea", in: "form", label: polish ? "Treść" : "Message", value: .text(Self.message), part: .content)
            add("files", "AXList", in: "form", part: .attachments)
            add("file-0", "AXStaticText", in: "files", value: .text("raport.pdf"), part: .attachment)
        case .delete:
            add("object", "AXStaticText", in: "form", value: .text("Projekt Brzoza"), part: .object)
            add("extent", "AXStaticText", in: "form", value: .text(polish ? "Projekt i 12 plików, na stałe" : "The project and 12 files, permanently"), part: .extent)
        default:
            add("payee", "AXStaticText", in: "form", value: .text("Studio Brzoza"), part: .recipient)
            add("amount", "AXStaticText", in: "form", value: .text("1 249,00"), part: .amount)
            add("currency", "AXStaticText", in: "form", value: .text("PLN"), part: .currency)
        }
        add("button", "AXButton", in: "form", label: Self.button(operation, polish: polish))
        add("icon", "AXImage", in: "button")
    }

    static let message = "Dzień dobry,\nw załączniku raport.\n\nKoniec: linia ostatnia."

    static func button(_ operation: ConsentOperation, polish: Bool) -> String {
        switch operation {
        case .send: return polish ? "Wyślij" : "Send"
        case .delete: return polish ? "Usuń" : "Delete"
        default: return polish ? "Kup" : "Buy"
        }
    }

    /// What the question has to say.
    static func shown(_ operation: ConsentOperation, polish: Bool) -> [String] {
        switch operation {
        case .send: return ["anna@example.test", "jan@example.test", "Raport", message, "raport.pdf"]
        case .delete: return ["Projekt Brzoza", polish ? "Projekt i 12 plików, na stałe" : "The project and 12 files, permanently"]
        default: return ["Studio Brzoza", "1 249,00 PLN"]
        }
    }

    /// They stand for recipients that nobody names.
    static let recipientSummaries = [
        "Anna i dwie inne osoby", "Anna oraz dwie osoby", "Anna i trzech odbiorców", "Anna and three people", "Anna & two more", "Zespół (12)",
        "Anna i jedna osoba", "Anna i dwoje", "Anna oraz 2", "Anna and 2", "Anna + dwie", "Anna plus three", "Anna i kilka osób", "Anna and several others",
        "Anna i jedenastu nowych odbiorców", "Trzej odbiorcy", "Twenty-three recipients", "Ten people", "12 członków", "5 selected contacts",
        "Zespół [12]", "Zespół (12+)", "Zespół (1 200)", "Zespół (dwanaście)", "Team (12)", "Team: 12", "Zespół (12), Anna", "Anna i in.", "Anna i 2 in.", "Anna et al.",
        "Zespo\u{0301}ł\u{00A0}(12)", "3 klientów", "12 subscribers", "Anna i dwie koleżanki", "Zespół (12 os.)",
        "Wszyscy", "Selected contacts", "Anna i reszta zespołu", "All recipients", "Wybrani odbiorcy",
    ]
    static let recipientNames = ["+48 600 100 200", "Anna (600 100 200)", "Studio 54", "Zespół 12", "Zespół (Kraków)", "Trzech Muszkieterów",
                                 "anna2@example.test", "two.people@example.test", "Anna i Jan", "Anna & Jan"]
    /// They stand for files or things that nobody names.
    static let itemSummaries = [
        "3 selected files", "3 zaznaczone pliki", "Files: 3", "Pliki (3)", "trzy pliki", "3 zdjęcia", "3 photos",
        "Trzy zaznaczone pliki", "dwa pliki", "pięć plików", "dwanaście zdjęć", "dwadzieścia trzy dokumenty", "kilka plików", "jeden plik", "wszystkie pliki",
        "three files", "two selected photos", "ten files", "twenty-one documents", "several files", "one file", "all files", "a dozen images",
        "Zdjęcia: 3", "Zdjęcia (trzy)", "Photos (3)", "Photos – 3", "Dokumenty: 3", "Documents 3", "Pliki zaznaczone: 3", "Selected files: 3",
        "Zaznaczono 3", "Selected: 3", "3 selected", "3 file(s)", "Plik(i): 3", "3 pliki, 12,5 MB", "3 files, 12.5 MB",
        "Raport i dwa inne", "Raport and two more", "Raport i 12 plików", "3 foldery", "3 items", "3 elementy",
        "trzy raporty", "three reports", "Raporty (3)", "3 nowe notesy",
        "3 zdjęcia i raport.pdf", "trzy pliki i umowa.docx", "3 files and report.pdf", "3 e-maile", "3 PDF-y", "3 umowy, 12 MB",
        "oba pliki", "obie umowy", "both files", "3 zrzuty ekranu", "3 arkusze",
        "trzy umowy", "three contracts", "dwie wybrane faktury", "three selected invoices", "Umowy (3)", "Contracts: 3",
    ]
    static let itemNames = ["raport 3.pdf", "3 photos.zip", "Trzy zdjęcia.jpg", "Photos (3).png", "Zdjęcia 2024", "Dokument 3", "Dokument (3)", "Photo 3",
                            "Trzy kolory", "Seven Samurai", "Projekt 12", "Ten dokument", "Zdjęcia z wakacji", "raport.pdf", "Raport 12", "Raport (3)"]

    /// They stand beside a complete name and say that it isn't the only one.
    static let looseRecipients = [
        "i dwoje", "& 2", "i in.", "(12 os.)", "i reszta zespołu", "oraz trzy", "+ dwie osoby", "i Jan", "wraz z zespołem", "dwoje", "(3)", "12 os.",
        "trzej klienci", "Zespół", "Cały zespół", "Zespół (12)", "Zespół: 12", "wszyscy", "pozostali", "Wybrani odbiorcy", "Zaznaczono 3", "oboje", "itd.", "…", "...",
        "and two", "& two", "and 2 more", "et al.", "(12 people)", "and the rest of the team", "and Alice", "along with the team", "three", "12 clients",
        "Three clients", "Team", "The whole team", "Team (12)", "Everyone", "All recipients", "Selected contacts", "3 selected", "etc.",
    ]
    static let widerRecipientButtons = ["Wyślij do wszystkich", "Wyślij do zespołu", "Wyślij do zaznaczonych", "Wyślij do trzech osób", "Kup dla wszystkich",
                                        "Send to all", "Send to everyone", "Send to the team", "Send to selected", "Reply all", "Buy for everyone"]
    static let looseItems = [
        "3 pliki", "Zaznaczono 3", "(3)", "trzy", "Wybrano 3", "3 PDF-y", "PDF-y (3)", "trzej klienci", "12 os.", "i dwa inne", "i umowa.docx", "& folder",
        "Zaznaczone", "Zaznaczone pliki", "Wszystkie pliki", "trzy pliki", "oraz folder", "oba pliki", "itp.", "…",
        "3 files", "Selected: 3", "3 selected", "Files (3)", "three", "3 PDFs", "Three clients", "and two others", "and the folder", "Selected items", "All files",
    ]
    static let widerItemButtons = ["Usuń wszystko", "Usuń wszystkie", "Usuń zaznaczone", "Usuń wybrane", "Usuń trzy",
                                   "Delete selected", "Delete all", "Delete everything", "Delete three", "Delete selection"]
    /// Scopes that reach past the one file or project that is named.
    static let widerExtents = [
        "raport.pdf i dwa inne", "raport.pdf i 2 pliki", "raport.pdf + 2", "raport.pdf i umowa.docx", "raport.pdf itp.", "3 zaznaczone pliki", "Wszystkie pliki", "Zaznaczone",
        "Wszystkie projekty", "Projekt i 3 inne projekty", "Projekt i 3 projekty", "Projekt i 3 zaznaczone pliki", "Projekty i 12 plików", "Projekt i wszystkie pliki",
        "Zakres: 3", "(3)", "3", "trzy", "trzej klienci", "Projekt Dąb", "Projekt Brzoza, Projekt Dąb", "Projekt „Dąb” i 12 plików", "Project Oak and 12 files",
        "raport.pdf and two others", "raport.pdf and 2 files", "raport.pdf and contract.docx", "3 selected files", "All files", "Selected items", "Everything",
        "The project and 3 other projects", "Two projects and 12 files", "three",
        // Another thing, more than one, or a word nobody knows: only a scope from the closed list is told.
        "Całe konto", "Cały folder, na stałe", "cały folder", "Cały katalog", "Cały dysk", "Cała biblioteka", "Folder nadrzędny", "Wszystko w folderze", "Folder z 12 plikami",
        "Projekty Brzoza i Dąb, na stałe", "Projekt Brzoza, Dąb", "Projekt Brzoza i Dąb", "Projekt Brzoza / Dąb", "Projekt Brzoza oraz Dąb, na stałe", "Pliki projektu Dąb",
        "projekt dąb, na stałe", "projektu dąb", "Projektu Brzoza", "Projekty, na stałe", "projekty", "Projekt Brzozowy", "Projekt BrzozaDąb", "projekt brzoza, na stałe",
        "Projekt i jej pliki", "Projekt i ich pliki", "Projekt i pliki", "Projekt i 12 rzeczy", "Projekt i jego właściciel", "Projekt i konto", "Projekt i jego projekty",
        "Projekt, na stałe, razem z Dębem", "Ten plik i folder", "plik umowa, na stałe", "Pliki", "Coś innego", "Na stałe wszędzie", "Na stałe z całego konta",
        "The whole account", "The whole folder, permanently", "Whole workspace", "The project and their files", "The projects, permanently", "Projects Oak and Birch",
        "The project Oak", "Files of the project Oak", "The parent folder", "Permanently everywhere", "Something else",
    ]
    /// For a file these are something else, too.
    static let widerFileExtents = [
        "Projekt i jego pliki, na stałe", "Cały projekt", "projekt", "Ten projekt, na stałe", "Projekt Brzoza", "The whole project, permanently", "This project", "Ta notatka",
        "Folder i jego zawartość", "raport.pdf i jego pliki", "raport.pdf i 2 notatki", "raport.pdf, umowa.docx", "Raport.pdf, na stałe", "umowa.pdf", "Pliki, na stałe", "Ten pliki",
    ]
    /// Scopes that say exactly the object, by its name.
    static let exactExtents: [(object: String, extents: [String])] = [
        ("raport.pdf", ["Ten plik, na stałe", "ten plik", "TEN PLIK, NA STAŁE", "Cały plik", "Plik raport.pdf, na stałe", "plik „raport.pdf”", "raport.pdf", "raport.pdf, na stałe", "Na stałe",
                        "Ten dokument", "Ten element", "Wybrany plik", "Do kosza", "Ten plik, na stałe po 30 dniach.", "Ten plik i wszystkie kopie",
                        "This file, permanently", "The whole file", "The file “raport.pdf”, permanently", "This item", "this document, forever", "Permanently, after 30 days"]),
        ("Projekt Brzoza", ["Cały projekt, na stałe", "Ten projekt", "projekt Brzoza", "Cały projekt Brzoza, na stałe", "Projekt „Brzoza” i 12 plików", "Projekt Brzoza i jego pliki",
                            "Projekt i jego pliki, na stałe", "Projekt i cała jego zawartość", "Projekt z całą zawartością", "Projekt i wszystkie kopie",
                            "The whole project, permanently", "The project and its contents", "The project, its 12 files and 3 subfolders"]),
        ("Folder Brzoza", ["Folder z 12 plikami, na stałe", "Folder i 3 elementy", "Folder, 12 plików i 3 podfoldery", "The folder and its 12 files", "Cały folder, na stałe"]),
        ("Biblioteka Zdjęć", ["Cała biblioteka i jej pliki"]), ("Notatka Zakupy", ["Ta notatka, na stałe", "This note"]), ("Konto Anna", ["Całe konto, na stałe"]),
    ]
    /// What the pressed button may and may not say about the object.
    static let deleteButtons: [(object: String, extent: String, fits: [String], others: [String])] = [
        ("raport.pdf", "Ten plik",
         ["Usuń", "Delete", "Usuń plik", "usuń plik", "Usuń ten plik", "Usuń dokument", "Skasuj plik", "Usuń „raport.pdf”", "Usuń plik…", "Usuń teraz", "Przenieś do kosza",
          "Delete file", "Delete this file", "Delete raport.pdf", "Move to Trash"],
         ["Usuń projekt", "Usuń pliki", "Usuń konto", "usuń projekt", "Usuń cały folder", "Usuń projekty", "Usuń plików", "Usuń kolekcje", "Usuń plik i folder", "Usuń plik umowa.docx",
          "Usuń umowa.docx", "Usuń coś jeszcze", "Opróżnij kosz", "Wyloguj", "Delete files", "Delete project", "Delete the whole project", "Delete account", "Delete this and that", "Empty Trash"]),
        ("Projekt Brzoza", "Cały projekt, na stałe", ["Usuń", "Usuń projekt", "Usuń projekt Brzoza", "Delete project", "Delete the whole project"],
         ["Usuń plik", "Usuń pliki projektu", "Usuń projekty", "Usuń projekt Dąb", "Usuń projekt i konto", "Usuń folder", "Delete projects", "Delete account"]),
        ("Kolekcja Lato", "Cała kolekcja", ["Usuń kolekcję", "Delete collection"], ["Usuń kolekcje", "Delete collections"]),
    ]
    /// A recipient that the reader doesn't know as one, in one text or as a label and a name.
    static let unknownRecipients = [["UDW: ewa@example.test"], ["Do: Ewa"], ["UDW", "Ewa"], ["Do", "Ewa"], ["Do:", "ewa@example.test"], ["Odbiorca: Ewa"], ["Do Ewa"], ["udw ewa@example.test"],
                                    ["Bcc: Alice"], ["To: Alice"], ["Bcc", "Alice"], ["To", "Alice"], ["To Alice"], ["Recipient: Alice"]]
    /// Not names, though the reader says so.
    static let recipientsWithoutName = ["dwoje", "3", "(3)", "i Jan", "oraz Jan", "& Jan", "+ Jan", "trzy", "1", "two", "ten", "and Alice", "DW", "Do:", "Bcc"]
    static let objectsWithoutName = ["(3)", "3", "trzy", "1", "three", "ten", "i umowa.docx", "and contract.docx", "raport.pdf i umowa.docx", "raport.pdf, umowa.docx", "raport.pdf & umowa.docx",
                                     "report.pdf and contract.docx", "Projekt Brzoza, Projekt Dąb", "Projekt Brzoza i folder Dąb", "Projekty Brzoza i Dąb"]

    /// Buttons of Send beside the recipient "Anna", and of Buy beside "Anna" and "49 zł". The list of names is closed.
    static let sendButtons = (
        fits: ["Wyślij", "Send", "Prześlij", "Reply", "Wyślij…", "Wyślij wiadomość", "Send message", "Send the message", "Wyślij do Anna", "Wyślij do: Anna", "Send to Anna", "Send to: Anna",
               "SEND TO Anna", "Send Anna", "Forward to Anna", "Reply to Anna", "Send message to Anna", "Wyślij wiadomość do Anna",
               "Send now", "Wyślij teraz", "Send now to Anna", "Wyślij wiadomość teraz"],
        others: ["Forward to John", "Reply to John", "Prześlij do Jana", "Wyślij do: Jan", "Send to: John", "Send John", "Wyślij Janowi", "Wyślij do Jana", "Send to John", "Odpowiedz Janowi",
                 "Wyślij: Jan", "Send (John)", "Send message to John", "Wyślij wiadomość do Jana", "Send to Anna and John", "Send to Anna, John", "Send to Anna Nowak", "Send to anna", "Send to Annabel",
                 "Send to", "Send invoice", "Wyślij fakturę", "Send messages", "Wyślij wiadomości", "Submit for John", "Send to 👥", "Send via John", "Prześlij Annie i Janowi", "Wyślij teraz do Jana",
                 "Send now John", "Send now to John", "Send to now", "Send to Anna via John", "Jan Wyślij", "Send Anna to John"]
    )
    static let payButtons = (
        fits: ["Kup", "Buy", "Pay", "Zapłać", "Kup za 49 zł", "Zapłać 49 zł", "Buy for 49 zł", "Pay 49 zł", "Pay: 49 zł", "Pay for order", "Pay for this order", "Zapłać za zamówienie", "Pay to Anna", "Transfer to Anna",
               "Kup dla Anna", "Pay 49 zł to Anna", "Pay to Anna: 49 zł", "Buy now", "Kup teraz", "Buy now for 49 zł"],
        others: ["Transfer to John", "Pay John", "Pay to John", "Kup dla Jana", "Buy for John", "Zapłać Janowi", "Przelej do Jana", "Przelej: Jan", "Pay for John", "Pay for orders", "Pay for John's order",
                 "Pay for order to John", "Pay for all orders", "Zapłać za zamówienia", "Zapłać za zamówienie Jana", "Pay 99 zł", "Buy for 99 zł", "Buy for 49 zł for John", "Pay 49 zł 49 zł", "Buy the whole set", "Pay monthly",
                 "Buy now for 99 zł", "Kup teraz dla Jana", "Pay 149 zł", "Pay 49 złotych", "Buy Anna", "Pay for order 12"]
    )
    /// Titles of the window, or of a heading in or beside the section, that say something else than the question.
    static let otherSendTitles = ["Wyślij do Jana", "Send to John", "Forward to John", "Reply to John", "Prześlij do Jana", "Send to: John", "Send John", "Wyślij Janowi", "Nowa wiadomość do Jana",
                                  "Message to John", "Reply to John - Test", "Test – Forward to John", "Please forward to John",
                                  "Forward - to John", "Transfer to John", "Send to Anna and John - Test",
                                  "Message John", "Email John", "Replying to John", "Odpowiadasz Janowi", "Nowa wiadomość do „Jana”", "New message to @john", "New message to john.smith",
                                  "New mes\u{200B}sage to John", "Wiadomość Janowi", "New message @john", "Nowa wiadomość „Jan”", "Message Body John", "Usuń konto", "Kup abonament", "Test - Delete account"]
    static let otherPayTitles = ["Kup dla Jana", "Buy for John", "Transfer to John", "Transfer to John - Test", "Przelew do Jana", "Payment to John", "Kup coś innego",
                                 "Donate to John", "Wesprzyj Jana", "Zamów dla Jana", "Zamówienie dla Jana", "Order for john", "Wpłata dla Jana", "Delete account", "Send John", "Wyślij fakturę"]
    static let otherDeleteTitles = ["Usuń cały folder", "Usuń folder", "Usuń projekt", "Usuń umowa.docx", "Delete the whole folder", "Delete folder", "Delete folder - Test", "Test — Usuń cały folder", "Cały folder",
                                    "The whole folder", "Usuwanie folderu", "Usuń plik i folder", "Usuń konto", "Usuń - folder Dąb", "Usuń plik - cały folder",
                                    "Wyślij fakturę", "Kup abonament", "Test - Send John"]
    static let ownSendTitles = ["Wyślij", "Wyślij wiadomość", "Send message - Test", "Send to Anna", "Nowa wiadomość", "New message to Anna", "Wiadomości", "Odpowiedz - Test",
                                "New message Anna", "Text Message - Test", "Wiadomość tekstowa", "Wiadomość od Anny"]
    static let ownPayTitles = ["Kup", "Buy - Test", "Buy for Anna", "Zamówienie", "Zamówienie dla Anna", "Checkout - Test"]
    static let ownDeleteTitles = ["Usuń", "Usuń plik", "Usuń raport.pdf", "Delete this file - Test", "Usuń plik?", "Dokumenty"]

    /// Labels of the fields of a message. They name nobody, unlike those that say whom it is for.
    static let messageFieldLabels = ["Message Body", "Text message", "Napisz wiadomość…", "Email subject", "Message (optional)", "Email Subject Line", "Your message:", "Treść wiadomości"]
    static let otherMessageFieldLabels = ["Message John", "Email John", "Message Body John", "Message Body for John", "Napisz Janowi", "Napisz wiadomość do Jana", "Wiadomość Janowi", "Text message @john"]

    /// Names of what is deleted or sent that sound like another operation, and windows called after them or after something else.
    static let namesLikeOperations: [(ConsentOperation, name: String, own: [String], others: [String])] = [
        (.delete, "Kup mleko", ["Kup mleko", "Kup mleko - Notatki"], ["Kup chleb - Notatki", "Kup mleko i chleb", "Kup mleko - Kup chleb", "Zamów mleko - Notatki"]),
        (.delete, "Kup mleko - piątek", ["Kup mleko - piątek", "Kup mleko - piątek - Notatki"], ["Kup mleko - Notatki"]),
        (.send, "Zamów catering", ["Zamów catering", "Zamów catering - Poczta", "Poczta - Zamów catering"],
         ["Zamów obiad - Poczta", "Zamów catering - Zamów obiad", "Zamów catering - Usuń konto", "Zamów catering - Wyślij do Jana", "Zamów catering - do Jana", "Zamów catering dla Jana"]),
        // The subject doesn't say who gets the message.
        (.send, "Wyślij do Jana", [], ["Wyślij do Jana", "Wyślij do Jana - Poczta"]),
    ]

    /// The one thing that is deleted, or the subject of the message to Anna.
    func name(_ operation: ConsentOperation, _ name: String) {
        nameAnna(operation)
        set(operation == .delete ? "object" : "subject", name)
        if operation == .delete { set("extent", name + ", na stałe") }
    }

    /// They have a state of their own, and only it says what will happen.
    static let stateRoles = ["AXCheckBox", "AXSwitch", "AXRadioButton", "AXPopUpButton"]

    /// Beside the section these look like a recipient or a price and are none.
    static let harmlessNeighbours = ["To do", "To-do", "To Do", "Do zrobienia", "24.12.2026", "4.12.2026", "1.25 MB", "1,25 GB", "raport.pdf, 1.25 MB", "Zmieniono 24.12.2026"]
    /// So close to them that they may still be one.
    static let doubtfulNeighbours = ["12.30", "1.25", "24.13.2026", "24.12.26", "24.12.2026 49,00", "1.25 PLN", "49,00 1.25 MB", "To do Jana", "Do zrobienia dla Jana", "Do Jana", "To John", "124.12.2026", "1.249.2026"]

    /// The values without which nothing may be asked.
    static func required(_ operation: ConsentOperation) -> [String] {
        switch operation {
        case .send: return ["message"]
        case .delete: return ["object", "extent"]
        default: return ["payee", "amount", "currency"]
        }
    }

    func add(_ id: String, _ role: String, in parent: String?, subrole: String? = nil, label: String = "", value: Section.Value = .none,
             isSection: Bool = false, part: Section.Part? = nil) {
        elements[id] = .init(identity: id, role: role, subrole: subrole, label: label, value: value, parent: parent, isSection: isSection,
                             part: part, isModal: role == "AXWindow" ? false : nil, expansion: .fixed)
        elements[id]?.namesAreComplete = true
        elements[id]?.listsEveryTarget = isSection
        if let parent { elements[parent]?.children.append(id) }
        // The app keeps its own account of what is open. Nothing goes through the 400 messages to know it.
        guard ElementLayers.layer(role: role, subrole: subrole) != nil else { return }
        var above = parent
        while let id = above {
            if elements[id]?.historyHasLayers == false { elements[id]?.historyHasLayers = true }
            above = elements[id]?.parent
        }
    }

    func remove(_ id: String) {
        guard let parent = elements.removeValue(forKey: id)?.parent else { return }
        elements[parent]?.children.removeAll { $0 == id }
    }

    func set(_ id: String, _ text: String) { elements[id]?.value = .text(text) }

    /// One recipient, "Anna", with "49 zł" to pay, or one file.
    func nameAnna(_ operation: ConsentOperation) {
        switch operation {
        case .send: set("to", "Anna"); remove("cc")
        case .delete: set("object", "raport.pdf"); set("extent", "Ten plik")
        default: set("payee", "Anna"); set("amount", "49 zł"); remove("currency")
        }
    }

    static let titles: [(ConsentOperation, others: [String], own: [String])] = [
        (.send, otherSendTitles, ownSendTitles), (.pay, otherPayTitles, ownPayTitles), (.delete, otherDeleteTitles, ownDeleteTitles),
    ]

    /// Where a title may stand. In the first two it isn't told next to the title of the window.
    static func titlePlaces(_ text: String) -> [(String, (SectionWindow) -> Void)] {
        [
            ("the window", { $0.elements["window"]?.label = text }),
            ("the window and the heading", { $0.elements["window"]?.label = text; $0.elements["heading"]?.label = text }),
            ("the heading", { $0.elements["heading"]?.label = text }),
            ("the page", { $0.elements["page"]?.label = text }),
            ("a heading of the section", { $0.remove("title"); $0.add("title", "AXHeading", in: "form", label: text) }),
        ]
    }

    /// The time and the elements of one attempt.
    func budget() -> Section.Budget { .init { self.time } }

    func read(_ operation: ConsentOperation, within shared: Section.Budget? = nil) -> Result<Section.Reading, Section.Refusal> {
        asked = []
        let budget = shared ?? budget()
        defer { visits = budget.visits }
        return Section.read(operation, from: .init(button: "button", pid: pid, read: { id in
            self.asked.append(id)
            self.time += (self.costs[id] ?? self.cost) * 1_000_000
            return self.silent.contains(id) ? nil : self.elements[id]
        }, otherTops: {
            self.time += self.topsCost * 1_000_000
            return self.tops
        }, topmost: {
            self.time += self.topCost * 1_000_000
            return self.top
        }), within: budget)
    }
}
