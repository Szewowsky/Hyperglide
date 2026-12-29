import AppKit
import ApplicationServices
import GlideCore
import UniformTypeIdentifiers

/// Parameters for capturing or re-verifying a live `ConsentSnapshot`.
struct ConsentCaptureRequest: @unchecked Sendable {
    /// How much of a plain window a risky step reads before it asks. A sheet or dialog is always read whole.
    enum Scope: Equatable {
        /// All of it, and an incomplete read stops: sending, paying, a secret, a Return that may send a form.
        case window
        /// All of it, or only the field when the window can't be read whole (Notes, a code editor, a long page). For a dangerous
        /// command that the question shows whole and that goes into one known field (`ActionExecutor.CommandField`).
        case windowOrField
        /// Only the field, because that is what the question was about: the check right before the action reads the same.
        case field
        /// All of it, or only the section around the button when the window can't be read whole. For Send, Delete and Buy
        /// (`OperationSection`). Without `readOperationSection` the same as `window`.
        case windowOrSection
        /// Only the section, because that is what the question was about.
        case section
    }

    var operation: ConsentOperation
    var operationDetail: String?
    var rawOperationPayload: String
    var isRisky: Bool
    var salt: Data
    var elementID: Int?
    var point: CGPoint?
    var typedText: String?
    var typedTextIsSensitive: Bool
    var expectedApp: (pid: Int32, name: String, bundleID: String?)?
    var isKeyAction: Bool
    var keyName: String?
    /// The key pastes `typedText`. Otherwise the text of a key is only its line break.
    var keyPastes = false
    var allowMissingWindow: Bool
    /// A send in a web chat (`KnownApps.isBrowserChat`). In the chat's message field it may ask after an incomplete read.
    var isBrowserChatSend: Bool
    /// The window's contents are not read, and `notes` say so (`ConsentSnapshot.leavesWindowUnread`).
    var leavesWindowUnread: Bool
    var scope: Scope
    /// A Return comes right after what the question shows. Said when the question is about the field alone.
    var followedByReturn: Bool
    /// Finished lines that the question shows (`ConsentSnapshot.notes`).
    var notes: [String]
    /// `typedText` replaces what is in the field, so the field's own text is not part of the message.
    var replacesFieldText: Bool
    /// The question is about one section of the window, which is read whole and bounded (`SectionRead`), not about the window.
    var section: SectionRead.Surface?
    /// Whether to tell if the target is in a dialog (`ConsentSnapshot.isInDialog`). Off for the check right before the action,
    /// which has to be quick.
    var looksForDialog = true
    /// Where the click will land, also when `axElement` is known. Only for `readOperationSection`.
    var actionPoint: CGPoint?
    /// Live handle kept only for the duration of a single action (never stored across actions).
    var axElement: AXUIElement?

    init(operation: ConsentOperation, operationDetail: String? = nil, rawOperationPayload: String = "",
         isRisky: Bool, salt: Data, elementID: Int? = nil, axElement: AXUIElement? = nil,
         point: CGPoint? = nil, typedText: String? = nil, typedTextIsSensitive: Bool = false,
         expectedApp: (pid: Int32, name: String, bundleID: String?)? = nil,
         isKeyAction: Bool = false, keyName: String? = nil, allowMissingWindow: Bool = false,
         isBrowserChatSend: Bool = false, replacesFieldText: Bool = false,
         leavesWindowUnread: Bool = false, scope: Scope = .window, followedByReturn: Bool = false, notes: [String] = [],
         section: SectionRead.Surface? = nil) {
        self.operation = operation
        self.operationDetail = operationDetail
        self.rawOperationPayload = rawOperationPayload
        self.isRisky = isRisky
        self.salt = salt
        self.elementID = elementID
        self.axElement = axElement
        self.point = point
        self.typedText = typedText
        self.typedTextIsSensitive = typedTextIsSensitive
        self.expectedApp = expectedApp
        self.isKeyAction = isKeyAction
        self.keyName = keyName
        self.allowMissingWindow = allowMissingWindow
        self.isBrowserChatSend = isBrowserChatSend
        self.replacesFieldText = replacesFieldText
        self.leavesWindowUnread = leavesWindowUnread
        self.scope = scope
        self.followedByReturn = followedByReturn
        self.notes = notes
        self.section = section
    }
}

