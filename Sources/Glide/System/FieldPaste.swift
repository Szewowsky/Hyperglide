import AppKit
import ApplicationServices
import GlideCore
import ImageIO

/// Why a Shelf entry was not pasted into the field the user worked in. Every one says what to do next.
enum FieldPasteError: LocalizedError, Equatable {
    /// The place was not known, or not in time, when the command was given.
    case unknownPlace
    /// T3 Code is in front, but not provably with the conversation of then. Comes with the phrase that names T3.
    case unknownT3(String)
    /// Another app, window or field has the keyboard now.
    case changedPlace
    /// The app doesn't say enough about its field to decide.
    case unreadable
    case notTextField, protectedField, selection, multilineInTerminal, imageInTerminal, controlCharacters
    /// The clipboard is protected, changed meanwhile or couldn't be given back afterwards.
    case clipboard
    /// ⌘V was sent, but nothing proves that the field took exactly this text.
    case unconfirmed
    /// ⌘V was sent for an image, but nothing proves that the foreign app took it.
    case imageUnconfirmed, imageUnconfirmedCaptionSkipped
    /// Nothing was pasted for the reason that comes with it, and the user's clipboard couldn't be given back.
    case clipboardLost(String)

    var errorDescription: String? {
        switch self {
        case .unknownPlace: L10n.tr("notes.field.unknown_place")
        case .unknownT3(let phrase): L10n.format("notes.field.unknown_t3", phrase)
        case .changedPlace: L10n.tr("notes.field.changed_place")
        case .unreadable: L10n.tr("notes.field.unreadable")
        case .notTextField: L10n.tr("notes.field.not_text")
        case .protectedField: L10n.tr("notes.field.protected")
        case .selection: L10n.tr("notes.field.selection")
        case .multilineInTerminal: L10n.tr("notes.field.terminal")
        case .imageInTerminal: L10n.tr("notes.field.image_terminal")
        case .controlCharacters: L10n.tr("notes.field.control_characters")
        case .clipboard: L10n.tr("notes.field.clipboard")
        case .unconfirmed: L10n.tr("notes.field.unconfirmed")
        case .imageUnconfirmed: L10n.tr("notes.field.image_unconfirmed")
        case .imageUnconfirmedCaptionSkipped: L10n.tr("notes.field.image_unconfirmed_caption_skipped")
        case .clipboardLost(let reason): L10n.format("notes.field.clipboard_lost", reason)
        }
    }

    /// `unknownT3` with the same paste said for T3 Code.
    static func t3Hint(for command: NoteCommand) -> FieldPasteError {
        guard case .paste(let position, let content, let scope) = command else { return .unknownPlace }
        let phrase = content == .imageWithCaption
            ? L10n.format("notes.phrase.paste_t3_caption", scope.spokenNoun, String(position))
            : L10n.format("notes.phrase.paste_t3", scope.spokenNoun, String(position))
        return .unknownT3(phrase)
    }
}

/// The app, window and field that have the keyboard at one moment. Never the text in them.
struct FieldLook: Sendable {
    var frontPID: pid_t?
    var windowNumber: Int?
    /// Without an element while the bar has the keyboard.
    var field = ActuationAX.FocusedField(element: nil, role: nil, security: .unknown)
    var isEditable: Bool?
    /// Length and selection in UTF-16 units, read last. They are also what a landed paste is compared with.
    var state: ActuationAX.TextState?
    /// The field names itself a terminal, as one inside a code editor does. Nil when that couldn't be read.
    var isTerminalField: Bool?
}

/// Which field has the keyboard, asked in one go without waiting for anything else.
struct FieldFocus {
    var pid: pid_t?
    var windowNumber: Int?
    var element: AXUIElement?
}

