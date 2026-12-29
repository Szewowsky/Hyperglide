import AppKit
import ApplicationServices
import GlideCore
import ImageIO

/// These reads happen only for the corresponding explicit note command. No clipboard monitor.
@MainActor
enum NoteCapture {
    private static let sharedJPEGEncoder = PerceptionJPEGEncoder()

    struct Contents: Sendable {
        var quote = ""
        var jpeg: Data?
    }

    static func defaultScreenTarget() -> (id: CGDirectDisplayID, canvas: Canvas)? {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
              let id = ScreenGeometry.displayID(of: screen) else { return nil }
        return (id, Canvas.fitting(display: ScreenGeometry.quartzFrame(of: screen), maxLongEdge: 1920))
    }

    enum SelectionReadOutcome: Sendable {
        case text(String)
        case apiDisabled
        case none
    }

    /// - Parameter screenCapture: Where a picture comes from, with the rules it follows. Without it there is none.
    static func read(_ kind: ClipNote.Kind,
                     settings: AppSettings,
                     screenCapture: PerceptionScreenCapture? = nil,
                     osVersion: @MainActor () -> PermissionOSVersion = { .current },
                     hasScreenPermission: @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
                     hasAccessibilityPermission: @MainActor () -> Bool = { AXIsProcessTrusted() },
                     isAppControlDenied: @MainActor (pid_t) async -> Bool = { await ActuationAX.appControlDeniedAsync(pid: $0) },
                     frontApp: @MainActor () -> (pid: pid_t, name: String?)? = { FrontApp.known().map { ($0.pid, $0.name) } },
                     appBundleExists: @MainActor (pid_t) -> Bool = { ActuationAX.appBundleExists(forPID: $0) },
                     readSelectedText: @escaping @Sendable (pid_t) -> SelectionReadOutcome = { selectedText(pid: $0) },
                     screenTarget: @MainActor () -> (id: CGDirectDisplayID, canvas: Canvas)? = { defaultScreenTarget() }) async throws -> Contents {
        let capture = PerfTrace.begin(.noteCapture)
        defer { PerfTrace.end(capture) }
        switch kind {
        case .text: return Contents()
        case .clipboard: return try await clipboard(.general)
        case .selection:
            guard hasAccessibilityPermission() else {
                throw PermissionMissingError(.accessibility(appName: nil))
            }
            guard let front = frontApp(),
                  front.pid != ProcessInfo.processInfo.processIdentifier else { throw NoteError.noSelection }
            let version = osVersion()
            if version.hasPerAppAccessibilityScope, await isAppControlDenied(front.pid) {
                throw PermissionMissingError(.accessibility(appName: front.name))
            }
            let pid = front.pid
            let outcome = await Task.detached(priority: .utility) { readSelectedText(pid) }.value
            switch outcome {
            case .apiDisabled:
                if version.hasPerAppAccessibilityScope,
                   ActuationAX.isAppControlDeniedError(.apiDisabled, osVersion: version, appBundleExists: appBundleExists(pid)) {
                    throw PermissionMissingError(.accessibility(appName: front.name))
                }
                throw NoteError.noSelection
            case .none:
                throw NoteError.noSelection
            case .text(let quote):
                guard !quote.isEmpty, frontApp()?.pid == pid else { throw NoteError.noSelection }
                return Contents(quote: quote)
            }
        case .screen:
            guard settings.screenshotPolicy != .never else { throw NoteError.disabled }
            guard hasScreenPermission() else { throw PermissionMissingError(.screenRecording) }
            guard let screenCapture, let target = screenTarget() else { throw NoteError.noScreenshot }
            let rules = screenCapture.rules, version = rules?.version
            if let refusal = rules?.refusal { throw refusal }
            // Reuse the shared capture's display/encoder caches (and warm stream if matching) without starting one.
            let bytes = await screenCapture.jpeg(displayID: target.id, canvas: target.canvas, notBefore: 0,
                                                 startStreamIfNeeded: false, perfSlot: .local)
            guard settings.screenshotPolicy != .never else { throw NoteError.disabled }
            guard rules?.version == version else { throw ScreenshotRules.Refusal.changed }
            guard let bytes, !bytes.isEmpty else { throw NoteError.noScreenshot }
            return Contents(jpeg: bytes)
        }
    }

    private nonisolated static func selectedText(pid: pid_t) -> SelectionReadOutcome {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.35)
        func readWithStatus(_ element: AXUIElement, _ key: String) -> (CFTypeRef?, AXError) {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
            return (status == .success ? value : nil, status)
        }
        let (focusedRaw, focusedStatus) = readWithStatus(app, kAXFocusedUIElementAttribute)
        if focusedStatus == .apiDisabled { return .apiDisabled }
        guard let field = PerceptionAX.element(focusedRaw) else { return .none }
        let (roleRaw, roleStatus) = readWithStatus(field, kAXRoleAttribute)
        if roleStatus == .apiDisabled { return .apiDisabled }
        guard let role = roleRaw as? String,
              !PerceptionAX.isSecure(role: role, subrole: readWithStatus(field, kAXSubroleAttribute).0 as? String),
              readWithStatus(field, "AXProtectedContent").0 as? Bool != true else { return .none }
        let (selectedRaw, selectedStatus) = readWithStatus(field, kAXSelectedTextAttribute)
        if selectedStatus == .apiDisabled { return .apiDisabled }
        guard let quote = (selectedRaw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !quote.isEmpty else { return .none }
        return .text(quote)
    }

    static func clipboard(_ board: NSPasteboard) async throws -> Contents {
        let version = board.changeCount
        let types = Set(board.types ?? [])
        let blocked = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                       "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"]
        guard !blocked.contains(where: { types.contains(.init($0)) }) else { throw NoteError.restricted }
        guard !types.contains(.fileURL) else { throw NoteError.noClipboard }
        if let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            guard version == board.changeCount else { throw NoteError.noClipboard }
            return Contents(quote: text)
        }
        guard let type = [NSPasteboard.PasteboardType.png, .init("public.jpeg"), .tiff].first(where: types.contains),
              let data = board.data(forType: type), version == board.changeCount else { throw NoteError.noClipboard }
        guard data.count <= 48_000_000 else { throw NoteError.tooLarge }
        let encoder = sharedJPEGEncoder
        let jpeg = await Task.detached(priority: .utility) { () -> Data? in
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 2048,
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return encoder.jpeg(from: image)
        }.value
        guard let jpeg else { throw NoteError.noClipboard }
        return Contents(jpeg: jpeg)
    }

    static func copy(_ note: ClipNote, image: Data?, to board: NSPasteboard) throws {
        if note.hasImage {
            guard let image, let object = NSImage(data: image), object.isValid else { throw NoteError.missingImage }
            board.clearContents()
            guard board.writeObjects([object]) else { throw NoteError.copy }
        } else {
            let text = note.quote.isEmpty ? note.caption : note.quote
            guard !text.isEmpty else { throw NoteError.empty }
            board.clearContents()
            guard board.setString(text, forType: .string) else { throw NoteError.copy }
        }
    }
}
