import AppKit
import Carbon

/// What a delete key would take away in Finder.
///
/// Accessibility names every selected row of a list. In a view of icons it knows only those near the visible part: measured on
/// macOS 27.0.1, 45 of 150 selected. There Finder itself is asked, which needs the user's permission to control it.
enum FinderSelection {
    enum Answer: Equatable {
        case files([URL])
        /// The user hasn't allowed Hyperglide to control Finder.
        case notAllowed
        case unreadable
    }

    /// `seen`: what Accessibility reported. `isWhole`: nothing can be missing from it. Finder answers for its front window, so
    /// its list counts only when it has everything that was seen in the focused one.
    static func files(seen: [URL], isWhole: Bool, askFinder: () -> Answer) -> Answer {
        guard !isWhole else { return .files(seen) }
        guard !seen.isEmpty, case let answer = askFinder() else { return .unreadable }
        guard case let .files(all) = answer else { return answer }
        func paths(_ urls: [URL]) -> Set<String> { Set(urls.map(\.standardizedFileURL.path)) }
        return paths(seen).isSubset(of: paths(all)) ? answer : .unreadable
    }

    /// Asks Finder for its selection. `mayAskUser`: macOS may show its question, which waits for the user.
    static func read(mayAskUser: Bool) -> Answer {
        let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        guard let address = finder.aeDesc else { return .unreadable }
        switch AEDeterminePermissionToAutomateTarget(address, AEEventClass(kAECoreSuite), AEEventID(kAEGetData), mayAskUser) {
        case noErr: break
        case OSStatus(errAEEventNotPermitted), -1744: return .notAllowed // -1744: it would have to ask the user first
        default: return .unreadable
        }
        // `selection as «class furl»` — Finder resolves symlinks to their targets when asked for an alias list.
        let property = NSAppleEventDescriptor.record()
        property.setDescriptor(NSAppleEventDescriptor(typeCode: code("prop")), forKeyword: code("want"))
        property.setDescriptor(NSAppleEventDescriptor(enumCode: code("prop")), forKeyword: code("form"))
        property.setDescriptor(NSAppleEventDescriptor(typeCode: code("sele")), forKeyword: code("seld"))
        property.setDescriptor(.null(), forKeyword: code("from"))
        guard let selection = property.coerce(toDescriptorType: code("obj ")) else { return .unreadable }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), targetDescriptor: finder,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(selection, forKeyword: AEKeyword(keyDirectObject))
        event.setParam(NSAppleEventDescriptor(typeCode: code("furl")), forKeyword: AEKeyword(keyAERequestedType))
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2),
              let list = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)), list.numberOfItems > 0 else { return .unreadable }
        let files = (1...list.numberOfItems).compactMap { list.atIndex($0)?.fileURLValue }
        return files.count == list.numberOfItems ? .files(files) : .unreadable
    }

    private static func code(_ text: StaticString) -> OSType {
        text.withUTF8Buffer { $0.reduce(0) { $0 << 8 | OSType($1) } }
    }
}