/// What a paste asks of macOS and does there. Tests answer it with stand-ins.
@MainActor
struct FieldPasteEnvironment {
    var look: @MainActor () async -> FieldLook = { await FieldPaste.liveLook() }
    /// Synchronous: nothing may come between its answer and ⌘V.
    var focus: @MainActor () -> FieldFocus = { FieldPaste.liveFocus() }
    /// Clicks, keys and scrolls so far, as counted for T3 Code (`submittedLook`). Before ⌘V all of the session count,
    /// after it only the hardware's, so that ⌘V itself never does.
    var userInputs: @MainActor (CGEventSourceStateID) -> UInt32 = { T3VoiceAction.userInputCount($0) }
    var textState: @MainActor (AXUIElement) async -> ActuationAX.TextState? = { await ActuationAX.textState(of: $0) }
    /// Prepares ⌘V for that process alone; calling the result sends it. Nil when it can't be prepared.
    var preparePaste: @MainActor (pid_t) -> (@MainActor () -> Void)? = { FieldPaste.preparePaste(pid: $0) }
    /// Also tells the clipboard's count right after its own clearing: a failed write leaves nothing else to know it by.
    var write: @MainActor (NSPasteboardItem, NSPasteboard) -> (cleared: Int, isWritten: Bool) = { item, board in
        let cleared = board.clearContents()
        return (cleared, board.writeObjects([item]))
    }
    var giveBack: @MainActor ([NSPasteboardItem], NSPasteboard, Int) -> T3DraftClipboard.Return = {
        T3DraftClipboard.giveBack($0, to: $1, ifChangeCount: $2)
    }
    var pasteboard = NSPasteboard.general
    /// How long a command waits for the reading of its place. The reading has its own limit, but one question may hang.
    var placeLimit: Duration = .milliseconds(1500)
    /// How long the app may take to show the text before the clipboard is given back anyway.
    var landWait: Duration = .seconds(2)
    /// How long to wait after posting ⌘V for an image before giving the clipboard back.
    var imageRestoreDelay: Duration = FieldPaste.imageRestoreDelay
    /// Tells the age of a look.
    var now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// macOS version used to gate per-app Accessibility denial (only macOS 27.3+).
    var osVersion: @MainActor () -> PermissionOSVersion = { .current }
    /// Whether macOS Accessibility permission is granted (defaults to `true` in synthetic tests; `.live()` checks live macOS).
    var hasAccessibilityPermission: @MainActor () -> Bool = { true }
    /// Whether macOS refused control of `pid` (`AXError.apiDisabled`, macOS 27.3+ only).
    var isAppControlDenied: @MainActor (pid_t) async -> Bool = { _ in false }

    static func live(permissions: PermissionsProviding? = nil) -> FieldPasteEnvironment {
        var env = FieldPasteEnvironment()
        let versionProvider: @MainActor () -> PermissionOSVersion = { permissions?.osVersion ?? .current }
        env.osVersion = versionProvider
        if let permissions {
            env.hasAccessibilityPermission = { permissions.accessStatus(.accessibility).isGranted }
        } else {
            env.hasAccessibilityPermission = { AXIsProcessTrusted() }
        }
        env.isAppControlDenied = { pid in
            await ActuationAX.appControlDeniedAsync(pid: pid, osVersion: versionProvider())
        }
        return env
    }
}

/// Pastes a text into the field where the user gave the command. The remembered place only says where; a new look right
/// before ⌘V decides. It never moves the focus, presses Return or sends anything.
@MainActor
enum FieldPaste {
    /// Apps where a pasted line break may run a command.
    static let terminalBundleIDs = KnownApps.terminalBundleIDs
    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    /// What is pasted into the field: either plain text or a PNG image (without its caption outside T3 Code).
    enum Content: Equatable, Sendable {
        case text(String)
        case image(Data, captionSkipped: Bool = false)
    }

    static let maxImageBytes = 16_000_000
    static let maxImageDimension = 8192
    static let maxImagePixels = 16_000_000

