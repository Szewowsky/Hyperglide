import AppKit
import ApplicationServices
import GlideCore

/// Accessibility helpers for the executor.
///
/// Every query sets a short per-element messaging timeout first, so an unresponsive app can
/// stall a call for at most a fraction of a second instead of the 6 s system default. The
/// global (system-wide) timeout is never changed, because that would affect perception too.
enum ActuationAX {
    /// Result of re-reading an element's frame.
    enum FrameReading {
        case frame(CGRect)
        /// The element no longer exists.
        case gone
        /// The frame couldn't be read (timeout, unsupported attribute, no permission).
        case unavailable
    }

    enum PressOutcome: Sendable {
        case performed
        /// The press was delivered, but macOS returned `.cannotComplete` (e.g. menu/modal timed out).
        case timedOut
        case unsupported
        case failed
    }

    /// Whether the focused element is a password field.
    enum FieldSecurity: Sendable {
        case secure
        case notSecure
        /// The focus couldn't be read (the app didn't answer, or AX failed): it may be secure.
        case unknown
    }

    /// The keyboard focus at one moment.
    struct FocusedField: @unchecked Sendable {
        /// nil when nothing is focused, the focus is in Glide, or it couldn't be read.
        var element: AXUIElement?
        var role: String?
        var security: FieldSecurity
        /// The field's title, description and placeholder and the text of the element that labels it, as far
        /// as it has them; its help text only when it has none of those.
        var labels: [String] = []

        /// A password field, by its kind or by its label (a password shown as plain text is an
        /// ordinary text field, a table cell or a custom editor). The label doesn't count on something
        /// that clearly takes no text, so a "Forgot password?" button or a "Passwords" window is not one.
        /// A label that was read counts even when the rest of the reading failed (`.unknown`).
        var isPassword: Bool {
            if security == .secure { return true }
            if let role, SetFocusCheck.neverTakesText(role: role) { return false }
            return labels.contains(where: ConsentGuard.isPasswordLabel)
        }

        /// Both readings name the same (known) element.
        func isSameElement(as other: FocusedField) -> Bool {
            guard let element, let otherElement = other.element else { return false }
            return CFEqual(element, otherElement)
        }
    }

    /// A text element's length (UTF-16 units) and selection, read together.
    struct TextState: Sendable {
        var length: Int?
        var selectionLocation: Int?
        var selectionLength: Int?

        /// Whether exactly `count` units were inserted since `before`. Both the length and the caret must
        /// be known in both readings and agree.
        func shows(inserted count: Int, since before: TextState) -> Bool {
            guard let length, let oldLength = before.length,
                  let selectionLocation, let oldLocation = before.selectionLocation else { return false }
            return length == oldLength - (before.selectionLength ?? 0) + count
                && selectionLocation == oldLocation + count && (selectionLength ?? 0) == 0
        }
    }

    /// The focused text element and its state just before a paste.
    struct TextProbe: @unchecked Sendable {
        let element: AXUIElement
        let state: TextState
    }

    /// Per-element timeout for frame and focus queries.
    static let queryTimeout: Float = 0.3
    /// Second try for a focus read that timed out. Focus reads run off the main thread, so the
    /// longer limit never stalls the UI.
    static let retryTimeout: Float = 1
    /// Per-element timeout for AXPress. Pressing a menu bar item (or an item that opens a modal)
    /// blocks until the menu or modal closes. The request is already delivered when the timeout
    /// hits, so a timeout counts as performed and this short value just bounds the wait.
    static let pressTimeout: Float = 0.1
    private static let textPoll: Duration = .milliseconds(50)

    /// Returns `true` ONLY on macOS 27.3+ when the target app's bundle still exists on disk and macOS reports
    /// `AXError.apiDisabled` (`-25211`) for `pid`. Runs the AX probe off the main thread so a hung app can never
    /// stall the UI. On macOS 27.0-27.2 returns `false` immediately with zero AX IPC (matching pre-27.3 behavior).
    @MainActor
    static func appControlDeniedAsync(
        pid: pid_t,
        osVersion: PermissionOSVersion = .current,
        bundleExists: @MainActor (pid_t) -> Bool = { appBundleExists(forPID: $0) },
        probe: @escaping @Sendable (pid_t) -> Bool = { probeAppControlDeniedBlocking(pid: $0) }
    ) async -> Bool {
        guard osVersion.hasPerAppAccessibilityScope, pid > 0 else { return false }
        guard bundleExists(pid) else { return false }
        return await Task.detached(priority: .userInitiated) {
            probe(pid)
        }.value
    }

    /// Returns `false` if the running process has a `.app` bundle URL that no longer exists on disk
    /// (for example a helper whose temporary bundle was deleted while running, which yields `-25211` even with full trust).
    @MainActor
    static func appBundleExists(forPID pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        guard let url = app.bundleURL else { return true }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Blocking AX probe; must only be called off the main thread after `osVersion.hasPerAppAccessibilityScope` is verified.
    nonisolated static func probeAppControlDeniedBlocking(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, queryTimeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &value)
        return status == .apiDisabled
    }

    /// Pure classification of an `AXError`: ONLY `.apiDisabled` on macOS 27.3+ for an app whose bundle still exists
    /// means macOS denied per-app Accessibility control. On macOS 27.0-27.2 or for a deleted bundle, never a denial.
    nonisolated static func isAppControlDeniedError(
        _ error: AXError,
        osVersion: PermissionOSVersion = .current,
        appBundleExists: Bool = true
    ) -> Bool {
        guard osVersion.hasPerAppAccessibilityScope else { return false }
        guard appBundleExists else { return false }
        return error == .apiDisabled
    }

    /// The element's live frame in Quartz global points (position and size read in one round trip).
    static func currentFrame(of element: AXUIElement) -> FrameReading {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values)
        if status == .invalidUIElement { return .gone }
        guard status == .success, let list = values as? [AnyObject], list.count == 2 else { return .unavailable }
        guard let position = axValue(list[0]), let size = axValue(list[1]) else { return .unavailable }