/// What a paste shortcut would insert, without persisting the text: its digest, the lines for the question,
/// and a transient copy for evaluating a paste onto a non-empty line (never logged or kept past one action).
struct ActuationClipboard: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let changeCount: Int
    /// Nil when there is no plain text (only an image or files) or it was not read (concealed/transient).
    let digest: Data?
    /// The lines about it for the question in a terminal.
    let notes: [String]
    /// Transient plain text used only to evaluate ⌘V on a non-empty line before pressing it; nil when concealed/empty.
    let textForEvaluation: String?
    /// True when the clipboard text must never be shown on a card or stored in line memory
    /// (concealed/transient, empty, a single word without whitespace, or secret-looking — same rule as `notes`).
    let isTextHidden: Bool
    /// A file or an image is there, with or without text. The app decides which of them it takes, so the text may only be a name
    /// or a caption.
    let holdsFileOrImage: Bool

    /// The one of `notes` that says so.
    var otherContentNotes: [String] { Self.otherContentNotes(holdsFileOrImage) }
    /// Only one line of plain text and nothing else goes into a chat or an unknown field without a look at the field.
    var needsKnownField: Bool { holdsFileOrImage || textForEvaluation?.contains(where: \.isNewline) != false }

    private static func otherContentNotes(_ holdsOther: Bool) -> [String] {
        holdsOther ? [L10n.tr("risk.consent.note.clipboard_other_types")] : []
    }

    /// Marked by a password manager, or by an app that put it there for a moment: never read.
    private static let unreadTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                                                   "com.agilebits.onepassword"]

    init(changeCount: Int, types: [String] = [], text read: () -> String?) {
        self.changeCount = changeCount
        let holdsOther = types.contains { $0 == UTType.fileURL.identifier || $0 == "NSFilenamesPboardType"
            || $0 == "com.apple.pasteboard.promised-file-url" || UTType($0)?.conforms(to: .image) == true }
        holdsFileOrImage = holdsOther
        let otherNotes = Self.otherContentNotes(holdsOther)
        guard Self.unreadTypes.isDisjoint(with: types) else {
            digest = nil
            notes = [L10n.tr("risk.consent.note.clipboard_secret")] + otherNotes
            textForEvaluation = nil
            isTextHidden = true
            return
        }
        guard let text = read(), !text.isEmpty else {
            digest = nil
            notes = [L10n.tr("risk.consent.note.clipboard_no_text")] + otherNotes
            textForEvaluation = nil
            isTextHidden = true
            return
        }
        digest = ConsentGuard.digest(text, salt: Data())
        textForEvaluation = text
        let isHidden = !text.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isWhitespace) || ConsentGuard.hidesInput(text)
        isTextHidden = isHidden
        notes = [isHidden ? L10n.tr("risk.consent.note.clipboard_secret")
                          : L10n.format("risk.consent.note.clipboard", ConsentGuard.preview(text, max: TypedLine.maxLength))]
            + (text.contains(where: \.isNewline) ? [L10n.tr("risk.consent.note.clipboard_lines")] : []) + otherNotes
    }

    static func == (lhs: ActuationClipboard, rhs: ActuationClipboard) -> Bool {
        lhs.changeCount == rhs.changeCount && lhs.digest == rhs.digest && lhs.notes == rhs.notes
    }

    var description: String {
        "ActuationClipboard(changeCount: \(changeCount), hasDigest: \(digest != nil))"
    }

    var debugDescription: String { description }

    @MainActor
    static func current(_ board: NSPasteboard = .general) -> ActuationClipboard {
        ActuationClipboard(changeCount: board.changeCount, types: board.types?.map(\.rawValue) ?? []) { board.string(forType: .string) }
    }
}