    /// How long to wait after posting ⌘V for an image before restoring the user's clipboard.
    /// Foreign apps (Notes, Slack, browsers, Electron editors) read PNG asynchronously and offer no generic AX confirmation.
    /// Conservative starting value (1500 ms, above D3's 1 s starting value and `T3ShelfPaste.withImage`'s 1200 ms).
    /// To be confirmed in manual trials (Notes, Slack, browser, Electron).
    static let imageRestoreDelay: Duration = .milliseconds(1500)

    @MainActor
    private final class RestoreBox {
        var result: Bool?
    }

    /// Pending clipboard restores for image pastes that already sent ⌘V and are waiting before returning the user's clipboard.
    private static var pendingRestores: [UUID: @MainActor () -> Bool] = [:]

    /// Immediately restores every pending image clipboard (e.g. while quitting), at most once per paste.
    /// Still respects our own marker and change count so newer user clipboard content is never overwritten.
    static func restorePendingClipboards() {
        let pending = Array(pendingRestores.values)
        pendingRestores.removeAll()
        for restore in pending { _ = restore() }
    }

    /// How long the field may take to have the keyboard again after the bar gave it back, as for T3 Code.
    private static let focusWait: Duration = .milliseconds(500)
    private static let focusPoll: Duration = .milliseconds(50)
    private static let focusLooks = 10
    /// After the text shows up, before the user's clipboard comes back.
    private static let restoreGrace: Duration = .milliseconds(100)

    enum Verdict: Equatable {
        case ready
        /// It may still settle; the reason to give when it doesn't.
        case notYet(FieldPasteError)
        case refused(FieldPasteError)
    }

    /// Marks what Hyperglide itself put on the clipboard.
    private static let marker = NSPasteboard.PasteboardType("app.hyperglide.shelf-paste")

    /// Reads image dimensions with ImageIO without decoding pixel data.
    /// Returns nil when the bytes are missing, unreadable or exceed the byte/dimension/pixel limits.
    nonisolated static func imageSize(from data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty, data.count <= maxImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              width <= maxImageDimension, height <= maxImageDimension,
              width <= maxImagePixels / height else { return nil }
        return (width, height)
    }

    /// Converts archived image bytes (JPEG/PNG) into bounded PNG bytes for the clipboard.
    /// Rejects oversized or invalid dimensions via ImageIO before decoding, and bounds the encoded PNG size too.
    nonisolated static func pngData(from data: Data, maxOutputBytes: Int = maxImageBytes) -> Data? {
        guard imageSize(from: data) != nil,
              let bitmap = NSBitmapImageRep(data: data),
              bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0,
              bitmap.pixelsWide <= maxImageDimension, bitmap.pixelsHigh <= maxImageDimension,
              bitmap.pixelsWide <= maxImagePixels / bitmap.pixelsHigh,
              let encoded = bitmap.representation(using: .png, properties: [:]),
              !encoded.isEmpty, encoded.count <= maxOutputBytes else { return nil }
        return encoded
    }

    /// Decodes and converts image bytes to PNG off the main actor, checking cancellation before and after.
    static func encodedPNG(from data: Data) async throws -> Data? {
        try Task.checkCancellation()
        let encoded = await Task.detached(priority: .userInitiated) { () -> Data? in
            guard !Task.isCancelled else { return nil }
            return pngData(from: data)
        }.value
        try Task.checkCancellation()
        return encoded
    }

    /// The text as it is pasted: without line breaks at its end, which could act as Return.
    static func pasteable(_ text: String) -> String {
        var text = text
        while text.last?.isNewline == true { text.removeLast() }
        return text
    }

    /// What is known without looking: the place itself, control characters and a terminal app.
    static func checkPlace(_ place: CommandTarget, for content: Content) throws {
        // Without a real process two apps could pass for the same one.
        guard place.pid > 0, place.element != nil, place.windowNumber != nil else { throw FieldPasteError.unknownPlace }
        switch content {
        case .text(let text):
            if isTerminal(place), text.contains(where: \.isNewline) { throw FieldPasteError.multilineInTerminal }
            guard !RiskGate.hasControlCharacters(text) else { throw FieldPasteError.controlCharacters }
        case .image:
            if isTerminal(place) { throw FieldPasteError.imageInTerminal }
        }
    }

