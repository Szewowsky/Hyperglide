import GlideCore
import ImageIO
import SwiftUI

/// Where an imported skill comes from and what approving it does, above the comparison and the source.
struct SkillImportNote: View {
    let source: SkillImport
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.format("skills.import.summary", source.name, String(source.files.count),
                             String(source.files.values.reduce(0) { $0 + $1.count })))
                .font(.system(size: 13, weight: .medium))
                .monospacedDigit()
            if source.existing != nil {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.uiNotice)
                        .accessibilityHidden(true)
                    Text(l10n.format("skills.import.replaces", source.name))
                }
                .font(.system(size: 12))
            }
            Text(l10n.tr("skills.import.copy_note"))
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
            // The comparison below shows what was approved before.
            Text(source.existing?.approved.map { $0.assignments != .empty } == true
                 ? l10n.tr("skills.import.assignments_dropped") : l10n.tr("skills.import.assignments_note"))
                .font(.system(size: 11.5))
                .foregroundStyle(SettingsTheme.inkSecondary)
            if !source.emptyFolders.isEmpty {
                Text(l10n.format("skills.import.empty_folders",
                                 SkillDocument.markInvisibleCharacters(in: source.emptyFolders.joined(separator: ", "))))
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsTheme.inkSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }
}

/// Shown in the library while the chosen folder is being read.
struct SkillImportProgress: View {
    @ObservedObject var library: SkillLibrary
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(l10n.tr("skills.import.reading"))
                .font(.system(size: 12.5))
            Spacer(minLength: 8)
            Button(l10n.tr("skills.draft.cancel")) { library.cancelImport() }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsCardBackground())
    }
}

/// A still picture among the attachments. Only its header is read here, the pixels when it comes on screen.
struct SkillImage: Equatable, Sendable {
    private static let types: Set<String> = ["public.png", "public.jpeg", "org.webmproject.webp", "public.heic"]
    /// A small file can unpack to gigabytes.
    private static let maxPixels = 50_000_000

    let data: Data
    let width: Int
    let height: Int

    init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, Self.types.contains(type),
              // Further frames would stay unseen.
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= Self.maxPixels / height else { return nil }
        self.data = data
        self.width = width
        self.height = height
    }

    func thumbnail() -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
    }
}

struct SkillImageView: View {
    let image: SkillImage
    let name: String
    var height: CGFloat = 140
    @State private var thumbnail: CGImage?
    @ObservedObject private var l10n = AppLocalization.shared

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(SettingsTheme.well)
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2).resizable().scaledToFit()
            }
        }
        // The place is kept from the start, so nothing moves when the picture appears.
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(l10n.format("skills.changes.image_a11y", name))
        .task(id: image) {
            let image = image
            thumbnail = await Task.detached(priority: .userInitiated) { image.thumbnail() }.value
        }
    }
}