        var origin = CGPoint.zero
        var extent = CGSize.zero
        if AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) {
            return .frame(CGRect(origin: origin, size: extent))
        }
        // Per-attribute failures come back as AXValues of type .axError.
        var error = AXError.success
        if AXValueGetValue(position, .axError, &error), error == .invalidUIElement { return .gone }
        return .unavailable
    }

    /// The system-wide keyboard focus and whether it is a password field, read off the main
    /// thread. A read that times out is retried once with a longer limit; a focus that still
    /// can't be read is `.unknown`, never "not secure". Focus inside Glide counts as not
    /// secure: keys sent there never reach another app's password field (and the executor hands
    /// the keyboard back to the controlled app before it reads the focus).
    ///
    /// Equivalent to `AXFocusedUIElement` of the system-wide element, but asked of the focused
    /// application directly so the query can carry its own short timeout.
    @MainActor
    static func focusedField() async -> FocusedField {
        await focusedField(in: FrontApp.known()?.pid)
    }

    /// The same, with the process of the app in front already known (`FrontApp`, for apps macOS reports as -1).
    @MainActor
    static func focusedField(in frontmostPID: pid_t?) async -> FocusedField {
        let context = FocusContext(frontmostPID: frontmostPID, ownPID: ProcessInfo.processInfo.processIdentifier)
        return await Task.detached(priority: .userInitiated) { readFocusedField(context) }.value
    }

    /// Reads any element the way `focusedField` reads the focused one, off the main thread.
    static func describeField(_ element: AXUIElement) async -> FocusedField {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> FocusedField in
            var partial: FocusedField?
            for timeout in [queryTimeout, retryTimeout] {
                guard let field = describe(box.element, using: .live(timeout: timeout)) else { continue }
                if field.security != .unknown || field.isPassword { return field }
                partial = field
            }
            return partial ?? FocusedField(element: box.element, role: nil, security: .unknown)
        }.value
    }

    /// The length and selection of `element`; nil when it reports neither.
    static func textState(of element: AXUIElement) async -> TextState? {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { readTextState(box.element) }.value
    }

    /// The focused text element and its current length and selection, to notice when a paste
    /// has landed. Nil when there is no readable text element outside Glide.
    @MainActor
    static func focusedTextProbe() async -> TextProbe? {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { () -> TextProbe? in
            guard case .element(let element) = lookUpFocus(context, timeout: queryTimeout),
                  let state = readTextState(element) else { return nil }
            return TextProbe(element: element, state: state)
        }.value
    }

    /// Waits until `probe`'s element shows at least half of `count` inserted UTF-16 units (by its
    /// length, or by caret position when it reports no length), i.e. the app has handled the
    /// paste. Half, because apps may drop characters (newlines in a single-line field), and
    /// because a smaller change can come from earlier keystrokes the app was still processing.
    /// Returns false after `timeout` or on cancellation. Runs off the main thread.
    static func waitForInsertion(of count: Int, into probe: TextProbe, timeout: TimeInterval) async -> Bool {
        let needed = max(1, count / 2)
        let base = probe.state
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: textPoll) } catch { return false }
            guard let state = readTextState(probe.element) else { continue }
            if let length = state.length, let baseLength = base.length {
                if length - (baseLength - (base.selectionLength ?? 0)) >= needed { return true }
            } else if let caret = state.selectionLocation, let baseCaret = base.selectionLocation,
                      caret - baseCaret >= needed {
                return true
            }
        }
        return false
    }

    /// Performs AXPress off the main thread if the element supports it.
    static func press(_ element: AXUIElement) async -> PressOutcome {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> PressOutcome in
            AXUIElementSetMessagingTimeout(box.element, pressTimeout)
            var names: CFArray?
            guard AXUIElementCopyActionNames(box.element, &names) == .success,
                  let actions = names as? [String], actions.contains(kAXPressAction) else { return .unsupported }
            switch AXUIElementPerformAction(box.element, kAXPressAction as CFString) {
            case .success: return .performed
            case .cannotComplete: return .timedOut
            default: return .failed
            }
        }.value
    }

    // MARK: - Private

    /// AXUIElement is an immutable CF handle that is safe to use from any thread.
    private struct ElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    /// The frontmost app (fallback for the focused-application lookup) and Glide's own pid,
    /// captured on the main thread for reads that run in the background.
    private struct FocusContext: Sendable {
        let frontmostPID: pid_t?
        let ownPID: pid_t

        @MainActor
        static func current() -> FocusContext {
            FocusContext(frontmostPID: FrontApp.known()?.pid,
                         ownPID: ProcessInfo.processInfo.processIdentifier)
        }
    }

    private enum FocusLookup {
        case element(AXUIElement)
        /// Glide itself has keyboard focus.
        case ownProcess
        /// The app reports no focused element (or doesn't support the attribute).
        case nothing
        /// The app didn't answer in time.
        case timedOut
        /// No focused app, or AX failed (e.g. no permission).
        case failed
    }

    private static func lookUpFocus(_ context: FocusContext, timeout: Float) -> FocusLookup {
        guard let app = focusedApplication(frontmostPID: context.frontmostPID) else { return .failed }
        // Querying our own process could stall until the timeout while the main thread waits.
        var pid: pid_t = 0
        if AXUIElementGetPid(app, &pid) == .success, pid == context.ownPID { return .ownProcess }
        AXUIElementSetMessagingTimeout(app, timeout)
        var focusedRef: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) {
        case .success:
            guard let focused = axElement(focusedRef) else { return .nothing }
            return .element(focused)
        case .cannotComplete:
            return .timedOut
        case .noValue, .attributeUnsupported, .notImplemented, .invalidUIElement:
            return .nothing
        default:
            return .failed
        }
    }

    private static func readFocusedField(_ context: FocusContext) -> FocusedField {
        var partial: FocusedField?
        for timeout in [queryTimeout, retryTimeout] {
            switch lookUpFocus(context, timeout: timeout) {
            case .element(let element):
                // A partial answer gets the second try too, before the kind counts as unknown. A password
                // label in it is enough.
                guard let field = describe(element, using: .live(timeout: timeout)) else { continue }
                if field.security != .unknown || field.isPassword { return field }
                partial = field
            case .ownProcess, .nothing:
                return FocusedField(element: nil, role: nil, security: .notSecure)
            case .timedOut:
                continue
            case .failed:
                return FocusedField(element: nil, role: nil, security: .unknown)
            }
        }
        return partial ?? FocusedField(element: nil, role: nil, security: .unknown)
    }

    /// The two kinds of accessibility reads `describe` makes; tests answer them.
    struct FieldReader {
        var values: (_ element: AXUIElement, _ attributes: [String]) -> (status: AXError, values: [AnyObject])
        var value: (_ element: AXUIElement, _ attribute: String) -> (status: AXError, value: AnyObject?)
        /// The app that the element belongs to.
        var bundleID: (_ element: AXUIElement) -> String? = { _ in nil }

        static func live(timeout: Float) -> FieldReader {
            FieldReader(values: { element, attributes in
                AXUIElementSetMessagingTimeout(element, timeout)
                var values: CFArray?
                let status = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray,
                                                                    AXCopyMultipleAttributeOptions(), &values)
                return (status, values as? [AnyObject] ?? [])
            }, value: { element, attribute in
                AXUIElementSetMessagingTimeout(element, timeout)
                var value: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                return (status, value)
            }, bundleID: { element in
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success else { return nil }
                return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            })
        }
    }

    /// A read that says for sure what the attribute is, or that there is none.
    private static func isSettled(_ status: AXError) -> Bool {
        status == .success || status == .noValue || status == .attributeUnsupported
    }

    /// Role, secure-ness and labels of an element; nil when it didn't answer in time or went away
    /// mid-read (focus moved), so the caller tries again. Every label that could be read is kept; when
    /// any read failed, the kind of an otherwise ordinary field is unknown.
    static func describe(_ element: AXUIElement, using read: FieldReader) -> FocusedField? {
        let basic = read.values(element, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                          kAXPlaceholderValueAttribute])
        var field: FocusedField
        switch basic.status {
        case .success: field = focusedField(element, values: basic.values, bundleID: { read.bundleID(element) })
        case .cannotComplete, .invalidUIElement: return nil
        default: field = FocusedField(element: element, role: nil, security: .unknown)
        }
        // More labels can't change a protected field, or something that takes no text.
        if field.security == .secure { return field }
        if let role = field.role, SetFocusCheck.neverTakesText(role: role) { return field }

        var allSettled = true
        func text(_ element: AXUIElement, _ attribute: String) -> String? {
            let answer = read.value(element, attribute)
            if !isSettled(answer.status) || (answer.status == .success && !(answer.value is String)) { allSettled = false }
            return answer.status == .success ? answer.value as? String : nil
        }
        var linked: [String] = []
        let link = read.value(element, kAXTitleUIElementAttribute)
        if link.status == .success, let title = axElement(link.value) {
            // The separate label beside the field. Its value is read only when it is static text.
            let answer = read.values(title, [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
            if answer.status == .success, answer.values.count == 3 {
                if answer.values.contains(where: isUnsettledAXError) { allSettled = false }
                linked = answer.values.dropFirst().compactMap { $0 as? String }
                if answer.values[0] as? String == kAXStaticTextRole, let value = text(title, kAXValueAttribute) { linked.append(value) }
            } else {
                allSettled = false
            }
        } else if link.status == .success || !isSettled(link.status) {
            allSettled = false
        }
        field = adding(linked: linked, help: text(element, kAXHelpAttribute), to: field)
        if !allSettled { field.security = .unknown }
        return field
    }

    /// Adds the labels that take further reads. Help is often a sentence about the whole form ("Enter your
    /// e-mail and password"), so it counts only for a field without any other label, as in the element list.
    static func adding(linked: [String], help: @autoclosure () -> String?, to field: FocusedField) -> FocusedField {
        var result = field
        result.labels += linked
        if result.labels.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }), let help = help() {
            result.labels.append(help)
        }
        return result
    }

    /// Builds the reading from role, subrole, title, description and placeholder, in that order. An
    /// attribute the field doesn't have is fine; one that failed to read leaves the kind unknown.
    static func focusedField(_ element: AXUIElement, values: [AnyObject],
                             bundleID: () -> String? = { nil }) -> FocusedField {
        guard values.count == 5 else { return FocusedField(element: element, role: nil, security: .unknown) }
        let secure = kAXSecureTextFieldSubrole as String
        let security: FieldSecurity
        if values.prefix(2).contains(where: { ($0 as? String) == secure }) {
            security = .secure
        } else {
            // Apple Notes always fails on the description of a note's text area. Only that app, role, attribute and
            // error are let through; everything else that failed to read leaves the kind unknown.
            let isUnknown = values.enumerated().contains { index, value in
                guard isUnsettledAXError(value) else { return false }
                return !(index == 3 && axError(value) == .failure && values[0] as? String == kAXTextAreaRole
                         && bundleID() == "com.apple.Notes")
            }
            security = isUnknown ? .unknown : .notSecure
        }
        return FocusedField(element: element, role: values[0] as? String, security: security,
                            labels: values.dropFirst(2).compactMap { $0 as? String })
    }

    /// Length and selection of a text element; nil if it reports neither.
    private static func readTextState(_ element: AXUIElement) -> TextState? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 2 else { return nil }
        let length = (list[0] as? NSNumber)?.intValue
        var range = CFRange()
        var hasRange = false
        if let value = axValue(list[1]) { hasRange = AXValueGetValue(value, .cfRange, &range) }
        guard length != nil || hasRange else { return nil }
        return TextState(length: length,
                         selectionLocation: hasRange ? range.location : nil,
                         selectionLength: hasRange ? range.length : nil)
    }

    /// Nil when the app in front has no real process (macOS reports -1 for some apps): nothing it answers is known to be its.
    private static func focusedApplication(frontmostPID: pid_t?) -> AXUIElement? {
        if let frontmostPID, frontmostPID <= 0 { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
           let app = axElement(appRef) {
            return app
        }
        guard let frontmostPID else { return nil }
        return AXUIElementCreateApplication(frontmostPID)
    }

    private static func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func axValue(_ object: AnyObject) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        return (object as! AXValue)
    }
}

// MARK: - Re-checking a target

extension ActuationAX {
    /// An element's role, name and enabled state as it is now.
    struct Identity {
        var role: String?
        var title: String?
        var description: String?
        /// `AXEnabled`; nil when the element doesn't report it.
        var enabled: Bool?

        /// The name a person sees: the title, else the description.
        var label: String? {
            for candidate in [title, description] {
                if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
            }
            return nil
        }
    }