    static func verdict(on look: FieldLook, place: CommandTarget, for content: Content) -> Verdict {
        guard let pid = look.frontPID else { return .notYet(.unreadable) }
        guard pid == place.pid else { return .refused(.changedPlace) }
        guard let window = look.windowNumber else { return .notYet(.unreadable) }
        guard window == place.windowNumber else { return .refused(.changedPlace) }
        guard let element = look.field.element else { return .notYet(.unreadable) }
        // An app may name its page or window for a moment before the field has the keyboard again.
        guard let known = place.element, CFEqual(element, known) else { return .notYet(.changedPlace) }
        if look.field.isPassword { return .refused(.protectedField) }
        guard let role = look.field.role else { return .notYet(.unreadable) }
        guard textRoles.contains(role) else { return .refused(.notTextField) }
        guard look.field.security == .notSecure else { return .notYet(.unreadable) }
        switch content {
        case .text(let text):
            // A terminal takes single-line text although it says that its screen can't be edited.
            if !isTerminal(place) {
                guard let isEditable = look.isEditable else { return .notYet(.unreadable) }
                guard isEditable else { return .refused(.notTextField) }
            }
            if text.contains(where: \.isNewline) {
                guard let isTerminalField = look.isTerminalField else { return .notYet(.unreadable) }
                if isTerminalField { return .refused(.multilineInTerminal) }
            }
        case .image:
            if isTerminal(place) { return .refused(.imageInTerminal) }
            guard let isEditable = look.isEditable else { return .notYet(.unreadable) }
            guard isEditable else { return .refused(.notTextField) }
            guard let isTerminalField = look.isTerminalField else { return .notYet(.unreadable) }
            if isTerminalField { return .refused(.imageInTerminal) }
        }
        guard let state = look.state, state.selectionLocation != nil, let selected = state.selectionLength else {
            return .notYet(.unreadable)
        }
        return selected == 0 ? .ready : .refused(.selection)
    }

    /// Waits briefly until the field of `place` has the keyboard and can take `content`; throws the reason when it doesn't.
    static func settle(_ place: CommandTarget, for content: Content, environment: FieldPasteEnvironment) async throws {
        guard environment.hasAccessibilityPermission() else {
            throw PermissionMissingError(.accessibility(appName: nil))
        }
        if place.pid > 0, environment.osVersion().hasPerAppAccessibilityScope, await environment.isAppControlDenied(place.pid) {
            let name = NSRunningApplication(processIdentifier: place.pid)?.localizedName
            throw PermissionMissingError(.accessibility(appName: name))
        }
        let deadline = ContinuousClock.now + focusWait
        var problem = FieldPasteError.unreadable
        for look in 1...focusLooks {
            if look > 1 { try await Task.sleep(for: focusPoll) }
            switch try await lookOnce(place, for: content, environment: environment).verdict {
            case .ready: return
            case .refused(let reason): throw reason
            case .notYet(let reason): problem = reason
            }
            guard ContinuousClock.now < deadline else { break }
        }
        throw problem
    }

    /// One look. An answer that took too long says nothing about now.
    private static func lookOnce(_ place: CommandTarget, for content: Content,
                                 environment: FieldPasteEnvironment) async throws
        -> (verdict: Verdict, look: FieldLook, start: ContinuousClock.Instant) {
        let start = environment.now()
        let look = await environment.look()
        try Task.checkCancellation()
        guard environment.now() - start < focusWait else { return (.notYet(.unreadable), look, start) }
        return (verdict(on: look, place: place, for: content), look, start)
    }

