import Foundation

// Handing one approved picture to the file sheet of one measured form. The sheet is
// handled only here and in the app: the model gives the number of an approved picture and hears nothing back.

/// One approved picture. Without its name, its folder and its bytes, so it may stand in a plan.
public struct SkillImageRecord: Equatable, Codable, Sendable {
    public enum Format: String, Codable, Sendable { case png, jpeg }

    /// Made for one choice of the user. The same file chosen again is another material.
    public let id: UUID
    public let format: Format
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let digest: String

    public init(id: UUID = UUID(), format: Format, width: Int, height: Int, data: Data) {
        self.id = id
        self.format = format
        self.width = width
        self.height = height
        byteCount = data.count
        digest = SkillFolderManifest.sha256Hex(data)
    }

    public func matches(_ data: Data) -> Bool { data.count == byteCount && SkillFolderManifest.sha256Hex(data) == digest }

    /// The only thing about it that the model gets.
    var reference: String { id.uuidString.lowercased() }
}

/// What is known about one open file sheet. A fact that couldn't be read is nil. There is no place here for anything that
/// stands in the sheet: no file names, no folders, no picture of it.
public struct SkillFileSheet: Equatable, Sendable {
    public enum Owner: Sendable {
        case sameProcess
        /// The system's own service, established by its identity and not by its name.
        case verifiedSystemService
        case unverified
    }

    public enum Look: Equatable, Sendable {
        case none
        /// A press was accepted, but the sheet isn't visible yet. The screen is already private.
        case opening
        case open(SkillFileSheet)
        /// Nobody can tell whether a sheet is open.
        case unreadable
    }

    /// Of this one sheet. Another one never has the same.
    public var id: String
    public var owner: Owner
    /// The window it hangs from.
    public var parentWindow: String?
    /// The page that asked for the file. No source outside a browser.
    public var source: SkillPageSource?
    public var path: String?
    public var picksOneFile: Bool?
    /// It was opened by the press of this very step.
    public var followsPress: Bool?
    /// No other choice is waiting in this app.
    public var isOnlyOne: Bool?
    /// It has the keyboard, and the window and the tab behind it are the ones in front.
    public var isInFront: Bool?

    public init(id: String, owner: Owner, parentWindow: String?, source: SkillPageSource?, path: String?, picksOneFile: Bool?,
                followsPress: Bool?, isOnlyOne: Bool?, isInFront: Bool?) {
        self.id = id
        self.owner = owner
        self.parentWindow = parentWindow
        self.source = source
        self.path = path
        self.picksOneFile = picksOneFile
        self.followsPress = followsPress
        self.isOnlyOne = isOnlyOne
        self.isInFront = isInFront
    }

    /// Every fact has to be known and right, also when the sheet belongs to the app itself.
    func mayReceive(window: String, source: SkillPageSource?, path: String) -> Bool {
        !id.isEmpty && owner != .unverified && !window.isEmpty && parentWindow == window && self.source == source && self.path == path
            && [picksOneFile, followsPress, isOnlyOne, isInFront].allSatisfy { $0 == true }
    }
}

/// What came of giving a copy to a sheet.
public enum SkillFileAnswer: Sendable {
    /// The sheet surely got nothing, so nothing needs the copy.
    case withheld
    case given
    /// It was tried, and nobody can tell.
    case unknown
}

/// The private copy of the approved picture and the sheet it goes to. A run never learns where the copy is.
@MainActor
public struct SkillFileGiver {
    /// Makes the copy. False when there is none that is the approved picture to the last byte.
    public let prepare: @MainActor (SkillImageRecord) async -> Bool
    /// Reads the copy again. True while it is still the approved picture.
    public let isIntact: @MainActor () -> Bool
    /// The copy may go, because no form ever got it.
    public let discard: @MainActor () -> Void
    public let sheet: @MainActor () async -> SkillFileSheet.Look
    /// The approved window is still there and Hyperglide may still act on it. Reads neither the form nor the sheet, so it can be
    /// asked while the sheet is open.
    public let mayGive: @MainActor () -> Bool
    /// Gives the copy to exactly this sheet, once. Unless it was withheld, the form may need the copy from here on.
    public let choose: @MainActor (_ sheet: String) async -> SkillFileAnswer

    public init(prepare: @escaping @MainActor (SkillImageRecord) async -> Bool, isIntact: @escaping @MainActor () -> Bool,
                discard: @escaping @MainActor () -> Void, sheet: @escaping @MainActor () async -> SkillFileSheet.Look,
                mayGive: @escaping @MainActor () -> Bool, choose: @escaping @MainActor (_ sheet: String) async -> SkillFileAnswer) {
        self.prepare = prepare
        self.isIntact = isIntact
        self.discard = discard
        self.sheet = sheet
        self.mayGive = mayGive
        self.choose = choose
    }
}

/// How far the picture got. Whether the page has read the file can't be seen from outside, so nothing here says it has.
public enum SkillFileProgress: Equatable, Sendable {
    /// The button that opens the sheet was pressed. The form has no file from here.
    case opening
    /// The copy was offered to the sheet, and nobody knows whether it took it.
    case tried
    /// The sheet got the copy. What came of it wasn't confirmed.
    case given
    /// The sheet closed and the form shows a chosen file, as it was measured.
    case chosen

    /// The form may still read the copy.
    public var needsCopy: Bool { self != .opening }
}