    /// Reads role, title, description and enabled state in one round trip; nil when the element can't be read.
    static func identity(of element: AXUIElement) -> Identity? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 4,
              !list.contains(where: isFatalAXError) else { return nil }
        func string(_ object: AnyObject) -> String? { object as? String }
        return Identity(role: string(list[0]), title: string(list[1]), description: string(list[2]),
                        enabled: boolValue(list[3]))
    }

    /// What is on top at `point` compared with the element about to be clicked.
    enum Coverage {
        case clear
        /// Another app's window is on top (a dialog, a notification, a window that moved).
        case coveredByApp(String)
        /// Another window of the same app is on top (a popover, a new window).
        case coveredByWindow(String?)
        /// A sheet of the target's own window is open and takes the click (a sheet reports its parent
        /// as its window, so this is told apart by the elements' top-level elements).
        case coveredBySheet
        /// Couldn't tell (no hit, Glide's own overlay on top, an element without a window).
        case unknown
    }

    /// Hit-tests `point` and compares the element found there with `element` (of process `pid`).
    static func coverage(at point: CGPoint, of element: AXUIElement, pid: pid_t) -> Coverage {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, queryTimeout)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef else { return .unknown }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hit, &hitPID) == .success else { return .unknown }
        if hitPID == ProcessInfo.processInfo.processIdentifier { return .unknown }
        if hitPID != pid {
            let name = NSRunningApplication(processIdentifier: hitPID)?.localizedName ?? "another app"
            // The Dock and the menu bar sit above everything; elements there have their own pid.
            return .coveredByApp(name)
        }
        guard let hitWindow = window(of: hit), let targetWindow = window(of: element) else { return .unknown }
        if CFEqual(hitWindow, targetWindow) {
            // The target itself under the point (the usual click) can't be behind anything.
            return !CFEqual(hit, element) && isBehindSheet(target: element, hit: hit) ? .coveredBySheet : .clear
        }
        AXUIElementSetMessagingTimeout(hitWindow, queryTimeout)
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(hitWindow, kAXTitleAttribute as CFString, &titleRef)
        let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .coveredByWindow(title?.isEmpty == false ? title : nil)
    }

    private static func window(of element: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &ref) == .success else { return nil }
        return axElement(ref)
    }

    /// Whether the point hits a sheet while the target is in the window behind it: their top-level
    /// elements (window, sheet or drawer) differ and the hit's is a sheet. False when a read fails.
    private static func isBehindSheet(target: AXUIElement, hit: AXUIElement) -> Bool {
        guard let hitTop = attributeElement(hit, kAXTopLevelUIElementAttribute),
              let targetTop = attributeElement(target, kAXTopLevelUIElementAttribute),
              !CFEqual(hitTop, targetTop) else { return false }
        return stringAttribute(hitTop, kAXRoleAttribute) == kAXSheetRole
    }

    private static func attributeElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return axElement(ref)
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    /// A boolean attribute value from a batched read (CFBoolean or a number); nil for anything else,
    /// including the in-place error a batched read gives for an unsupported attribute.
    private static func boolValue(_ object: AnyObject) -> Bool? {
        let type = CFGetTypeID(object)
        if type == CFBooleanGetTypeID() { return CFBooleanGetValue((object as! CFBoolean)) }
        if type == CFNumberGetTypeID() { return (object as? NSNumber)?.boolValue }
        return nil
    }
}

// MARK: - What Return or Space would press

extension ActuationAX {
    /// Elements visited, and texts kept, while reading a sheet's or window's text.
    private static let maxTextVisits = 60
    private static let maxTexts = 40
    /// Total time the key check may spend reading. Each read is capped by `queryTimeout`, but the
    /// sheet search and text walk share this limit. An incomplete read stops the key.
    private static let keyTargetBudget: UInt64 = 400_000_000
    /// For the buttons around a hit element. Each step is one short read, so only a stuck app comes near it.
    private static let controlsBudget: UInt64 = 200_000_000

    /// A deadline for the key check's reads.
    private struct ReadBudget {
        let deadline: UInt64

        init(nanoseconds: UInt64) { deadline = DispatchTime.now().uptimeNanoseconds + nanoseconds }

        var isSpent: Bool { DispatchTime.now().uptimeNanoseconds >= deadline }
    }

    /// The focused element and the default button of the sheet or window the keys go to, read live
    /// off the main thread with the short query timeout. The container's text is read only when it
    /// could change the answer (`LiveKeyCheck.needsContainerText`). Nil stops the key when focus
    /// or the default action could not be verified.
    @MainActor
    static func keyTarget(for key: String) async -> LiveKeyCheck.Target? {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { readKeyTarget(context, key: key) }.value
    }

    private static func readKeyTarget(_ context: FocusContext, key: String) -> LiveKeyCheck.Target? {
        let budget = ReadBudget(nanoseconds: keyTargetBudget)
        var focused: UIElementInfo?
        var container: AXUIElement?
        var focusedElement: AXUIElement?
        switch lookUpFocus(context, timeout: queryTimeout) {
        case .element(let element):
            focusedElement = element
            guard let read = readFocusedForKeys(element) else { return nil }
            focused = read.info
            container = read.topLevel
        case .nothing:
            break
        case .ownProcess, .timedOut, .failed:
            return nil
        }
        // Space, or Return in a text area, presses at most the focused element: when that is not a
        // button that could accept a warning, nothing more can change the answer (typing a note line
        // by line, or Space to scroll, costs two reads).
        let wantsDefault = LiveKeyCheck.defaultButtonCounts(key: key, focused: focused)
        guard wantsDefault || LiveKeyCheck.needsContainerText(key: key, focused: focused, defaultButton: nil) else {
            return LiveKeyCheck.Target(focused: focused, defaultButton: nil)
        }
        if container == nil, !budget.isSpent, let app = focusedApplication(frontmostPID: context.frontmostPID) {
            container = attributeElement(app, kAXFocusedWindowAttribute)
        }
        guard let container, let active = activeContainer(container, budget: budget) else { return nil }
        var target = LiveKeyCheck.Target(focused: focused, defaultButton: nil)
        if wantsDefault {
            switch defaultButton(in: active) {
            case .unreadable: return nil
            case .absent: break
            case .found(_, let info): target.defaultButton = info
            }
        }
        guard !budget.isSpent else { return nil }
        if LiveKeyCheck.needsContainerText(key: key, focused: focused, defaultButton: target.defaultButton) {
            // A dialog of a web page isn't in the window's own text, which stops at the page. Both count: the key may press the
            // focused button in the one or the default button of the other.
            var texts = [containerText(active, budget: budget)]
            if let layer = focusedElement.flatMap({ warningLayer(around: $0) }), !CFEqual(layer, active) {
                texts.append(containerText(layer, budget: budget))
            }
            target.containerText = LiveKeyCheck.decisiveText(texts.compactMap { $0 })
        }
        return budget.isSpent ? nil : target
    }

    enum DefaultButtonRead {
        case absent
        case found(AXUIElement, UIElementInfo)
        case unreadable
    }

    static func defaultButtonRead(status: AXError, value: CFTypeRef?) -> DefaultButtonRead {
        if status == .noValue { return .absent }
        guard status == .success, let element = axElement(value), let info = buttonInfo(element),
              !info.label.isEmpty else { return .unreadable }
        return .found(element, info)
    }

    private static func defaultButton(in container: AXUIElement) -> DefaultButtonRead {
        AXUIElementSetMessagingTimeout(container, queryTimeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(container, kAXDefaultButtonAttribute as CFString, &value)
        return defaultButtonRead(status: status, value: value)
    }

    /// The focused element as the key check sees it, and its top-level element (window or sheet).
    private static func readFocusedForKeys(_ element: AXUIElement) -> (info: UIElementInfo, topLevel: AXUIElement?)? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXEnabledAttribute, kAXTopLevelUIElementAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 6, list[0] is String,
              !list.contains(where: isFatalAXError) else { return nil }
        let identity = Identity(role: list[0] as? String, title: list[2] as? String, description: list[3] as? String,
                                enabled: boolValue(list[4]))
        let info = UIElementInfo(id: 0, role: identity.role ?? "", subrole: list[1] as? String, label: identity.label ?? "",
                                 frame: .zero, enabled: identity.enabled ?? true, focused: true)
        return (info, axElement(list[5]))
    }

    /// A button's role, name and enabled state, for the default button.
    private static func buttonInfo(_ element: AXUIElement) -> UIElementInfo? {
        guard let identity = identity(of: element), let role = identity.role else { return nil }
        return UIElementInfo(id: 0, role: role, label: identity.label ?? "", frame: .zero, enabled: identity.enabled ?? true)
    }

    /// Return the sheet that would receive the key, or the window when the search found no sheet.
    private static func activeContainer(_ window: AXUIElement, budget: ReadBudget) -> AXUIElement? {
        guard !budget.isSpent, let role = stringAttribute(window, kAXRoleAttribute) else { return nil }
        guard role == kAXWindowRole else { return window }
        var array: CFArray?
        guard AXUIElementCopyAttributeValues(window, kAXChildrenAttribute as CFString, 0, maxConsentVisits + 1,
                                             &array) == .success,
              let children = array as? [AnyObject], children.count <= maxConsentVisits else { return nil }
        for child in children.reversed() {
            guard !budget.isSpent, let element = axElement(child),
                  let role = stringAttribute(element, kAXRoleAttribute) else { return nil }
            if role == kAXSheetRole { return element }
        }
        return budget.isSpent ? nil : window
    }

    /// The title and first texts of a sheet or window (`ElementLayers.dialogText`), from a bounded
    /// breadth-first walk that never enters a password field or a web page. Nil when it has none.
    private static func containerText(_ container: AXUIElement, budget: ReadBudget) -> String? {
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute,
                          kAXChildrenAttribute] as CFArray
        var title: String?
        var texts: [String] = []
        var queue = [container]
        var head = 0
        while head < queue.count, head < maxTextVisits, texts.count < maxTexts, !budget.isSpent {
            let element = queue[head]
            head += 1
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [AnyObject], list.count == 5 else { continue }
            let role = list[0] as? String
            let subrole = list[1] as? String
            if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole || role == "AXWebArea" { continue }
            if head == 1 {
                title = list[3] as? String
            } else if role == kAXStaticTextRole, let text = (list[2] as? String) ?? (list[3] as? String) {
                texts.append(text)
            }
            let room = maxTextVisits - queue.count
            if room > 0, let children = list[4] as? [AnyObject] {
                queue.append(contentsOf: children.lazy.compactMap(axElement).prefix(room))
            }
        }
        return ElementLayers.dialogText(title: title, texts: texts)
    }
}

// MARK: - Focusing a field

