import CoreGraphics
import Foundation
import GlideCore
import ImageIO
import UniformTypeIdentifiers

/// An image an agent put on the Shelf: what its bytes really are, and the preview made from them. The bytes themselves are
/// never changed.
enum ShelfImage {
    enum Format: String, Codable, Sendable {
        case png, jpeg

        var name: String { self == .png ? "PNG" : "JPEG" }
        var fileName: String { self == .png ? "original.png" : "original.jpg" }
        fileprivate var type: UTType { self == .png ? .png : .jpeg }
        fileprivate var signature: [UInt8] { self == .png ? [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] : [0xFF, 0xD8, 0xFF] }
    }

    enum Problem: Error, Equatable { case invalid, tooLarge }

    struct Checked: Equatable, Sendable {
        let format: Format
        let width: Int
        let height: Int
        /// A JPEG without the metadata of the original, for pasting and for reading over MCP.
        let preview: Data
    }

    /// Sizes are checked before anything is decoded. Slow: not on the main thread and not inside the archive.
    static func check(_ data: Data, isAllowed: () -> Bool = { true }) throws -> Checked {
        guard data.count <= MCPShelfLimits.maxImageBytes else { throw Problem.tooLarge }
        guard let format = [Format.png, .jpeg].first(where: { data.starts(with: $0.signature) }),
              isComplete(data, format),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == format.type.identifier,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let size = size(of: source) else { throw Problem.invalid }
        guard size.width <= MCPShelfLimits.maxImagePixels / size.height else { throw Problem.tooLarge }
        guard isAllowed() else { throw CancellationError() }
        guard let picture = scaled(source, to: MCPShelfLimits.maxPreviewSide) else { throw Problem.invalid }
        guard let preview = encoded(picture) else { throw Problem.tooLarge }
        guard isAllowed() else { throw CancellationError() }
        // It is pasted as a PNG, which can be much larger.
        guard FieldPaste.pngData(from: preview) != nil else { throw Problem.tooLarge }
        return Checked(format: format, width: size.width, height: size.height, preview: preview)
    }

    /// Render even small images so metadata such as GPS never travels with the preview.
    static func readable(_ archived: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(archived as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = size(of: source), size.width <= MCPShelfLimits.maxImagePixels / size.height else { return nil }
        return scaled(source, to: MCPShelfLimits.maxPreviewSide).flatMap(encoded)
    }

    /// Whether the file goes on to its own end mark, as one that is still being written doesn't. ImageIO calls half a file
    /// complete and fills the rest with grey.
    private static func isComplete(_ data: Data, _ format: Format) -> Bool {
        data.withUnsafeBytes { format == .png ? endsAsPNG($0) : endsAsJPEG($0) }
    }

    /// Length, name, content and checksum of each part, up to `IEND`.
    private static func endsAsPNG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var place = 8
        while bytes.count - place >= 12 {
            let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)))
            guard length <= bytes.count - place - 12 else { return false }
            if bytes[(place + 4)..<(place + 8)].elementsEqual("IEND".utf8) { return true }
            place += 12 + length
        }
        return false
    }

    /// Parts with a length, and after the start of each scan its data up to the next real mark, until `FF D9`. A picture
    /// inside the metadata has an end of its own, which is skipped with them.
    private static func endsAsJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var place = 2
        while bytes.count - place >= 2 {
            guard bytes[place] == 0xFF else { return false }
            let mark = bytes[place + 1]
            if mark == 0xD9 { return true }
            // Filling before a mark.
            if mark == 0xFF { place += 1; continue }
            guard bytes.count - place >= 4 else { return false }
            place += 2 + Int(bytes[place + 2]) << 8 + Int(bytes[place + 3])
            guard mark == 0xDA else { continue }
            // In the data FF is followed by 00 or by a restart mark, D0 to D7.
            while place + 1 < bytes.count, bytes[place] != 0xFF || bytes[place + 1] == 0 || (0xD0...0xD7).contains(bytes[place + 1]) { place += 1 }
        }
        return false
    }

    private static func size(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? (height, width) : (width, height)
    }

    /// Never larger than the original. Turned the way the original asks to be shown, on white where it is transparent.
    private static func scaled(_ source: CGImageSource, to side: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return drawn(image, width: image.width, height: image.height)
    }

    private static func drawn(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(area)
        context.interpolationQuality = .high
        context.draw(image, in: area)
        return context.makeImage()
    }

    /// The best quality that fits, then a smaller picture.
    private static func encoded(_ image: CGImage) -> Data? {
        var image = image
        while true {
            for quality in [0.85, 0.7, 0.55, 0.4] {
                if let data = jpeg(image, quality: quality), data.count <= MCPShelfLimits.maxPreviewBytes { return data }
            }
            guard max(image.width, image.height) > 512,
                  let smaller = drawn(image, width: max(1, image.width * 3 / 4), height: max(1, image.height * 3 / 4)) else { return nil }
            image = smaller
        }
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