/// One window as the window server lists it.
struct ScreenWindow: Equatable {
    var pid: pid_t
    var layer: Int
    var frame: CGRect
    var alpha: Double = 1
    var number: Int = 0

    /// Front to back. Needs no permission: titles are not read.
    static func all() -> [ScreenWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, let layer = window[kCGWindowLayer as String] as? Int,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return ScreenWindow(pid: pid, layer: layer, frame: frame, alpha: window[kCGWindowAlpha as String] as? Double ?? 1,
                                number: window[kCGWindowNumber as String] as? Int ?? 0)
        }
    }

    /// Down to the first ordinary window: the ones above it may be overlays that let the mouse through.
    static func owners(at point: CGPoint, in windows: [ScreenWindow], ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> [pid_t] {
        let hits = windows.filter { $0.frame.contains(point) && $0.alpha > 0 && $0.pid != ownPID }
        let ordinary = hits.firstIndex { $0.layer == 0 } ?? hits.endIndex
        return hits.prefix(ordinary + 1).map(\.pid)
    }

    static func menuOwners(in windows: [ScreenWindow]) -> [pid_t] {
        let menu = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return windows.filter { $0.layer == menu && $0.alpha > 0 }.map(\.pid)
    }
}

/// Abstracts live OS interactions used during consent capture, verification, and action execution.
/// Default implementations call `ActuationAX`, `NSWorkspace`, `InputController`, and `AppLauncher`;
/// tests replace it with synthetic fakes to verify before/after changes with zero real side effects.
@MainActor
struct ActuationConsentEnvironment {
    var frontmostApp: @MainActor () -> (pid: Int32, name: String, bundleID: String?)?
    var ownPID: @MainActor () -> Int32
    var uptime: () -> TimeInterval
    var captureSnapshot: @MainActor (_ request: ConsentCaptureRequest) async -> ConsentReadResult
    var hitElement: @MainActor (_ point: CGPoint) async -> ActuationAX.HitElement?
    var focusedField: @MainActor () async -> ActuationAX.FocusedField
    /// The live system resolves ownership before reading field labels. Tests supply a synthetic focus.
    var taskFocusedField: (@MainActor (pid_t, Float) async throws -> ActuationAX.FocusedField?)?
    var keyTarget: @MainActor (_ key: String) async -> LiveKeyCheck.Target?
    var elementIdentity: @MainActor (_ element: AXUIElement) -> ActuationAX.Identity?
    var dialogText: @MainActor (_ element: AXUIElement) async -> String?
    var coverage: @MainActor (_ point: CGPoint, _ element: AXUIElement, _ pid: pid_t) -> ActuationAX.Coverage
    var waitForSettle: @MainActor (_ duration: Duration) async -> Void
    /// Sleeps for `duration` while honoring task cancellation, used for the shared 15 s `freeze()` deadline.
    /// Tests replace this with a deterministic manual clock so timeout tests never depend on wall-clock time.
    var sleepForFreezeTimeout: @MainActor (_ duration: Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration)
    }
    var describeField: @MainActor (_ element: AXUIElement) async -> ActuationAX.FocusedField = { await ActuationAX.describeField($0) }
    var currentFrame: @MainActor (_ element: AXUIElement) -> ActuationAX.FrameReading = { ActuationAX.currentFrame(of: $0) }
    var textState: @MainActor (_ element: AXUIElement) async -> ActuationAX.TextState? = { await ActuationAX.textState(of: $0) }
    /// Whether an element is text that can be edited now. Nil when the app doesn't say.
    var isEditableText: @MainActor (_ element: AXUIElement) async -> Bool? = { await ActuationAX.isEditableText($0) }
    /// The sheet, popover or dialog around a button, for gate 3 of a task from an agent.
    var dialogAround: @MainActor (_ element: AXUIElement) async -> ActuationAX.DialogReading = { await ActuationAX.dialog(around: $0) }
    /// What is written in the list row or cell at a point, or in the element there. Nil when it couldn't be read to the end.
    var textsAround: @MainActor (_ point: CGPoint) async -> [String]? = { await ActuationAX.texts(around: $0) }
    /// Reads the section around the button of a request with `OperationSection.read`, on the budget it is given: the time and
    /// the elements it takes to find the button count, too. Nil in the app: no reader of real windows has been confirmed
    /// (Preview 11, trial 5), so a window that can't be read whole stops the action there. Only tests set it.
    var readOperationSection: (@MainActor (_ request: ConsentCaptureRequest, _ budget: OperationSection.Budget) async
        -> Result<OperationSection.Reading, OperationSection.Refusal>)?
    /// A fresh budget for each attempt, one for the question and one for the check right before the click.
    var operationBudget: @MainActor () -> OperationSection.Budget = { .init() }
    /// The Accessibility calls that press and focus.
    var acting: ActuationAX.Acting = .live
    /// Moves the keyboard focus without a click; false when the app refuses. Tests answer with this instead of `acting`.
    var focusElement: (@MainActor (_ element: AXUIElement) async -> Bool)?
    var focusRelation: @MainActor (_ focused: AXUIElement?, _ target: AXUIElement) async -> SetFocusCheck.FocusRelation = {
        await ActuationAX.relation(of: $0, to: $1)
    }
    var hits: @MainActor (_ element: AXUIElement, _ point: CGPoint) -> Bool = { ActuationAX.hits($0, at: $1) }
    /// Nil when it couldn't be read to the end.
    var isInsideWebArea: @MainActor (_ element: AXUIElement) async -> Bool? = { await ActuationAX.isInsideWebArea($0) }
    /// The window and element the keys go to, and with `readsPage` the web pages around them. Asked only in terminals and
    /// browsers.
    var keyFocus: @MainActor (_ readsPage: Bool) async -> ActuationAX.KeyFocus = { await ActuationAX.keyFocus(readsPage: $0) }
    var clipboard: @MainActor () -> ActuationClipboard = { .current() }
    /// Whether a menu item is the app's Paste, whatever it is called. Nil when it couldn't be read.
    var menuItemPastes: @MainActor (_ element: AXUIElement) async -> Bool? = { await ActuationAX.menuItemPastes($0) }
    /// Presses a menu item via Accessibility (`AXPress`). Tests answer with this instead of `acting`, to simulate `.performed` or
    /// `.timedOut`.
    var pressMenuItem: (@MainActor (_ element: AXUIElement) async -> ActuationAX.PressOutcome)?
    /// The processes whose windows are at a point, front to back, from the window server: for apps that don't say what is there.
    /// Nil when the list couldn't be read; empty where there is no window.
    var windowOwners: @MainActor (_ point: CGPoint) -> [pid_t]? = { point in
        let windows = ScreenWindow.all()
        return windows.isEmpty ? nil : ScreenWindow.owners(at: point, in: windows)
    }
    /// The apps with a menu open, in the menu bar or anywhere else.
    var menuOwners: @MainActor () -> [pid_t] = { ScreenWindow.menuOwners(in: ScreenWindow.all()) }
    /// Nil for an unknown process.
    var bundleID: @MainActor (_ pid: pid_t) -> String? = { $0 > 0 ? NSRunningApplication(processIdentifier: $0)?.bundleIdentifier : nil }
    /// Cheap enough for the very last moment before a key.
    var clipboardChangeCount: @MainActor () -> Int = { NSPasteboard.general.changeCount }
    /// Whether `field` names itself a terminal (e.g. an xterm in a code editor or browser). Nil when unreadable.
    var isTerminalField: @MainActor (_ field: ActuationAX.FocusedField) async -> Bool? = { field in
        T3PromptFieldClassifier.isTerminal(T3FocusedFieldMetadata(description: field.labels.joined(separator: " ")))
    }
    /// What a Return does in `field`. Nil in apps where the usual rules hold. The default only knows the labels.
    var returnField: @MainActor (_ field: ActuationAX.FocusedField, _ bundleID: String?) async -> ReturnField? = { field, bundleID in
        guard let bundleID, ReturnField.liveApps.contains(bundleID) else { return nil }
        return ReturnField.classify(T3FocusedFieldMetadata(role: field.role, description: field.labels.joined(separator: " ")),
                                    security: field.security, bundleID: bundleID)
    }
    /// The variants whose bounded read was confirmed on the real app. None so far (Preview 11, trial 5): a Return in a chat stops,
    /// and an embedded terminal keeps the question of Preview 10.
    var sectionVariants: Set<SectionRead.Variant> = []
    /// Reads the section around a focused field with `SectionRead`, on the budget it is given. Asked only for `sectionVariants`.
    var readSection: @MainActor (_ surface: SectionRead.Surface, _ field: AXUIElement, _ bundleID: String?, _ budget: SectionRead.Budget) async
        -> Result<SectionRead.Contents, SectionRead.Stop> = { _, _, _, _ in .failure(.noSection) }
    /// `focusedField` with its `returnField`, and `keyTarget`, for the attempt that reads a section: every element they ask counts in
    /// its budget. Nil when the budget didn't last or nothing could be told.
    var sectionField: @MainActor (_ bundleID: String, _ budget: SectionRead.Budget) async
        -> (field: ActuationAX.FocusedField, kind: ReturnField?)? = { _, _ in nil }
    var sectionKeyTarget: @MainActor (_ key: String, _ budget: SectionRead.Budget) async -> LiveKeyCheck.Target? = { _, _ in nil }
    /// A fresh budget for each attempt, one for the question and one for the check right before the key.
    var sectionBudget: @MainActor () -> SectionRead.Budget = { .init() }
    /// Translates a character `KeyCombo` (including Shift/Option) to the character it inserts, or nil if unknown.
    var keyCharacter: @MainActor (_ combo: KeyCombo) -> String? = { KeyCodes.usCharacter(for: $0) }
    /// macOS version used to decide whether per-app Accessibility denial exists (only macOS 27.3+).
    var osVersion: @MainActor () -> PermissionOSVersion = { .current }
    /// Whether macOS Accessibility permission is granted. Defaults to `true` in synthetic test environments;
    /// `.live` reads `AXIsProcessTrusted()`.
    var isAccessibilityTrusted: @MainActor () -> Bool = { true }
    /// Whether macOS explicitly denied AX control of `pid` (`AXError.apiDisabled`) on macOS 27.3+ despite overall
    /// Accessibility trust. Runs off the main thread in `.live` so a hung app never stalls the UI.
    var isAppControlDenied: @MainActor (_ pid: pid_t) async -> Bool = { _ in false }

    /// The app in front with its real process, also when macOS reports -1 for it.
    static func frontApp(_ probe: FrontAppProbe = FrontAppProbe()) -> (pid: Int32, name: String, bundleID: String?)? {
        FrontApp.known(probe).map { (pid: $0.pid, name: $0.name ?? L10n.tr("risk.app_fallback"), bundleID: $0.bundleID) }
    }

    static let live: ActuationConsentEnvironment = live(permissions: nil)

    static func live(permissions: PermissionsProviding?) -> ActuationConsentEnvironment {
        ActuationConsentEnvironment(
            frontmostApp: { ActuationConsentEnvironment.frontApp() },
            ownPID: { ProcessInfo.processInfo.processIdentifier },
            uptime: { ProcessInfo.processInfo.systemUptime },
            captureSnapshot: { request in
                await ActuationAX.captureConsentSnapshot(
                    operation: request.operation,
                    operationDetail: request.operationDetail,
                    rawOperationPayload: request.rawOperationPayload,
                    isRisky: request.isRisky,
                    salt: request.salt,
                    elementID: request.elementID,
                    axElement: request.axElement,
                    point: request.point,
                    typedText: request.typedText,
                    typedTextIsSensitive: request.typedTextIsSensitive,
                    expectedApp: request.expectedApp,
                    isKeyAction: request.isKeyAction,
                    keyName: request.keyName,
                    allowMissingWindow: request.allowMissingWindow,
                    isBrowserChatSend: request.isBrowserChatSend,
                    replacesFieldText: request.replacesFieldText,
                    leavesWindowUnread: request.leavesWindowUnread,
                    scope: request.scope,
                    followedByReturn: request.followedByReturn,
                    notes: request.notes,
                    looksForDialog: request.looksForDialog
                )
            },
            hitElement: { point in await ActuationAX.hitElement(at: point) },
            focusedField: { await ActuationAX.focusedField() },
            taskFocusedField: TaskAX.focusedField,
            keyTarget: { key in await ActuationAX.keyTarget(for: key) },
            elementIdentity: { element in ActuationAX.identity(of: element) },
            dialogText: { element in await ActuationAX.dialogText(of: element) },
            coverage: { point, element, pid in ActuationAX.coverage(at: point, of: element, pid: pid) },
            waitForSettle: { duration in try? await Task.sleep(for: duration) },
            isTerminalField: { field in await FieldPaste.isTerminalField(for: field) },
            returnField: { field, bundleID in await ReturnField.live(field, bundleID: bundleID) },
            sectionField: { bundleID, budget in await ActuationAX.sectionField(bundleID: bundleID, within: budget) },
            sectionKeyTarget: { key, budget in await ActuationAX.keyTarget(for: key, within: budget) },
            keyCharacter: { combo in ActuationKeyboardLayout.shared.character(for: combo) },
            osVersion: { permissions?.osVersion ?? .current },
            isAccessibilityTrusted: { permissions?.accessStatus(.accessibility).isGranted ?? AXIsProcessTrusted() },
            isAppControlDenied: { pid in
                await ActuationAX.appControlDeniedAsync(pid: pid, osVersion: permissions?.osVersion ?? .current)
            }
        )
    }
}