    /// Puts `content` on the clipboard, looks once more, sends ⌘V and gives the user's clipboard back. Returns what to say.
    /// Stop before ⌘V sends nothing; after it, the app still gets the time to take the content.
    static func paste(_ content: Content, into place: CommandTarget, environment: FieldPasteEnvironment,
                      insertion prepare: @MainActor () async throws -> NoteArchive.Insertion) async throws -> String {
        guard environment.hasAccessibilityPermission() else {
            throw PermissionMissingError(.accessibility(appName: nil))
        }
        if place.pid > 0, environment.osVersion().hasPerAppAccessibilityScope, await environment.isAppControlDenied(place.pid) {
            let name = NSRunningApplication(processIdentifier: place.pid)?.localizedName
            throw PermissionMissingError(.accessibility(appName: name))
        }
        guard let element = place.element else { throw FieldPasteError.unknownPlace }
        let insertion = try await prepare()
        try Task.checkCancellation()
        guard let send = environment.preparePaste(place.pid) else { throw FieldPasteError.unreadable }

        let board = environment.pasteboard
        let version = board.changeCount
        guard T3DraftClipboard.canReplace(board) else { throw FieldPasteError.clipboard }
        let formats = board.pasteboardItems?.map { Set($0.types) } ?? []
        let saved = T3DraftClipboard.snapshot(of: board)
        let item = NSPasteboardItem()
        let token = Data(UUID().uuidString.utf8)
        let setContent: Bool
        switch content {
        case .text(let text):
            setContent = item.setString(text, forType: .string)
        case .image(let png, _):
            setContent = item.setData(png, forType: .png)
        }
        guard formats == saved.map({ Set($0.types) }), setContent,
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")), item.setData(token, forType: marker),
              board.changeCount == version else { throw FieldPasteError.clipboard }
        let (cleared, isWritten) = environment.write(item, board)
        let stamp = isWritten ? board.changeCount : cleared
        // The count alone may already be that of someone who copied right after our write.
        func isOurs() -> Bool {
            guard board.changeCount == stamp else { return false }
            return !isWritten || (board.pasteboardItems?.count == 1 && board.data(forType: marker) == token)
        }
        func matchesClipboard() -> Bool {
            guard isOurs() else { return false }
            switch content {
            case .text(let text):
                return board.string(forType: .string) == text
            case .image(let png, _):
                return board.data(forType: .png) == png && board.string(forType: .string) == nil
            }
        }
        /// False only when the user's clipboard was lost: a newer one is left alone.
        func giveBack() -> Bool { !isOurs() || environment.giveBack(saved, board, stamp) != .failed }

        // For images, guarantee the clipboard is returned at most once: after a refusal, after the delay or on quit.
        // Registered before the first await after the write, so a quit during the last look gives it back too.
        let restoreID = UUID()
        let restoreBox = RestoreBox()
        let giveBackOnce: @MainActor () -> Bool = {
            if let result = restoreBox.result { return result }
            pendingRestores.removeValue(forKey: restoreID)
            let result = giveBack()
            restoreBox.result = result
            return result
        }
        if case .image = content {
            pendingRestores[restoreID] = giveBackOnce
        }

        let before: ActuationAX.TextState, hardwareInputs: UInt32
        do {
            guard isWritten, isOurs() else { throw FieldPasteError.clipboard }
            let inputs = environment.userInputs(.combinedSessionState)
            let (verdict, look, start) = try await lookOnce(place, for: content, environment: environment)
            // Nothing is awaited from here until ⌘V.
            switch verdict {
            case .ready: break
            case .refused(let reason), .notYet(let reason): throw reason
            }
            guard let state = look.state else { throw FieldPasteError.unreadable }
            before = state
            guard matchesClipboard() else { throw FieldPasteError.clipboard }
            // The look took several questions. Is it still the same field, untouched since the first of them?
            // What stays open: keys are delivered asynchronously, so an app that moves its focus on its own, or takes a
            // click the counter doesn't have yet, between this answer and the arrival of ⌘V pastes into the new field.
            // macOS offers no paste addressed to a field, and the clipboard no write conditional on its count.
            hardwareInputs = environment.userInputs(.hidSystemState)
            let focus = environment.focus()
            guard focus.pid == place.pid, focus.windowNumber == place.windowNumber,
                  let focused = focus.element, CFEqual(focused, element),
                  environment.userInputs(.combinedSessionState) == inputs else { throw FieldPasteError.changedPlace }
            var isFresh = true
            guard insertion.perform({
                // The clipboard and the focus took time too: what the look said of the field may be too old by now.
                isFresh = environment.now() - start < focusWait
                guard isFresh else { return false }
                send()
                return true
            }) else {
                try Task.checkCancellation()
                if !isFresh { throw FieldPasteError.unreadable }
                throw NoteError.unreadable
            }
        } catch {
            let isReturned: Bool
            if case .image = content { isReturned = giveBackOnce() } else { isReturned = giveBack() }
            guard isReturned else {
                throw FieldPasteError.clipboardLost((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            throw error
        }

        // Its own task: a Stop must not give the clipboard back before the app has read the pasted content.
        let (isConfirmed, isReturned) = await Task { @MainActor () -> (Bool, Bool) in
            switch content {
            case .text(let text):
                let deadline = ContinuousClock.now + environment.landWait
                var isConfirmed = false
                while ContinuousClock.now < deadline {
                    try? await Task.sleep(for: focusPoll)
                    guard let now = await environment.textState(element), shows(text.utf16.count, in: now, since: before) else { continue }
                    // Typing may have added as much as the paste should have.
                    isConfirmed = environment.userInputs(.hidSystemState) == hardwareInputs
                    try? await Task.sleep(for: restoreGrace)
                    break
                }
                return (isConfirmed, giveBack())
            case .image:
                // No generic AX signal proves an image landed in a foreign app; wait long enough for it to read the PNG.
                try? await Task.sleep(for: environment.imageRestoreDelay)
                return (false, giveBackOnce())
            }
        }.value
        switch content {
        case .text:
            let answer = isConfirmed ? L10n.tr("notes.field.ready") : L10n.tr("notes.field.unconfirmed")
            if !isConfirmed { throw isReturned ? FieldPasteError.unconfirmed : .clipboardLost(answer) }
            return isReturned ? answer : L10n.format("notes.field.clipboard_lost", answer)
        case .image(_, let captionSkipped):
            let failure: FieldPasteError = captionSkipped ? .imageUnconfirmedCaptionSkipped : .imageUnconfirmed
            let answer = failure.errorDescription ?? L10n.tr("notes.field.image_unconfirmed")
            throw isReturned ? failure : .clipboardLost(answer)
        }
    }

    /// Exactly `count` units were added at the caret of `before`. An app that tells no length stays unconfirmed:
    /// a caret that only moved looks the same as a paste there.
    /// An empty web editor may count a line break that the text replaces: that stays unconfirmed, because a field with one
    /// character looks the same.
    static func shows(_ count: Int, in now: ActuationAX.TextState, since before: ActuationAX.TextState) -> Bool {
        guard let caret = now.selectionLocation, let oldCaret = before.selectionLocation,
              caret == oldCaret + count, (now.selectionLength ?? 0) == 0 else { return false }
        guard let oldLength = before.length else { return false }
        return now.length == oldLength + count
    }

    private static func isTerminal(_ place: CommandTarget) -> Bool {
        place.bundleID.map(terminalBundleIDs.contains) ?? false
    }

    // MARK: macOS

    /// Asks the app that has the keyboard, so the bar's own field is never taken for the user's.
    static func liveLook() async -> FieldLook {
        let pid = FrontApp.pid()
        let field = await ActuationAX.focusedField(in: pid)
        return await Task.detached(priority: .userInitiated) { () -> FieldLook in
            var look = FieldLook(frontPID: pid, field: field)
            if let pid { look.windowNumber = CommandTargetReader.frontWindowNumber(pid: pid) }
            if let element = field.element, !field.isPassword {
                look.isEditable = isValueSettable(element)
                look.isTerminalField = isTerminalField(labels: field.labels) { try domAttribute($0, of: element) }
            }
            // Last: the length and the caret are compared with those after the paste.
            if let element = field.element, !field.isPassword { look.state = await ActuationAX.textState(of: element) }
            return look
        }.value
    }

    /// The front app and window, then the focused element, so that its answer is the newest.
    static func liveFocus() -> FieldFocus {
        guard let pid = FrontApp.pid(),
              !NSApplication.shared.windows.contains(where: { $0.isKeyWindow }) else { return FieldFocus() }
        var focus = FieldFocus(pid: pid, windowNumber: CommandTargetReader.frontWindowNumber(pid: pid))
        focus.element = CommandTargetReader.focusedElement(pid: pid)
        // An app that lost the front while it was asked still names the field it remembers.
        guard FrontApp.pid() == pid else { return FieldFocus() }
        return focus
    }

    nonisolated static func domAttribute(_ attribute: String, of element: AXUIElement) throws -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, ActuationAX.queryTimeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return try T3AttachmentScan.checked(status, value)
    }

    /// Checks whether `field` names itself a terminal (e.g. an xterm inside a code editor or browser).
    /// Avoids AX DOM reads when the field's labels already identify a terminal.
    static func isTerminalField(for field: ActuationAX.FocusedField) async -> Bool? {
        if T3PromptFieldClassifier.isTerminal(T3FocusedFieldMetadata(description: field.labels.joined(separator: " "))) {
            return true
        }
        guard let element = field.element else { return false }
        let labels = field.labels
        return await Task.detached(priority: .userInitiated) {
            isTerminalField(labels: labels) { try domAttribute($0, of: element) }
        }.value
    }

    /// By the names of the field and of its web element. `read` gives nil for an attribute the element doesn't have. Nil
    /// when one of them couldn't be read or came as something else than names.
    nonisolated static func isTerminalField(labels: [String], read: (_ attribute: String) throws -> CFTypeRef?) -> Bool? {
        fieldNames(role: nil, labels: labels, read: read).map(T3PromptFieldClassifier.isTerminal)
    }

    /// The names that tell what kind of field it is (`ReturnField`). Nil when one of them couldn't be read.
    nonisolated static func fieldNames(role: String?, labels: [String],
                                       read: (_ attribute: String) throws -> CFTypeRef?) -> T3FocusedFieldMetadata? {
        func names<Value>(_ attribute: String, as type: Value.Type) throws -> Value? {
            guard let answer = try read(attribute) else { return nil }
            guard let value = answer as? Value else { throw T3AttachmentScan.Unreadable() }
            return value
        }
        do {
            return T3FocusedFieldMetadata(
                role: role, subrole: role == nil ? nil : try names(kAXSubroleAttribute, as: String.self),
                description: labels.joined(separator: " "),
                domIdentifier: try names("AXDOMIdentifier", as: String.self),
                domClasses: try names("AXDOMClassList", as: [String].self) ?? [])
        } catch {
            return nil
        }
    }

    nonisolated static func isValueSettable(_ element: AXUIElement) -> Bool? {
        AXUIElementSetMessagingTimeout(element, ActuationAX.queryTimeout)
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success else { return nil }
        return settable.boolValue
    }

    /// ⌘V and nothing else, and only to a real process. Tests take the events instead of the app.
    static func preparePaste(pid: pid_t,
                             post: @escaping @MainActor (CGEvent, pid_t) -> Void = { $0.postToPid($1) }) -> (@MainActor () -> Void)? {
        guard pid > 0 else { return nil }
        let layout = ActuationKeyboardLayout.shared
        layout.refreshIfNeeded()
        guard let key = layout.keyCode(for: KeyCombo(modifiers: [.command], key: "v")),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: false) else { return nil }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticInput.eventTag)
        }
        return {
            post(down, pid)
            post(up, pid)
        }
    }
}