extension ActuationAX {
    /// Asks the app to give `element` keyboard focus (`AXFocused` = true), off the main thread.
    /// True when the app accepted the request; the caller still reads the focus back, because
    /// accepting doesn't always mean the element got it (and AX focus never activates an app).
    static func setFocused(_ element: AXUIElement) async -> Bool {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            AXUIElementSetMessagingTimeout(box.element, queryTimeout)
            return AXUIElementSetAttributeValue(box.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        }.value
    }

    /// How `focused` relates to `target`: the same element, inside it or around it (within
    /// `maxHops` parents: a combo box and its inner text field), different, or unknown when no
    /// focused element was read. The parent walks run off the main thread and stop at the window.
    static func relation(of focused: AXUIElement?, to target: AXUIElement,
                         maxHops: Int = 4) async -> SetFocusCheck.FocusRelation {
        guard let focused else { return .unknown }
        if CFEqual(focused, target) { return .same }
        let focusedBox = ElementBox(element: focused)
        let targetBox = ElementBox(element: target)
        return await Task.detached(priority: .userInitiated) { () -> SetFocusCheck.FocusRelation in
            if hasAncestor(focusedBox.element, equalTo: targetBox.element, maxHops: maxHops) { return .inside }
            if hasAncestor(targetBox.element, equalTo: focusedBox.element, maxHops: maxHops) { return .around }
            return .different
        }.value
    }

    /// Whether `element` sits inside a web page (an `AXWebArea` among its parents, up to the
    /// window). Nil when the walk couldn't finish: a read failed or it took more than `maxHops`
    /// parents (web form fields sit deep). Callers treat nil as "maybe inside a page".
    static func isInsideWebArea(_ element: AXUIElement, maxHops: Int = 30) async -> Bool? {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> Bool? in
            var current = box.element
            for _ in 0..<maxHops {
                guard let step = roleAndParent(of: current) else { return nil }
                if step.role == "AXWebArea" { return true }
                if step.role == kAXWindowRole || step.role == kAXApplicationRole { return false }
                // The chain broke before reaching the window: unknown, not "outside a page".
                guard let parent = step.parent else { return nil }
                current = parent
            }
            return nil
        }.value
    }

    /// The window, the element and the web pages that have the keyboard at one moment.
    struct KeyFocus: @unchecked Sendable {
        var window: AXUIElement?
        /// Nil also when the app says that nothing is focused, as terminals that draw their own text do.
        var element: AXUIElement?
        /// Nil when it wasn't asked for.
        var page: FocusedPage?
        /// The app answered and told its window.
        var isRead = false

        func isSame(as other: KeyFocus) -> Bool {
            func same(_ one: AXUIElement?, _ two: AXUIElement?) -> Bool {
                guard let one, let two else { return one == nil && two == nil }
                return CFEqual(one, two)
            }
            return same(window, other.window) && same(element, other.element) && page == other.page
        }
    }

    @MainActor
    static func keyFocus(readsPage: Bool) async -> KeyFocus {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { () -> KeyFocus in
            var focus = KeyFocus()
            for timeout in [queryTimeout, retryTimeout] {
                focus = readKeyFocus(context, readsPage: readsPage, timeout: timeout)
                if focus.isRead, focus.page?.kind != .unknown { break }
            }
            return focus
        }.value
    }

    private static func readKeyFocus(_ context: FocusContext, readsPage: Bool, timeout: Float) -> KeyFocus {
        var focus = KeyFocus(page: readsPage ? FocusedPage() : nil)
        switch lookUpFocus(context, timeout: timeout) {
        case .element(let element):
            focus.element = element
            focus.window = window(of: element)
            if readsPage { focus.page = webPages(around: element).page }
            focus.isRead = focus.window != nil
        case .nothing:
            focus.window = focusedApplication(frontmostPID: context.frontmostPID).flatMap { attributeElement($0, kAXFocusedWindowAttribute) }
            focus.isRead = focus.window != nil
        case .ownProcess, .timedOut, .failed:
            break
        }
        return focus
    }

    private static func webPages(around element: AXUIElement) -> FocusedPage.Walk<AXUIElement> {
        let budget = ReadBudget(nanoseconds: keyTargetBudget)
        return FocusedPage.walk(from: element, step: { current in
            guard !budget.isSpent, let step = roleAndParent(of: current) else { return nil }
            return FocusedPage.Step(role: step.role, subrole: step.subrole, parent: step.parent)
        }, url: { area in
            AXUIElementSetMessagingTimeout(area, queryTimeout)
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(area, kAXURLAttribute as CFString, &ref) == .success else { return nil }
            return (ref as? URL) ?? (ref as? String).flatMap { URL(string: $0) }
        })
    }

    /// How far beside the message field the conversation's heading may start: over the buttons at the field's edge, not
    /// over the list of chats.
    private static let headingMargin: CGFloat = 120
    private static let headingBudget: UInt64 = 250_000_000

    private static func conversationHeading(around field: AXUIElement, inner: [AXUIElement]) -> String? {
        guard case .frame(let fieldFrame) = currentFrame(of: field) else { return nil }
        let budget = ReadBudget(nanoseconds: headingBudget)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute] as CFArray
        func children(_ element: AXUIElement) -> [AXUIElement] {
            guard !budget.isSpent else { return [] }
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var array: CFArray?
            guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, maxConsentVisits, &array) == .success
            else { return [] }
            return (array as? [AnyObject] ?? []).compactMap(axElement)
        }
        func read(_ element: AXUIElement) -> FocusedPage.Heading? {
            guard !budget.isSpent else { return nil }
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [AnyObject], list.count == 4 else { return nil }
            var heading = FocusedPage.Heading(role: list[0] as? String, subrole: list[1] as? String)
            guard heading.role == "AXHeading", case .frame(let frame) = currentFrame(of: element) else { return heading }
            heading.isAboveField = frame.maxY <= fieldFrame.minY && frame.maxX > fieldFrame.minX - headingMargin
                && frame.minX < fieldFrame.maxX
            // The value of a heading is its level.
            heading.text = [list[2] as? String, list[3] as? String].compactMap { $0 }.first { !$0.isEmpty }
                ?? children(element).lazy.compactMap { stringAttribute($0, kAXValueAttribute) }.first { !$0.isEmpty }
            return heading
        }
        return FocusedPage.conversationHeading(inner: inner, children: children, read: read, isSame: { CFEqual($0, $1) })
    }

    /// The process that owns `element` (no round trip to the app).
    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    /// Walks up from `element` (at most `maxHops` parents, stopping at the window) looking for
    /// `ancestor`.
    private static func hasAncestor(_ element: AXUIElement, equalTo ancestor: AXUIElement, maxHops: Int) -> Bool {
        var current = element
        for _ in 0..<maxHops {
            guard let step = roleAndParent(of: current),
                  step.role != kAXWindowRole, step.role != kAXApplicationRole,
                  let parent = step.parent else { return false }
            if CFEqual(parent, ancestor) { return true }
            current = parent
        }
        return false
    }

    /// Role, subrole and parent in one round trip; nil when the element can't be read.
    private static func roleAndParent(of element: AXUIElement) -> (role: String?, subrole: String?, parent: AXUIElement?)? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 3 else { return nil }
        return (role: list[0] as? String, subrole: list[1] as? String, parent: axElement(list[2]))
    }
}

// MARK: - Live consent snapshots

