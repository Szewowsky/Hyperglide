import AppKit
import Combine
import GlideCore
import SwiftUI

/// A license or third-party notice document loaded from the app bundle's Resources directory.
struct BundleLicenseDocument: Equatable, Identifiable {
    let id: String
    let title: String
    let fileName: String
    let url: URL?
    let contents: String?
}

/// Resolves and reads `LICENSE` and `THIRD_PARTY_NOTICES.md` bundled inside `.app/Contents/Resources/`.
enum BundleLicenses {
    static func load(from bundle: Bundle = .main) -> [BundleLicenseDocument] {
        [
            loadDocument(
                id: "license",
                title: L10n.tr("licenses.doc.license"),
                fileName: "LICENSE",
                resourceName: "LICENSE",
                extensionName: nil,
                bundle: bundle
            ),
            loadDocument(
                id: "third-party-notices",
                title: L10n.tr("licenses.doc.third_party"),
                fileName: "THIRD_PARTY_NOTICES.md",
                resourceName: "THIRD_PARTY_NOTICES",
                extensionName: "md",
                bundle: bundle
            ),
        ]
    }

    static func availableURLs(in bundle: Bundle = .main) -> [URL] {
        load(from: bundle).compactMap(\.url)
    }

    private static func loadDocument(
        id: String,
        title: String,
        fileName: String,
        resourceName: String,
        extensionName: String?,
        bundle: Bundle
    ) -> BundleLicenseDocument {
        let url = bundle.url(forResource: resourceName, withExtension: extensionName)
        let contents = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return BundleLicenseDocument(id: id, title: title, fileName: fileName, url: url, contents: contents)
    }
}

/// Displays the bundled `LICENSE` and `THIRD_PARTY_NOTICES.md` files from `Contents/Resources/`.
@MainActor
final class LicensesWindowController: NSObject, NSWindowDelegate {
    static let defaultContentSize = NSSize(width: 720, height: 560)
    static let minimumContentSize = NSSize(width: 540, height: 400)

    private let window: UIEditableWindow
    private let bundle: Bundle
    private let documents: [BundleLicenseDocument]
    private var localizationCancellable: AnyCancellable?

    init(
        bundle: Bundle = .main,
        revealInFinder: @escaping ([URL]) -> Void = { urls in
            guard !urls.isEmpty else { return }
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    ) {
        self.bundle = bundle
        self.documents = BundleLicenses.load(from: bundle)
        window = UIEditableWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        super.init()

        window.title = L10n.tr("licenses.window_title")
        localizationCancellable = AppLocalization.shared.$revision.sink { [weak self] _ in
            self?.window.title = L10n.tr("licenses.window_title")
        }
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minimumContentSize
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = SettingsTheme.nsCanvas
        window.titlebarAppearsTransparent = true

        let host = NSHostingView(rootView: LicensesView(
            documents: documents,
            onRevealInFinder: { [weak self] in
                guard let self else { return }
                revealInFinder(self.documents.compactMap(\.url))
            },
            onClose: { [weak window] in window?.close() }
        ).followsLook())
        host.sizingOptions = [.minSize]
        window.contentView = host
        window.delegate = self
    }

    func show() {
        if !window.isVisible {
            window.center()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func debugSnapshot(to url: URL) -> String {
        window.uiDebugSnapshot(to: url)
    }

    func windowWillClose(_ notification: Notification) {
        if !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }) {
            UIActivation.yieldToPreviousApp()
        }
    }
}

private struct LicensesView: View {
    let documents: [BundleLicenseDocument]
    let onRevealInFinder: () -> Void
    let onClose: () -> Void

    @State private var selectedID: String
    @ObservedObject private var l10n = AppLocalization.shared

    init(
        documents: [BundleLicenseDocument],
        onRevealInFinder: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.documents = documents
        self.onRevealInFinder = onRevealInFinder
        self.onClose = onClose
        _selectedID = State(initialValue: documents.first?.id ?? "license")
    }

    private var selectedDocument: BundleLicenseDocument? {
        documents.first { $0.id == selectedID } ?? documents.first
    }

    private var hasAnyURL: Bool {
        documents.contains { $0.url != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker(l10n.tr("licenses.picker"), selection: $selectedID) {
                    ForEach(documents) { doc in
                        Text(localizedTitle(for: doc)).tag(doc.id)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Spacer()

                if hasAnyURL {
                    Button(l10n.tr("licenses.reveal_finder"), action: onRevealInFinder)
                        .controlSize(.small)
                }

                Button(l10n.tr("licenses.close"), action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }

            if let doc = selectedDocument {
                if let contents = doc.contents {
                    ScrollView {
                        Text(contents)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SettingsTheme.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .background(SettingsCardBackground(cornerRadius: 10))
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.format("licenses.missing_title", doc.fileName))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SettingsTheme.ink)
                        Text(l10n.tr("licenses.missing_detail"))
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsTheme.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(16)
                    .background(SettingsCardBackground(cornerRadius: 10))
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsTheme.canvas)
    }

    private func localizedTitle(for doc: BundleLicenseDocument) -> String {
        switch doc.id {
        case "license": return l10n.tr("licenses.doc.license")
        case "third-party-notices": return l10n.tr("licenses.doc.third_party")
        default: return doc.title
        }
    }
}