/// Optional input/launcher seams used only in synthetic tests so no real CGEvent or NSWorkspace call fires.
@MainActor
struct ActuationInputHooks {
    var mouseLocation: (@MainActor () -> CGPoint)?
    var moveMouse: (@MainActor (CGPoint, TimeInterval) async -> Void)?
    var click: (@MainActor (CGPoint, MouseButton, Int, [KeyModifier]) async -> Void)?
    /// The last argument answers where to let go, asked right before that.
    var drag: (@MainActor (CGPoint, CGPoint, TimeInterval, @MainActor () async -> CGPoint) async -> Void)?
    var scroll: (@MainActor (CGPoint?, Int, Int) async -> Void)?
    var type: (@MainActor (String) async -> Void)?
    var press: (@MainActor ([KeyCombo]) async -> Void)?
    var willPaste: (@MainActor (String) -> Bool)?
    var unknownKeys: (@MainActor ([KeyCombo]) -> [String])?
    var openTarget: (@MainActor (String, (String) async throws -> Void) async throws -> AppLauncher.OpenResult)?
    var openWebPageInCurrentTab: (@MainActor (URL, AppLauncher.FrontBrowser) async throws -> Bool)?
    var openWebPage: (@MainActor (URL, AppLauncher.FrontBrowser) async throws -> AppLauncher.OpenResult)?
    var frontmostBrowser: (@MainActor () -> AppLauncher.FrontBrowser?)?
}