extension ActuationAX {
    private static let axIdentifierAttribute = "AXIdentifier"
    private static let maxConsentVisits = 120
    private static let consentBudget: UInt64 = 600_000_000
    private static let formControlRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSecureTextField", "AXComboBox", "AXPopUpButton",
        "AXCheckBox", "AXRadioButton", "AXSwitch", "AXDateField", "AXSlider",
    ]
    private static let fatalAXErrors: Set<AXError> = [
        .cannotComplete, .failure, .apiDisabled, .invalidUIElement, .notEnoughPrecision,
    ]

    /// Hit-tested element info for coordinate clicks and drops.
    struct HitElement: @unchecked Sendable {
        var element: AXUIElement
        var pid: pid_t
        var info: UIElementInfo
        var dialog: String?
        /// Its kind and all its labels (`info` has only the first one).
        var field: FocusedField?
        /// The buttons, links and menu items it is inside of, the nearest first: a drop on a button's icon lands on the button.
        var controls: [Control] = []
        /// An element around it could not be read, so `controls` may miss a button.
        var missesControls = false
        /// Set when a drag that starts here only moves this thing.
        var grip: Grip?

        /// What a drag moves without carrying anything to drop: whatever is under the end point gets nothing.
        enum Grip {
            case slider, window
        }

        struct Control {
            var element: AXUIElement
            var info: UIElementInfo
        }
    }

    /// Whether a menu item is Paste by its shortcut (⌘V) or its action, for a menu in any language. Nil when it can't be read.
    @MainActor
    static func menuItemPastes(_ element: AXUIElement) async -> Bool? {
        nonisolated(unsafe) let element = element
        return await Task.detached(priority: .userInitiated) { () -> Bool? in
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            let attributes = [kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute, axIdentifierAttribute] as CFArray
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [AnyObject], list.count == 3, !list.contains(where: isFatalAXError) else { return nil }
            return isPaste(key: list[0] as? String, modifiers: list[1] as? Int, identifier: list[2] as? String)
        }.value
    }

    /// `modifiers` as in `kAXMenuItemCmdModifiersAttribute`: 0 is ⌘ alone.
    nonisolated static func isPaste(key: String?, modifiers: Int?, identifier: String?) -> Bool {
        (key?.lowercased() == "v" && (modifiers ?? 0) == 0) || identifier?.lowercased().hasPrefix("paste") == true
    }

    /// Hit-tests `point` (Quartz global) off the main thread and describes the hit element.
    /// Returns `nil` when nothing outside Glide is hit or the element cannot be read.
    @MainActor
    static func hitElement(at point: CGPoint) async -> HitElement? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return await Task.detached(priority: .userInitiated) { () -> HitElement? in
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, queryTimeout)
            var hitRef: AXUIElement?
            guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
                  let hit = hitRef else { return nil }
            var pid: pid_t = 0
            guard AXUIElementGetPid(hit, &pid) == .success, pid != ownPID else { return nil }
            guard let described = readElementDetails(hit) else { return nil }
            var info = UIElementInfo(id: 0, role: described.role ?? "", subrole: described.subrole,
                                     label: described.label ?? "", frame: .zero,
                                     enabled: described.enabled ?? true)
            let field = describe(hit, using: .live(timeout: queryTimeout)) ?? FocusedField(element: hit, role: nil, security: .unknown)
            var controls: [HitElement.Control] = []
            var missesControls = false
            let climb = ReadBudget(nanoseconds: controlsBudget)
            var current = hit
            var parent: (element: AXUIElement, role: String?)?
            var layer: AXUIElement?
            while true {
                guard !climb.isSpent, let step = roleAndParent(of: current) else { missesControls = true; break }
                if parent == nil, !CFEqual(current, hit) { parent = (current, step.role) }
                if layer == nil, isWarningLayer(role: step.role, subrole: step.subrole) { layer = current }
                if step.role == nil { missesControls = true } // it may be a button all the same
                if step.role == kAXWindowRole || step.role == kAXApplicationRole || step.role == "AXWebArea" { break }
                if !CFEqual(current, hit), let role = step.role, RiskGate.committingRoles.contains(role) || role == "AXDockItem" {
                    guard let details = readElementDetails(current) else { missesControls = true; break }
                    controls.append(.init(element: current, info: UIElementInfo(
                        id: 0, role: role, subrole: details.subrole, label: details.label ?? "", frame: .zero,
                        enabled: details.enabled ?? true)))
                }
                // The chain broke before the window: unknown, not "in no button".
                guard let next = step.parent else { missesControls = true; break }
                current = next
            }
            // The text of a dialog takes many reads, and only a button that may accept its warning is judged by it.
            var dialog: String?
            if ([info.label] + controls.map(\.info.label)).contains(where: RiskGate.acceptsDialogWarning),
               let layer = layer ?? warningTopLevel(of: hit) {
                dialog = containerText(layer, budget: ReadBudget(nanoseconds: keyTargetBudget))
                info.dialog = dialog
                for index in controls.indices { controls[index].info.dialog = dialog }
            }
            let grip = grip(role: info.role, parentRole: parent?.role) {
                guard let window = info.role == kAXWindowRole ? hit : parent?.element,
                      case .frame(let frame) = currentFrame(of: window) else { return nil }
                return point.y - frame.minY
            }
            return HitElement(element: hit, pid: pid, info: info, dialog: dialog, field: field, controls: controls,
                              missesControls: missesControls, grip: grip)
        }.value
    }

    /// The height of a plain title bar. Below it, a window that reports nothing about its contents answers the same way.
    private static let titleBarHeight: CGFloat = 28

    /// A short list on purpose: a slider or its knob, and the empty title bar, the title or the toolbar of a window (one in a
    /// web page has another parent). `depth`: how far the point is below the window's top edge, nil when unknown.
    static func grip(role: String, parentRole: String?, depth: () -> CGFloat?) -> HitElement.Grip? {
        switch (role, parentRole) {
        case (kAXSliderRole, _), (kAXValueIndicatorRole, kAXSliderRole): return .slider
        case (kAXToolbarRole, kAXWindowRole): return .window
        case (kAXWindowRole, _), (kAXStaticTextRole, kAXWindowRole):
            guard let depth = depth(), depth >= 0, depth < titleBarHeight else { return nil }
            return .window
        default: return nil
        }
    }

    /// Captures a live `ConsentSnapshot` describing the exact operation, target app/window/element
    /// identity, active dialog warning text, and significant form fields (recipient, amount, subject,
    /// content, etc.). Sensitive values are redacted and only stored as salted SHA-256 digests.
    @MainActor
    static func captureConsentSnapshot(
        operation: ConsentOperation,
        operationDetail: String?,
        rawOperationPayload: String,
        isRisky: Bool,
        salt: Data,
        elementID: Int?,
        axElement: AXUIElement?,
        point: CGPoint?,
        typedText: String?,
        typedTextIsSensitive: Bool,
        expectedApp: (pid: Int32, name: String, bundleID: String?)? = nil,
        isKeyAction: Bool = false,
        keyName: String? = nil,
        allowMissingWindow: Bool = false,
        isBrowserChatSend: Bool = false,
        replacesFieldText: Bool = false,
        leavesWindowUnread: Bool = false,
        scope: ConsentCaptureRequest.Scope = .window,
        followedByReturn: Bool = false,
        notes: [String] = [],
        looksForDialog: Bool = true
    ) async -> ConsentReadResult {
        let context = FocusContext.current()
        let frontApp = expectedApp ?? ActuationConsentEnvironment.frontApp()
        let targetBox = axElement.map(ElementBox.init)
        return await Task.detached(priority: .userInitiated) { () -> ConsentReadResult in
            capture(scope) { onlyTheField in
                readConsentSnapshot(
                    context: context,
                    frontApp: frontApp,
                    operation: operation,
                    operationDetail: operationDetail,
                    rawOperationPayload: rawOperationPayload,
                    isRisky: isRisky,
                    salt: salt,
                    elementID: elementID,
                    targetElement: targetBox?.element,
                    point: point,
                    typedText: typedText,
                    typedTextIsSensitive: typedTextIsSensitive,
                    isKeyAction: isKeyAction,
                    keyName: keyName,
                    allowMissingWindow: allowMissingWindow,
                    isBrowserChatSend: isBrowserChatSend,
                    replacesFieldText: replacesFieldText,
                    leavesWindowUnread: leavesWindowUnread,
                    onlyTheField: onlyTheField,
                    followedByReturn: followedByReturn,
                    notes: notes,
                    looksForDialog: looksForDialog
                )
            }
        }.value
    }

    /// Recheck the actual click point, including an icon or title inside its button.
    static func hits(_ target: AXUIElement, at point: CGPoint) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, queryTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success else { return false }
        for _ in 0..<8 {
            guard let element = hit else { break }
            if CFEqual(element, target) { return true }
            hit = attributeElement(element, kAXParentAttribute)
        }
        return false
    }

    /// Reads the text of the sheet, dialog or popover containing `element`, if any.
    @MainActor
    static func dialogText(of element: AXUIElement) async -> String? {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> String? in
            warningLayer(around: box.element).flatMap { containerText($0, budget: ReadBudget(nanoseconds: keyTargetBudget)) }
        }.value
    }

    /// The nearest sheet, popover or dialog around `element`.
    private static func warningLayer(around element: AXUIElement) -> AXUIElement? {
        let climb = ReadBudget(nanoseconds: controlsBudget)
        var current: AXUIElement? = element
        while !climb.isSpent, let element = current, let step = roleAndParent(of: element) {
            if isWarningLayer(role: step.role, subrole: step.subrole) { return element }
            if step.role == kAXWindowRole || step.role == kAXApplicationRole || step.role == "AXWebArea" { break }
            current = step.parent
        }
        return warningTopLevel(of: element)
    }

    /// A sheet, popover or dialog, also an alert window or a web dialog, which say so only in their subrole.
    private static func isWarningLayer(role: String?, subrole: String?) -> Bool {
        guard let layer = ElementLayers.layer(role: role ?? "", subrole: subrole) else { return false }
        return layer != .menu
    }

    /// The top level around `element` when it is such a layer: the way out of a page or a broken chain of parents.
    private static func warningTopLevel(of element: AXUIElement) -> AXUIElement? {
        guard let top = attributeElement(element, kAXTopLevelUIElementAttribute), let step = roleAndParent(of: top),
              isWarningLayer(role: step.role, subrole: step.subrole) else { return nil }
        return top
    }

    private struct ElementDetails {
        var role: String?
        var subrole: String?
        var title: String?
        var description: String?
        var placeholder: String?
        var help: String?
        var enabled: Bool?
        var identifier: String?
        var topLevel: AXUIElement?
        var window: AXUIElement?

        var label: String? {
            for candidate in [title, description, placeholder, help] {
                if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    return text
                }
            }
            return nil
        }
    }

    private static func readElementDetails(_ element: AXUIElement) -> ElementDetails? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXEnabledAttribute,
            axIdentifierAttribute, kAXTopLevelUIElementAttribute, kAXWindowAttribute,
        ] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 10 else { return nil }
        if isFatalAXError(list[0]) { return nil }
        return ElementDetails(
            role: list[0] as? String,
            subrole: list[1] as? String,
            title: list[2] as? String,
            description: list[3] as? String,
            placeholder: list[4] as? String,
            help: list[5] as? String,
            enabled: boolValue(list[6]),
            identifier: list[7] as? String,
            topLevel: axElement(list[8]),
            window: axElement(list[9])
        )
    }

    private static func readConsentSnapshot(
        context: FocusContext,
        frontApp: (pid: Int32, name: String, bundleID: String?)?,
        operation: ConsentOperation,
        operationDetail: String?,
        rawOperationPayload: String,
        isRisky: Bool,
        salt: Data,
        elementID: Int?,
        targetElement: AXUIElement?,
        point: CGPoint?,
        typedText: String?,
        typedTextIsSensitive: Bool,
        isKeyAction: Bool,
        keyName: String?,
        allowMissingWindow: Bool,
        isBrowserChatSend: Bool,
        replacesFieldText: Bool,
        leavesWindowUnread: Bool,
        onlyTheField: Bool,
        followedByReturn: Bool,
        notes: [String],
        looksForDialog: Bool
    ) -> ConsentReadResult {
        guard let frontApp, frontApp.pid > 0, frontApp.pid != context.ownPID else {
            return .unverifiable(.unverifiable)
        }
        let budget = ReadBudget(nanoseconds: consentBudget)
        var operationDetail = operationDetail
        var effectiveElement = targetElement
        var effectivePID = frontApp.pid
        var effectiveAppName = frontApp.name
        var effectiveBundleID = frontApp.bundleID

        if effectiveElement == nil, let point {
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, queryTimeout)
            var hitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
               let hit = hitRef {
                var hitPID: pid_t = 0
                if AXUIElementGetPid(hit, &hitPID) == .success, hitPID != context.ownPID {
                    effectiveElement = hit
                    effectivePID = hitPID
                    if hitPID != frontApp.pid, let hitApp = NSRunningApplication(processIdentifier: hitPID) {
                        effectiveAppName = hitApp.localizedName ?? effectiveAppName
                        effectiveBundleID = hitApp.bundleIdentifier
                    }
                }
            }
            guard effectiveElement != nil else { return .unverifiable(.unverifiable) }
        }

        if isKeyAction {
            switch lookUpFocus(context, timeout: queryTimeout) {
            case .element(let focused):
                if let effectiveElement, !CFEqual(focused, effectiveElement) { return .unverifiable(.changed) }
                effectiveElement = focused
            case .nothing where (leavesWindowUnread || !isRisky) && effectiveElement == nil:
                break // a terminal that draws its own text, or an app without a focus: its window is all there is to bind
            case .nothing, .ownProcess, .timedOut, .failed:
                return .unverifiable(.unverifiable)
            }
        }

        var elementDetails: ElementDetails?
        if let effectiveElement {
            guard let details = readElementDetails(effectiveElement) else {
                return .unverifiable(.unverifiable)
            }
            guard let pid = pid(of: effectiveElement), pid != context.ownPID else { return .unverifiable(.unverifiable) }
            guard pid == frontApp.pid else { return .unverifiable(.changed) }
            effectivePID = pid
            elementDetails = details
        }

        // Determine active container (prefer sheet/dialog/popover, else window of element, else focused window).
        var container: AXUIElement?
        if let details = elementDetails {
            if let top = details.topLevel,
               let topRole = stringAttribute(top, kAXRoleAttribute),
               topRole == kAXSheetRole || topRole == "AXDialog" || topRole == "AXPopover" {
                container = top
            } else {
                container = details.window ?? details.topLevel
            }
        }
        if container == nil, !budget.isSpent {
            if let app = focusedApplication(frontmostPID: effectivePID) {
                container = attributeElement(app, kAXFocusedWindowAttribute)
            }
        }
        if let window = container {
            guard let active = activeContainer(window, budget: budget) else { return .unverifiable(.unverifiable) }
            container = active
        }
        let containerRole = container.flatMap { stringAttribute($0, kAXRoleAttribute) }
        let containerIsWindow = containerRole == kAXWindowRole
        let isMenuContainer = containerRole == kAXMenuBarRole || containerRole == kAXMenuRole
        // The menu bar has every command of the app in it, and an ordinary one is known by its own name.
        let isPlainWindow = containerIsWindow
            ? !["AXDialog", "AXSystemDialog"].contains(container.flatMap { stringAttribute($0, kAXSubroleAttribute) } ?? "")
            : !isRisky && isMenuContainer
        let deletesFiles = deletesFinderFiles(operation: operation, isKeyAction: isKeyAction, keyName: keyName, bundleID: effectiveBundleID)
        let reading = windowReading(hasContainer: container != nil, hasElement: effectiveElement != nil, isPlainWindow: isPlainWindow,
                                    isRisky: isRisky, deletesFiles: deletesFiles, leavesWindowUnread: leavesWindowUnread, allowMissingWindow: allowMissingWindow)
        guard reading != .refused else { return .unverifiable(.unverifiable) }
        let skipsContents = reading == .identityOnly && container != nil

        // A message in a web chat reads the page itself, not the tabs and toolbar around it. Anything else in a chat (a
        // search, a form, a dialog, a frame of another site) and a sheet over the page are read whole, like any other window.
        var chatPage: ConsentChatPage?
        var chatField: FocusedField?
        /// The page to read, only for a message.
        var chatArea: AXUIElement?
        if isBrowserChatSend {
            guard let effectiveElement else { return .unverifiable(.unverifiable) }
            let pages = webPages(around: effectiveElement)
            let field = describe(effectiveElement, using: .live(timeout: queryTimeout))
                ?? FocusedField(element: effectiveElement, role: nil, security: .unknown)
            let isMessageField = containerIsWindow && pages.page.isMessageField(
                role: elementDetails?.role, subrole: elementDetails?.subrole,
                isEditable: FieldPaste.isValueSettable(effectiveElement) == true, labels: field.labels)
            chatPage = ConsentChatPage(urls: pages.page.urls, isMessageField: isMessageField, labels: field.labels,
                                       heading: isMessageField ? conversationHeading(around: effectiveElement, inner: pages.inner) : nil,
                                       salt: salt)
            guard chatPage != nil else { return .unverifiable(.changed) }
            if isMessageField { chatArea = pages.areas.last }
            chatField = field
        }

        func elementIdentity(_ element: AXUIElement) -> String {
            let id = stringAttribute(element, axIdentifierAttribute) ?? ""
            return "\(effectivePID):\(CFHash(element)):\(id)"
        }
        let windowTitle = container.flatMap { stringAttribute($0, kAXTitleAttribute) }
        let windowIdentity = container.map(elementIdentity)
        let elementIdentityKey = effectiveElement.map { el in
            let id = elementDetails?.identifier ?? ""
            return "\(effectivePID):\(CFHash(el)):\(id)"
        } ?? (skipsContents ? "none" : nil)

        let targetIdentity = ConsentTargetIdentity(
            appName: effectiveAppName,
            bundleID: effectiveBundleID,
            pid: effectivePID,
            windowTitle: windowTitle,
            windowIdentity: windowIdentity,
            elementRole: elementDetails?.role,
            elementID: elementID,
            elementLabel: elementDetails?.label,
            elementIdentifier: elementDetails?.identifier,
            elementIdentityKey: elementIdentityKey
        )
        if onlyTheField, let field = effectiveElement, let text = readText(of: field),
           fieldIsEnough(isPlainWindow: container != nil && isPlainWindow, isOutsideDialogs: isOutsideDialogs(layers(around: field))) {
            return .verified(fieldSnapshot(
                operation: operation, operationDetail: operationDetail, rawOperationPayload: rawOperationPayload, target: targetIdentity,
                fieldText: text, typedText: typedText, typedTextIsSensitive: typedTextIsSensitive, followedByReturn: followedByReturn,
                notes: notes, salt: salt
            ))
        }

        var fields: [ConsentField] = []
        var staticTexts: [String] = []
        var isComplete = true

        if let container, !skipsContents {
            let walk = walkConsentContainer(chatArea ?? container, salt: salt, budget: budget)
            if chatArea != nil {
                // A password-like field, which stops the send, and fields that name who gets it. The rest is other
                // people's messages and page controls: one of them that can't be read only adds the warning.
                // The message field itself ("Message to …") is read on its own below.
                if walk.fields.contains(where: { !$0.isReadable }) { isComplete = false }
                fields.append(contentsOf: walk.fields.filter {
                    $0.isSensitive || ($0.kind == .recipient && !$0.label.isEmpty && $0.label != targetIdentity.elementLabel
                                        && $0.displayValue?.isEmpty == false)
                })
            } else {
                fields.append(contentsOf: walk.fields)
            }
            if chatArea == nil { staticTexts.append(contentsOf: walk.staticTexts) }
            if !walk.isComplete { isComplete = false }
        }

        if deletesFiles {
            guard movesToTrash(payload: rawOperationPayload), let focused = effectiveElement else { return .unverifiable(.unverifiable) }
            let files: [URL]
            // macOS may ask about Finder only at the question, not in the check right before the key.
            switch selectedFiles(in: focused, budget: budget, mayAskUser: looksForDialog) {
            case .files(let selected): files = selected
            case .notAllowed: return .unverifiable(.finder)
            case .unreadable: return .unverifiable(.unverifiable)
            }
            operationDetail = operationDetail.map { L10n.format("risk.consent.selected_items", $0, String(files.count)) }
            for file in files {
                fields.append(ConsentField.make(kind: .file, label: "", rawValue: file.path,
                                                isSensitive: false, isReadable: true, salt: salt))
            }
        }

        // For Return / KeypadEnter, also bind the active default button identity so swapping it invalidates consent.
        if isKeyAction, let keyName, LiveKeyCheck.defaultButtonCounts(key: keyName, focused: elementDetails.map {
            UIElementInfo(id: 0, role: $0.role ?? "", subrole: $0.subrole, label: $0.label ?? "", frame: .zero, focused: true)
        }), let container, chatArea != nil || !budget.isSpent {
            switch defaultButton(in: container) {
            case .unreadable: return .unverifiable(.unverifiable)
            case .absent: break
            case .found(let defaultBtn, let info):
                fields.append(ConsentField.make(
                    kind: .other,
                    label: ConsentGuard.defaultButtonLabel,
                    rawValue: "\(info.role)|\(info.label)|\(info.enabled)|\(CFHash(defaultBtn))",
                    isSensitive: false,
                    isReadable: true,
                    salt: salt
                ))
            }
        }

        var notes = notes
        if chatArea != nil, let effectiveElement, let chatField {
            // The message as it stands in the field, read last so that text typed just now has arrived. A field whose kind
            // couldn't be read may be a sensitive one: its text is not shown.
            let isSensitive = chatField.security == .secure || typedTextIsSensitive
                || ConsentGuard.isSensitiveField(role: elementDetails?.role, subrole: elementDetails?.subrole, labels: chatField.labels)
            let draft = isSensitive || chatField.security == .unknown ? nil : stringAttribute(effectiveElement, kAXValueAttribute)
            let message = ConsentGuard.chatMessage(draft: draft, isSensitiveField: isSensitive, pasted: typedText,
                                                   replacesDraft: replacesFieldText, salt: salt)
            fields.append(contentsOf: message.fields)
            notes.append(contentsOf: message.notes)
        } else {
            fields.append(contentsOf: ConsentGuard.extractStaticFields(from: staticTexts, salt: salt))
        }

        // The line break alone says nothing about a line in a terminal.
        if let typedText, chatArea == nil, !skipsContents || typedText.isEmpty || !typedText.allSatisfy(\.isNewline) {
            fields.append(ConsentField.make(
                kind: .content,
                label: "",
                rawValue: typedText,
                isSensitive: typedTextIsSensitive,
                isReadable: true,
                salt: salt
            ))
        }

        // The messages on a chat page are no dialog, and new ones keep coming.
        let dialogRaw = chatArea != nil || skipsContents ? "" : ([windowTitle ?? ""] + staticTexts).map { "\($0.utf8.count):\($0)" }.joined()
        let dialogWarning = chatArea != nil || skipsContents ? nil
            : ElementLayers.dialogText(title: windowTitle, texts: staticTexts).flatMap { RiskGate.warning(in: $0) }
        // The files to delete are known or the read has already stopped, however long macOS waited for the user.
        if budget.isSpent, !deletesFiles { isComplete = false }
        // After the budget: only the question's button depends on it. A message field of a web chat is never in a dialog.
        let isInDialog = looksForDialog && chatArea == nil && (container.map {
            isWarningLayer(role: stringAttribute($0, kAXRoleAttribute), subrole: stringAttribute($0, kAXSubroleAttribute))
        } == true || effectiveElement.flatMap { warningLayer(around: $0) } != nil)

        // The window isn't compared for an ordinary step, so what the step acts on has to be.
        let menuWindow: String
        if !isRisky, isMenuContainer {
            let focusedWindow = attributeElement(AXUIElementCreateApplication(effectivePID), kAXFocusedWindowAttribute)
            // Keep a constant value when the app has no window so menu actions aren't refused.
            menuWindow = "|win:" + (focusedWindow.map(elementIdentity) ?? "none")
        } else {
            menuWindow = ""
        }
        let actedOn = isRisky ? "" : (effectiveElement.map {
            (isKeyAction && keyName != nil ? selectionIdentity(in: $0) : "")
                + (operation == .set ? "|" + (stringAttribute($0, kAXValueAttribute) ?? "") : "")
        } ?? "") + menuWindow

        let snapshot = ConsentSnapshot(
            operation: operation,
            operationDetail: operationDetail,
            rawOperationPayload: rawOperationPayload + actedOn,
            target: targetIdentity,
            fields: fields,
            dialogWarning: dialogWarning,
            rawDialogWarning: dialogRaw,
            salt: salt,
            isComplete: isComplete,
            isRisky: isRisky,
            chatPage: chatPage,
            leavesWindowUnread: skipsContents,
            comparesTitle: comparesWindowTitle(skipsContents: skipsContents, isRisky: isRisky,
                                               leavesWindowUnread: leavesWindowUnread, bundleID: effectiveBundleID),
            notes: notes,
            isInDialog: isInDialog
        )
        return .verified(snapshot)
    }

    /// Tells one selection in a list from another, without reading what is selected: Delete in a mail list takes the message
    /// that is selected then.
    private static func selectionIdentity(in list: AXUIElement) -> String {
        [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute].map { key in
            var value: CFTypeRef?
            AXUIElementSetMessagingTimeout(list, queryTimeout)
            guard AXUIElementCopyAttributeValue(list, key as CFString, &value) == .success, let items = value as? [AXUIElement] else { return "" }
            return "\(items.count):" + items.prefix(maxConsentVisits).map { String(CFHash($0)) }.sorted().joined(separator: ",")
        }.joined(separator: "|")
    }

    /// How much of the window around the target the question depends on.
    enum WindowReading: Equatable { case whole, identityOnly, refused }

    /// A window that can be read whole is judged as strictly as ever. One that can't (too big, too slow, or with an element that
    /// gives no answer, as in Notes) falls back to the field, unless a password field is in what was read. Any other control
    /// without a value (a list button in a toolbar) decides nothing then: the question says that only the field was checked.
    nonisolated static func capture(_ scope: ConsentCaptureRequest.Scope, read: (_ onlyTheField: Bool) -> ConsentReadResult) -> ConsentReadResult {
        guard scope != .field else { return read(true) }
        let whole = read(false)
        guard scope == .windowOrField, case let .verified(snapshot) = whole, !snapshot.isComplete,
              !snapshot.fields.contains(where: { $0.isSensitive && !$0.isReadable }) else { return whole }
        return read(true)
    }

    /// Whether a question may be about the field alone: only in a plain window. A sheet or a dialog, also one inside a page, is
    /// read whole.
    nonisolated static func fieldIsEnough(isPlainWindow: Bool, isOutsideDialogs: Bool) -> Bool { isPlainWindow && isOutsideDialogs }

    /// One of the elements a field stands in, the field first. `subrole` is nil when it has none.
    struct Layer {
        var role: String?
        var subrole: String?
        var isReadable = true
    }

    /// Whether a field is surely in no sheet or dialog: every layer up to the window answered, and none is one. The edge of a page
    /// is no end, because its frame may stand in a dialog of another page.
    nonisolated static func isOutsideDialogs(_ layers: [Layer]) -> Bool {
        layers.last?.role == kAXWindowRole && layers.allSatisfy {
            $0.isReadable && $0.role != nil && !isWarningLayer(role: $0.role, subrole: $0.subrole)
        }
    }

    private static func layers(around element: AXUIElement) -> [Layer] {
        let climb = ReadBudget(nanoseconds: controlsBudget)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute] as CFArray
        var layers: [Layer] = [], current: AXUIElement? = element
        while !climb.isSpent, let element = current {
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [AnyObject], list.count == 3 else { return layers + [Layer(isReadable: false)] }
            layers.append(Layer(role: list[0] as? String, subrole: list[1] as? String, isReadable: !list.contains(where: isUnsettledAXError)))
            if layers.last?.role == kAXWindowRole { break }
            current = axElement(list[2])
        }
        return layers
    }

    /// The question about the field alone. The yes covers only this app, window, title, field and the text that stands in it, and
    /// the question says that nothing else was checked.
    nonisolated static func fieldSnapshot(operation: ConsentOperation, operationDetail: String?, rawOperationPayload: String,
                                          target: ConsentTargetIdentity, fieldText: String, typedText: String?, typedTextIsSensitive: Bool,
                                          followedByReturn: Bool, notes: [String], salt: Data) -> ConsentSnapshot {
        ConsentSnapshot(
            operation: operation,
            operationDetail: operationDetail,
            rawOperationPayload: rawOperationPayload + "|" + fieldText,
            target: target,
            fields: typedText.map {
                [ConsentField.make(kind: .content, label: "", rawValue: $0, isSensitive: typedTextIsSensitive, isReadable: true, salt: salt)]
            } ?? [],
            salt: salt,
            isRisky: true,
            leavesWindowUnread: true,
            comparesTitle: true,
            notes: notes + [L10n.tr("risk.consent.note.field_only")] + (followedByReturn ? [L10n.tr("risk.consent.note.then_return")] : [])
        )
    }

    private static func readText(of field: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(field, queryTimeout)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value)
        return fieldText(status: status, value: value)
    }

    /// The text of a field: "" when the app says that it has none, and nil when it can't be read, because then nothing would
    /// show a change and the field alone is not enough.
    nonisolated static func fieldText(status: AXError, value: CFTypeRef?) -> String? {
        switch status {
        case .success: return value as? String ?? (value as? NSAttributedString)?.string
        case .noValue: return ""
        default: return nil
        }
    }

    /// ⌘⌫ in Finder. It deletes the selected files, whatever else the window shows.
    nonisolated static func deletesFinderFiles(operation: ConsentOperation, isKeyAction: Bool, keyName: String?, bundleID: String?) -> Bool {
        operation == .delete && isKeyAction && keyName == "delete" && bundleID?.lowercased() == "com.apple.finder"
    }

    /// Files to delete are read one by one and named in the question, so the sidebar and the other icons around them decide
    /// nothing, and the desktop, which has no window, will do. The same goes for an action that is asked about only because
    /// the user wants every change confirmed: a browser or Finder window is too big to read whole, so each would be refused.
    /// Without a window at least the element has to be known. A sheet or dialog is read whole, whatever the request says.
    nonisolated static func windowReading(hasContainer: Bool, hasElement: Bool, isPlainWindow: Bool, isRisky: Bool, deletesFiles: Bool,
                                          leavesWindowUnread: Bool, allowMissingWindow: Bool) -> WindowReading {
        let targetIsEnough = deletesFiles || !isRisky
        guard hasContainer else { return allowMissingWindow || (targetIsEnough && hasElement) ? .identityOnly : .refused }
        return isPlainWindow && (leavesWindowUnread || targetIsEnough) ? .identityOnly : .whole
    }

    /// Only ⌘⌫ alone moves files to the Trash. With ⌥ they skip it, and with ⇧ the whole Trash is emptied, whatever is selected.
    nonisolated static func movesToTrash(payload: String) -> Bool { payload.hasPrefix("key:command+delete|") }

    /// The file one selected Finder item stands for: a row says it itself, an icon only on its picture. Nil in any doubt,
    /// because the question has to name exactly what goes.
    nonisolated static func selectedFile(own: URL?, inside: () throws -> [URL]) rethrows -> URL? {
        func isFile(_ url: URL) -> Bool { url.isFileURL && !url.path.isEmpty }
        if let own { return isFile(own) ? own : nil }
        let files = Set(try inside().filter(isFile).map(\.standardizedFileURL))
        return files.count == 1 ? files.first : nil
    }

    /// Another page or folder in the same window is another target. A terminal's title only names its running command.
    nonisolated static func comparesWindowTitle(skipsContents: Bool, isRisky: Bool, leavesWindowUnread: Bool, bundleID: String?) -> Bool {
        skipsContents && !isRisky && !leavesWindowUnread && !RiskGate.isTerminal(bundleID: bundleID)
    }

    /// Everything the question has to name, in an order that doesn't depend on how Finder lists it. Nil when one of the
    /// items has no known file, when there are too many, for a whole volume, and in the Trash, where ⌘⌫ puts files back.
    nonisolated static func filesToDelete(_ selected: [URL?]) -> [URL]? {
        let files = selected.compactMap { $0 }
        guard !files.isEmpty, files.count == selected.count, files.count <= maxConsentVisits,
              !files.contains(where: { url in
                  let parts = url.standardizedFileURL.pathComponents
                  return parts == ["/"]
                      || (parts.count == 3 && parts[0] == "/" && parts[1] == "Volumes")
                      || !Set(parts).isDisjoint(with: [".Trash", ".Trashes"])
              }) else { return nil }
        return files.sorted { $0.path < $1.path }
    }

    /// A list of icons may report only the selected ones near the visible part, while the key deletes all of them. A group of
    /// icons may scroll on its own.
    nonisolated static func showsAllIcons(list: CGSize?, visible: CGSize?, hasGroups: Bool?) -> Bool {
        guard hasGroups == false, let list, let visible, list.width > 0, list.height > 0 else { return false }
        return list.width <= visible.width + 1 && list.height <= visible.height + 1
    }

    /// Each row takes some 10 ms. Finder names a hundred files at once in 0.2 s.
    private static let maxFilesReadOneByOne = 20

    /// The focused list may keep its AX identity when its selected rows change.
    private static func selectedFiles(in focused: AXUIElement, budget: ReadBudget, mayAskUser: Bool) -> FinderSelection.Answer {
        for key in [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute] {
            var value: CFTypeRef?
            AXUIElementSetMessagingTimeout(focused, queryTimeout)
            guard AXUIElementCopyAttributeValue(focused, key as CFString, &value) == .success,
                  let rows = value as? [AXUIElement], !rows.isEmpty else { continue }
            guard rows.count <= maxConsentVisits else { return .unreadable }
            var files: [URL?] = []
            for row in rows.prefix(maxFilesReadOneByOne) {
                guard !budget.isSpent, let file = try? selectedFile(own: address(of: row), inside: {
                    try addresses(inside: row, budget: budget)
                }) else { return .unreadable }
                files.append(file)
            }
            guard let seen = filesToDelete(files) else { return .unreadable }
            let isWhole = files.count == rows.count && (key == kAXSelectedRowsAttribute
                || showsAllIcons(list: size(of: focused), visible: scrollArea(around: focused).flatMap(size), hasGroups: hasGroups(in: focused)))
            let answer = FinderSelection.files(seen: seen, isWhole: isWhole) { FinderSelection.read(mayAskUser: mayAskUser) }
            guard case let .files(all) = answer else { return answer }
            guard all.count >= rows.count else { return .unreadable }
            return filesToDelete(all).map { .files($0) } ?? .unreadable
        }
        return .unreadable
    }

    /// Whether a view of icons is split into groups: more than one inner list, or one with a heading. Nil when any part
    /// didn't answer or there is too much to look at.
    private static func hasGroups(in list: AXUIElement) -> Bool? {
        func parts(of element: AXUIElement) -> [(element: AXUIElement, role: String)]? {
            var value: CFTypeRef?
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
                  let children = value as? [AXUIElement], children.count <= maxConsentVisits else { return nil }
            let known = children.compactMap { child in stringAttribute(child, kAXRoleAttribute).map { (child, $0) } }
            return known.count == children.count ? known : nil
        }
        guard let top = parts(of: list) else { return nil }
        let inner = top.filter { $0.role == kAXListRole }
        guard let only = inner.first else { return false } // a column
        guard inner.count == 1, top.count == 1 else { return true }
        return parts(of: only.element).map { $0.contains { $0.role != kAXGroupRole } }
    }

    private static func size(of element: AXUIElement) -> CGSize? {
        var ref: CFTypeRef?
        var size = CGSize.zero
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &ref) == .success, let ref,
              CFGetTypeID(ref) == AXValueGetTypeID(), AXValueGetValue((ref as! AXValue), .cgSize, &size) else { return nil }
        return size
    }

    private static func scrollArea(around element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<4 {
            guard let parent = attributeElement(current, kAXParentAttribute) else { return nil }
            if stringAttribute(parent, kAXRoleAttribute) == kAXScrollAreaRole { return parent }
            current = parent
        }
        return nil
    }

    private struct Unreadable: Error {}

    /// Nil when the element surely has no address. One that failed to answer may have another one than its neighbours.
    private static func address(of element: AXUIElement) throws -> URL? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &ref)
        guard isSettled(status) else { throw Unreadable() }
        return (ref as? URL) ?? (ref as? String).flatMap { URL(string: $0) }
    }

    /// The addresses in what one row or icon is made of. Throws when a part doesn't answer or there is too much to look at.
    private static func addresses(inside item: AXUIElement, budget: ReadBudget) throws -> [URL] {
        var found: [URL] = [], level = [item], seen = 0
        for _ in 0..<3 {
            level = try level.flatMap { element -> [AXUIElement] in
                var value: CFTypeRef?
                AXUIElementSetMessagingTimeout(element, queryTimeout)
                guard isSettled(AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)) else { throw Unreadable() }
                return (value as? [AXUIElement]) ?? []
            }
            seen += level.count
            guard seen <= 40, !budget.isSpent else { throw Unreadable() }
            found += try level.compactMap(address)
        }
        return found
    }

    private struct ContainerWalk {
        var fields: [ConsentField]
        var staticTexts: [String]
        var isComplete: Bool
    }

    private static func walkConsentContainer(_ container: AXUIElement, salt: Data, budget: ReadBudget) -> ContainerWalk {
        let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
            kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXChildrenAttribute,
        ] as CFArray
        var fields: [ConsentField] = []
        var staticTexts: [String] = []
        var queue = [container]
        var head = 0
        var complete = true

        while head < queue.count {
            if head >= maxConsentVisits || budget.isSpent {
                complete = false
                break
            }
            let element = queue[head]
            head += 1
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var values: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values)
            if status == .cannotComplete || status == .failure || status == .apiDisabled {
                complete = false
                continue
            }
            guard status == .success, let list = values as? [AnyObject], list.count == 7,
                  list[0] is String, !list.contains(where: isFatalAXError) else {
                complete = false
                break
            }
            let role = list[0] as? String ?? ""
            let subrole = list[1] as? String
            let label = [list[2] as? String, list[3] as? String, list[4] as? String, list[5] as? String]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""

            if formControlRoles.contains(role) || subrole == "AXSearchField" || subrole == "AXSecureTextField" {
                let classification = ConsentGuard.classifyField(label: label, role: role, subrole: subrole)
                if classification.isSensitive || role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                    // Neither length nor presence can verify the exact contents of a protected field.
                    fields.append(ConsentField.make(kind: classification.kind, label: label, rawValue: nil,
                                                    isSensitive: true, isReadable: false, salt: salt))
                } else {
                    var valueRef: CFTypeRef?
                    AXUIElementSetMessagingTimeout(element, queryTimeout)
                    let valStatus = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef)
                    if valStatus == .success {
                        let rawValue: String
                        if let str = valueRef as? String {
                            rawValue = str
                        } else if let num = valueRef as? NSNumber {
                            rawValue = num.stringValue
                        } else {
                            rawValue = valueRef.map { String(describing: $0) } ?? ""
                        }
                        if !rawValue.isEmpty || classification.kind != .other {
                            fields.append(ConsentField.make(kind: classification.kind, label: label,
                                                            rawValue: rawValue, isSensitive: false,
                                                            isReadable: true, salt: salt))
                        }
                    } else {
                        fields.append(ConsentField.make(kind: classification.kind, label: label,
                                                        rawValue: nil, isSensitive: false,
                                                        isReadable: false, salt: salt))
                    }
                }
            } else if role == kAXStaticTextRole || role == "AXHeading" {
                guard staticTexts.count < maxTexts else { complete = false; break }
                var textValue: String?
                if !label.isEmpty {
                    textValue = label
                }
                var valRef: CFTypeRef?
                AXUIElementSetMessagingTimeout(element, queryTimeout)
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success,
                   let str = valRef as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    textValue = str
                }
                if let textValue { staticTexts.append(textValue) }
            }

            if let children = list[6] as? [AnyObject] {
                let room = maxConsentVisits - queue.count
                guard children.count <= room else { complete = false; break }
                let nodes = children.compactMap(axElement)
                guard nodes.count == children.count else { complete = false; break }
                queue.append(contentsOf: nodes)
            }
        }
        return ContainerWalk(fields: fields, staticTexts: staticTexts, isComplete: complete)
    }

    /// Any error in a batched read except "it has no such attribute or value".
    private static func isUnsettledAXError(_ object: AnyObject) -> Bool {
        axError(object).map { !isSettled($0) } ?? false
    }

    /// The error that stands in a list of values for an attribute that couldn't be read.
    private static func axError(_ object: AnyObject) -> AXError? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        var error = AXError.success
        return AXValueGetValue((object as! AXValue), .axError, &error) ? error : nil
    }

    private static func isFatalAXError(_ object: AnyObject) -> Bool {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return false }
        var error = AXError.success
        guard AXValueGetValue((object as! AXValue), .axError, &error) else { return false }
        return fatalAXErrors.contains(error)
    }
}
