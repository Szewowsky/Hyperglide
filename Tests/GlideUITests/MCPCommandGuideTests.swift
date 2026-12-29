import AppKit
import SwiftUI
import XCTest
@testable import Glide
@testable import GlideCore

@MainActor
final class MCPCommandGuideTests: XCTestCase {
    private let helper = URL(fileURLWithPath: "/Test folder/It's $HOME & $(echo test) [*]/Hyperglide.app/Contents/Helpers/hyperglide-mcp")

    func testOnlyTheHelperIsPassedAndOnlyAnExplicitMissAllowsCodexToAdd() {
        let quoted = #"'/Test folder/It'\''s $HOME & $(echo test) [*]/Hyperglide.app/Contents/Helpers/hyperglide-mcp'"#
        XCTAssertEqual(MCPCommandGuide.claudeCode.add(helper: helper), "claude mcp add --scope user hyperglide -- \(quoted)")
        XCTAssertEqual(MCPCommandGuide.codex.add(helper: helper),
                       #"if [ "$(codex mcp get hyperglide 2>&1)" = "Error: No MCP server named 'hyperglide' found." ]; then codex mcp add hyperglide -- \#(quoted); else codex mcp get hyperglide; fi"#)
        XCTAssertEqual(MCPCommandGuide.claudeCode.check, "claude mcp get hyperglide")
        XCTAssertEqual(MCPCommandGuide.claudeCode.remove, "claude mcp remove --scope user hyperglide")
        XCTAssertEqual(MCPCommandGuide.codex.check, "codex mcp get hyperglide")
        XCTAssertEqual(MCPCommandGuide.codex.remove, "codex mcp remove hyperglide")
    }

    func testNoCommandForRemoteOrMultilineInput() throws {
        for client in MCPCommandGuide.allCases {
            XCTAssertNil(client.add(helper: try XCTUnwrap(URL(string: "https://example.org/helper"))))
            XCTAssertNil(client.add(helper: URL(fileURLWithPath: "/test\nfolder/helper")))
        }
    }

    func testBothGuidesWrapAndCopyOnlyTheSelectedTextOffscreen() async throws {
        let oldLook = AppearanceStore.shared.style
        AccessibleTexts.enable(true)
        defer {
            AccessibleTexts.enable(false)
            AppearanceStore.shared.set(oldLook)
            AppLocalization.shared.resetToSystem()
        }
        let folder = ProcessInfo.processInfo.environment["HG_RENDERS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for (language, tag) in [(InterfaceLanguage.polish, "pl"), (.english, "en")] {
            AppLocalization.shared.setSelection(language)
            for client in MCPCommandGuide.allCases {
                var copied: [String] = []
                let guide = MCPCommandGuideView(helper: helper, isExpanded: true, client: client, showsManagement: true, copyText: { copied.append($0) })
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: .darkAqua)
                window.backgroundColor = SettingsTheme.nsCanvas
                window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
                    SettingsDetailHeader(section: .agents, compact: true)
                    Form { guide }.settingsForm()
                }.background(SettingsTheme.canvas).tint(Color.uiAccent).followsLook())
                let name = "guide-\(client.rawValue)-\(tag)"
                for palette in [AppearanceStyle.Palette.logo, .lime, .graphite, .custom] {
                    var look = AppearanceStyle(customHex: "#ffff00")
                    look.palette = palette
                    AppearanceStore.shared.set(look)
                    window.setContentSize(NSSize(width: 456, height: 500))
                    try await render(window, to: folder?.appendingPathComponent("\(name)-\(palette.rawValue).png"))
                }
                window.setContentSize(NSSize(width: 456, height: 1050))
                try await render(window, to: folder?.appendingPathComponent("\(name)-full.png"))
                XCTAssertFalse(window.isVisible)
                XCTAssertTrue(window.canBecomeKey)
                let shown = AccessibleTexts.all(in: window).joined(separator: "\n")
                for key in ["mcp.guide.t3", "mcp.guide.duration", "mcp.guide.compare", "mcp.guide.remove"] {
                    XCTAssertTrue(shown.contains(L10n.tr(key)), "\(name) missing \(key) in \(shown)")
                }
                XCTAssertEqual(shown.contains(L10n.tr("mcp.guide.codex.warning")), client == .codex)
                XCTAssertFalse(shown.contains("--connection"))
                XCTAssertFalse(shown.contains("HYPERGLIDE_MCP_SECRET"))
                XCTAssertTrue(copied.isEmpty)
                let prompt = language == .polish ? "Hyperglide pair_status — pokaż kod lub stan" : "Hyperglide pair_status — show code or state"
                let commands = [try XCTUnwrap(client.add(helper: helper)), prompt, client.check, client.remove]
                for (action, command) in zip(["add", "prompt", "check", "remove"], commands) {
                    let label = L10n.format("mcp.guide.copy.\(action)", client.rawValue)
                    let control = try XCTUnwrap(button(named: label, in: window), "\(name) missing \(label) in \(shown)")
                    _ = control.perform(NSSelectorFromString("accessibilityPerformPress"))
                    try await Task.sleep(for: .milliseconds(50))
                    XCTAssertEqual(copied.last, command)
                }
                XCTAssertEqual(copied, commands)
            }
        }
    }

    private func render(_ window: NSWindow, to url: URL?) async throws {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = AccessibleTexts.all(in: window)
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(window.contentView?.bounds.width, 456)
        if let url { XCTAssertTrue(window.uiDebugSnapshot(to: url).hasPrefix("window ")) }
    }

    private func button(named label: String, in window: NSWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            func read(_ name: String) -> Any? { object.responds(to: NSSelectorFromString(name)) ? object.value(forKey: name) : nil }
            if read("accessibilityRole") as? String == "AXButton",
               [read("accessibilityLabel") as? String, read("accessibilityTitle") as? String].contains(label) { return object }
            for case let child as NSObject in read("accessibilityChildren") as? [Any] ?? [] {
                if let match = find(child) { return match }
            }
            for child in (object as? NSView)?.subviews ?? [] { if let match = find(child) { return match } }
            return nil
        }
        return window.contentView.flatMap(find)
    }
}
