import AppKit
import GlideCore
import SwiftUI

/// The apps to choose from. The ones with the switch on come first; a row stays where it is while it is switched.
@MainActor
final class NoScreenshotsModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        /// In lowercase.
        let id: String
        let name: String
        /// nil: not on this Mac any more.
        let url: URL?
    }

    /// nil: still reading.
    @Published private(set) var rows: [Row]?
    @Published var query = ""
    private let installed: @Sendable (_ running: [URL]) -> [InstalledApps.Listed]

    init(installed: @escaping @Sendable (_ running: [URL]) -> [InstalledApps.Listed] = { InstalledApps.all(and: $0) }) {
        self.installed = installed
    }

    var shown: [Row] {
        let words = Self.plain(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let rows = rows ?? []
        return words.isEmpty ? rows : rows.filter { Self.plain($0.name).localizedStandardContains(words) || $0.id.localizedStandardContains(words) }
    }

    /// `localizedStandardContains` finds “ą” by “a”, but not “ł” by “l”.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "ł", with: "l").replacingOccurrences(of: "Ł", with: "L")
    }

    func load(_ list: AppsWithoutScreenshots) async {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        let installed = installed
        let apps = await Task.detached(priority: .userInitiated) { installed(running) }.value
        rows = Self.rows(list, apps)
    }

    static func rows(_ list: AppsWithoutScreenshots, _ apps: [InstalledApps.Listed]) -> [Row] {
        let here = apps.filter { $0.id.lowercased() != "app.hyperglide.mac" && AppsWithoutScreenshots.isIdentifier($0.id) }
            .map { Row(id: $0.id.lowercased(), name: $0.name, url: $0.url) }
        let known = Set(here.map(\.id))
        let gone = list.names.filter { !known.contains($0.key) }.map { Row(id: $0.key, name: $0.value, url: nil) }
        return (here + gone).sorted {
            let first = list.contains($0.id), second = list.contains($1.id)
            guard first == second else { return first }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// “No screenshots”, a section of “Behavior” in Settings.
struct NoScreenshotsView: View {
    @ObservedObject var settings: AppSettings
    @StateObject private var model: NoScreenshotsModel
    @FocusState private var isSearching: Bool
    @ObservedObject private var l10n = AppLocalization.shared

    /// Tests bring their own model; the default one reads the folders of this Mac.
    init(settings: AppSettings, model: NoScreenshotsModel? = nil) {
        self.settings = settings
        _model = StateObject(wrappedValue: model ?? NoScreenshotsModel())
    }

    var body: some View {
        Section {
            if settings.appsWithoutScreenshots.isUnreadable {
                SettingsStatusBanner(symbol: "exclamationmark.triangle.fill", tone: .warning,
                                     headline: l10n.tr("settings.no_screenshots.unreadable.title"),
                                     detail: l10n.tr("settings.no_screenshots.unreadable.detail"),
                                     actionTitle: l10n.tr("settings.no_screenshots.unreadable.confirm"),
                                     onAction: { settings.appsWithoutScreenshots.confirm() })
            }
            SettingsInfoRow(systemImage: "text.alignleft", title: l10n.tr("settings.no_screenshots.text.title"),
                            detail: l10n.tr("settings.no_screenshots.text.detail"))
                .accessibilityElement(children: .combine)
            search
            apps
        } header: {
            VStack(alignment: .leading, spacing: 3) {
                Text(l10n.tr("settings.no_screenshots.title"))
                Text(l10n.tr("settings.no_screenshots.intro")).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        } footer: {
            SettingsFooterText(l10n.tr("settings.no_screenshots.footer"))
        }
        .task { await model.load(settings.appsWithoutScreenshots) }
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(SettingsTheme.inkSecondary).accessibilityHidden(true)
            TextField("", text: $model.query, prompt: Text(l10n.tr("settings.no_screenshots.search")))
                .textFieldStyle(.plain)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .focused($isSearching)
                .accessibilityLabel(l10n.tr("settings.no_screenshots.search"))
        }
        .font(.system(size: 13))
        .contentShape(Rectangle())
        .onTapGesture { isSearching = true }
    }

    private static let rowHeight: CGFloat = 44

    @ViewBuilder
    private var apps: some View {
        let shown = model.shown
        if model.rows == nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 10)
        } else if shown.isEmpty {
            Text(l10n.tr("settings.no_screenshots.no_match")).font(.system(size: 13)).foregroundStyle(.secondary)
        } else {
            // A Mac has hundreds of apps: only the rows in sight are made.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { row($0).frame(height: Self.rowHeight) }
                }
            }
            .frame(height: Self.rowHeight * min(CGFloat(shown.count), 6.5))
        }
    }

    private func row(_ app: NoScreenshotsModel.Row) -> some View {
        let isOn = settings.appsWithoutScreenshots.contains(app.id)
        let state = l10n.tr(isOn ? "settings.no_screenshots.on" : "settings.no_screenshots.off")
        return HStack(spacing: 12) {
            Group {
                if let url = app.url {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 20)).foregroundStyle(SettingsTheme.inkSecondary)
                }
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(state).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle("", isOn: Binding(get: { settings.appsWithoutScreenshots.contains(app.id) },
                                     set: { settings.appsWithoutScreenshots.set($0, app.id, name: app.name) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("\(l10n.tr("settings.no_screenshots.title")): \(app.name)")
                .accessibilityHint(state)
        }
        .padding(.trailing, 12)
    }
}
