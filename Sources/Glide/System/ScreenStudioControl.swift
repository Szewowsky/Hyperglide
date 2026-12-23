import AppKit
import CoreGraphics
import Foundation
import GlideCore

// MARK: - Recording state (what Glide reads from recording_get_state)

/// The parts of `recording_get_state` Glide uses. Window titles, app names and device names are never
/// read: they can hold private content and are not needed to control a recording.
struct ScreenStudioRecordingState: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case recording
        case paused
        /// A state this version does not know (starting, finishing…). Treated as busy.
        case other(String)
    }

    var phase: Phase
    var elapsedMs: Int?
    var markerCount: Int
    var isCaptureOpen: Bool
    /// The recording's own identifier, only when `recording_get_state` sends one as `recordingId`. Screen Studio
    /// 4.2.1 as modelled in the tests sends none; nothing is derived from phase, time or markers instead.
    var recordingID: String?
    /// Display bounds in global display points (top-left origin, y down, as CGDisplayBounds).
    var displays: [CGRect]

    init(phase: Phase, elapsedMs: Int? = nil, markerCount: Int = 0, isCaptureOpen: Bool = false,
         recordingID: String? = nil, displays: [CGRect] = []) {
        self.phase = phase
        self.elapsedMs = elapsedMs
        self.markerCount = markerCount
        self.isCaptureOpen = isCaptureOpen
        self.recordingID = recordingID
        self.displays = displays
    }

    init(json: Any) throws {
        guard let object = json as? [String: Any], let state = object["state"] as? String else {
            throw ScreenStudioError.protocolFailure(L10n.tr("ss.state.unreadable"))
        }
        switch state {
        case "idle": phase = .idle
        case "recording": phase = .recording
        case "paused": phase = .paused
        default: phase = .other(state)
        }
        elapsedMs = (object["elapsedMs"] as? NSNumber)?.intValue
        markerCount = (object["markerCount"] as? NSNumber)?.intValue ?? 0
        isCaptureOpen = object["isCaptureOpen"] as? Bool ?? false
        switch object["recordingId"] {
        case let id as String where !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: recordingID = id
        case let id as NSNumber where CFGetTypeID(id) != CFBooleanGetTypeID(): recordingID = id.stringValue
        default: recordingID = nil
        }
        let devices = object["devices"] as? [String: Any]
        displays = (devices?["displays"] as? [[String: Any]] ?? []).compactMap { display in
            guard let bounds = display["bounds"] as? [String: Any],
                  let x = (bounds["x"] as? NSNumber)?.doubleValue, let y = (bounds["y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["height"] as? NSNumber)?.doubleValue else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }
}

/// What `recording_start` records.
enum ScreenStudioRecordingSource: Equatable, Sendable {
    /// The display the cursor is on (Screen Studio picks it when the call arrives).
    case displayUnderCursor
    /// An area in global display points (top-left origin, y down, as CGDisplayBounds).
    case area(CGRect)

    var json: [String: Any] {
        switch self {
        case .displayUnderCursor:
            return ["type": "display"]
        case .area(let rect):
            return ["type": "area", "bounds": ["x": rect.origin.x, "y": rect.origin.y,
                                               "width": rect.size.width, "height": rect.size.height]]
        }
    }
}

/// Camera, microphone and system audio for `recording_start`.
enum ScreenStudioDeviceSelection: Equatable, Sendable {
    /// Whatever is picked in Screen Studio now (the arguments are left out).
    case picked
    /// No camera, no microphone, no system audio (explicit JSON nulls).
    case none
}

// MARK: - Launching Screen Studio

@MainActor
protocol ScreenStudioAppLauncher: AnyObject {
    var isInstalled: Bool { get }
    var isRunning: Bool { get }
    func launch(activate: Bool) async throws
}

@MainActor
final class ScreenStudioWorkspaceLauncher: ScreenStudioAppLauncher {
    static let bundleIdentifier = "com.timpler.screenstudio"

    private var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier) }

    var isInstalled: Bool { appURL != nil }

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).isEmpty
    }

    func launch(activate: Bool) async throws {
        guard let url = appURL else { throw ScreenStudioError.notInstalled }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        configuration.addsToRecentItems = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            try Task.checkCancellation()
            throw ScreenStudioError.launchFailed(error.localizedDescription)
        }
    }
}

// MARK: - Control

/// Time limits for every step. Each is a hard cap on one HTTP exchange or wait.
struct ScreenStudioTimeouts: Equatable, Sendable {
    var connect: TimeInterval = 3
    var read: TimeInterval = 5
    var control: TimeInterval = 10
    /// recording_start returns once recording runs; Screen Studio may first ask the user for consent.
    var start: TimeInterval = 45
    /// recording_finish stops and opens the project.
    var finish: TimeInterval = 90
    /// How long to wait for the MCP server after launching Screen Studio.
    var launchWait: TimeInterval = 20
    var launchPoll: TimeInterval = 0.5

    static let standard = ScreenStudioTimeouts()
}

/// Voice control of Screen Studio 4.2.1 through its local MCP server (http://127.0.0.1:38240/mcp).
///
/// Every command reads the recording state first and acts only when it fits: no second recording is
/// started, nothing is paused that is not recording. Commands that change the recording are sent once and
/// never repeated on a timeout or a dropped connection. Nothing is ever discarded: recording_cancel and
/// recording_restart are not callable. Screen Studio is launched (NSWorkspace) only for `.start` and
/// `.openControls`. Confirmation before starting and hiding Glide's panel are the caller's job.
///
/// Confirming every change (`approve` given): `.pause`, `.resume`, `.marker` and `.finish` ask once the recording
/// is known, then read the state again and act only on the same recording (same `recordingId`) in a phase that
/// still fits. Without an identifier, before or after the question, nothing is asked or done
/// (`risk.consent.stopped_unverifiable`); another recording or phase after the question stops the command
/// (`risk.consent.stopped_changed`). `.openControls` asks before Screen Studio is launched or the capture opened.
/// `.start` (its own confirmation) and `.status` (read only) never ask. Without `approve` nothing changes.
///
/// Cancelling the awaiting task (Stop, a mode change) throws `CancellationError`: no read, launch or control
/// tool follows, the gate is released, nothing done is undone and no Stop is sent. A control tool cancelled
/// in flight: see `ScreenStudioMCPClient`.
@MainActor
final class ScreenStudioControl {
    var onRecordingStatus: ((Bool) -> Void)?
    private let client: ScreenStudioMCPClient
    private let launcher: any ScreenStudioAppLauncher
    private let timeouts: ScreenStudioTimeouts
    private var isBusy = false

    convenience init() {
        self.init(transport: ScreenStudioURLSessionTransport(), launcher: ScreenStudioWorkspaceLauncher(), timeouts: .standard)
    }

    init(transport: any ScreenStudioHTTPTransport, launcher: any ScreenStudioAppLauncher, timeouts: ScreenStudioTimeouts) {
        self.client = ScreenStudioMCPClient(transport: transport)
        self.launcher = launcher
        self.timeouts = timeouts
    }

    /// Asks the user once; returns on yes, throws on no (or Stop). The caller builds the question.
    typealias Approval = @MainActor () async throws -> Void

    /// Runs `command` and returns Polish feedback for the user. Errors are `ScreenStudioError` with a
    /// Polish `localizedDescription`. `approve`: see "Confirming every change" above.
    func perform(_ command: ScreenStudioCommand, approve: Approval? = nil) async throws -> String {
        try await exclusive {
            switch command {
            case .start: return try await self.startRecording(source: .displayUnderCursor, devices: .picked)
            case .pause: return try await self.pause(approve: approve)
            case .resume: return try await self.resume(approve: approve)
            case .marker: return try await self.addMarker(approve: approve)
            case .finish: return try await self.finish(approve: approve)
            case .status: return try await self.status()
            case .openControls: return try await self.openControls(approve: approve)
            }
        }
    }

    /// Starts recording `bounds` (global display points, top-left origin, as CGDisplayBounds) with no
    /// camera, microphone or system audio: for an isolated smoke test. Same checks as `.start`.
    func startTestArea(_ bounds: CGRect) async throws -> String {
        try await exclusive { try await self.startRecording(source: .area(bounds), devices: .none) }
    }

    /// Starts a recording of `source` with `devices`. Same checks as `.start`.
    func start(source: ScreenStudioRecordingSource, devices: ScreenStudioDeviceSelection) async throws -> String {
        try await exclusive { try await self.startRecording(source: source, devices: devices) }
    }

    // MARK: Commands

    private func startRecording(source: ScreenStudioRecordingSource, devices: ScreenStudioDeviceSelection) async throws -> String {
        let state = try await readState(launchIfNeeded: true, activate: false)
        switch state.phase {
        case .idle:
            break
        case .recording, .paused:
            throw ScreenStudioError.invalidState(L10n.format("ss.msg.already_recording", Self.clock(state.elapsedMs)))
        case .other(let name):
            throw Self.busyState(name)
        }

        if case .area(let rect) = source {
            guard rect.width.isFinite, rect.height.isFinite, rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width > 0, rect.height > 0,
                  state.displays.contains(where: { $0.intersects(rect) }) else {
                throw ScreenStudioError.invalidArea
            }
        }

        try await checkRecordingPermissions()

        var arguments: [String: Any] = ["source": source.json]
        if devices == .none {
            arguments["cameraDeviceId"] = NSNull()
            arguments["microphoneDeviceId"] = NSNull()
            arguments["systemAudio"] = NSNull()
        }
        _ = try await client.callTool("recording_start", arguments: arguments,
                                      action: L10n.tr("ss.action.start"), timeout: timeouts.start)
        switch source {
        case .displayUnderCursor:
            return L10n.tr("ss.msg.started_display")
        case .area(let rect):
            let size = "\(Int(rect.width.rounded()))×\(Int(rect.height.rounded()))"
            let extras = devices == .none ? L10n.tr("ss.msg.started_area_no_devices") : ""
            return L10n.format("ss.msg.started_area", size, extras)
        }
    }

    private func pause(approve: Approval?) async throws -> String {
        var state = try await readState(launchIfNeeded: false)
        switch state.phase {
        case .recording: break
        case .paused: return L10n.format("ss.msg.already_paused", Self.clock(state.elapsedMs))
        case .idle: throw ScreenStudioError.invalidState(L10n.tr("ss.msg.nothing_to_pause"))
        case .other(let name): throw Self.busyState(name)
        }
        if let approve { state = try await confirmSameRecording(state, phases: [.recording], approve: approve) }
        _ = try await client.callTool("recording_pause", action: L10n.tr("ss.action.pause"), timeout: timeouts.control)
        return L10n.format("ss.msg.paused", Self.clock(state.elapsedMs))
    }

    private func resume(approve: Approval?) async throws -> String {
        let state = try await readState(launchIfNeeded: false)
        switch state.phase {
        case .paused: break
        case .recording: return L10n.format("ss.msg.already_recording_short", Self.clock(state.elapsedMs))
        case .idle: throw ScreenStudioError.invalidState(L10n.tr("ss.msg.nothing_to_resume"))
        case .other(let name): throw Self.busyState(name)
        }
        if let approve { _ = try await confirmSameRecording(state, phases: [.paused], approve: approve) }
        _ = try await client.callTool("recording_resume", action: L10n.tr("ss.action.resume"), timeout: timeouts.control)
        return L10n.tr("ss.msg.resumed")
    }

    private func addMarker(approve: Approval?) async throws -> String {
        var state = try await readState(launchIfNeeded: false)
        switch state.phase {
        case .recording: break
        case .paused: throw ScreenStudioError.invalidState(L10n.tr("ss.msg.marker_paused"))
        case .idle: throw ScreenStudioError.invalidState(L10n.tr("ss.msg.marker_idle"))
        case .other(let name): throw Self.busyState(name)
        }
        if let approve { state = try await confirmSameRecording(state, phases: [.recording], approve: approve) }
        _ = try await client.callTool("recording_add_marker", action: L10n.tr("ss.action.marker"), timeout: timeouts.control)
        return L10n.format("ss.msg.marker_added", String(state.markerCount + 1), Self.clock(state.elapsedMs))
    }

    private func finish(approve: Approval?) async throws -> String {
        var state = try await readState(launchIfNeeded: false)
        switch state.phase {
        case .recording, .paused: break
        case .idle: throw ScreenStudioError.invalidState(L10n.tr("ss.msg.nothing_to_finish"))
        case .other(let name): throw Self.busyState(name)
        }
        if let approve { state = try await confirmSameRecording(state, phases: [.recording, .paused], approve: approve) }
        let result = try await client.callTool("recording_finish", action: L10n.tr("ss.action.finish"), timeout: timeouts.finish)
        guard let path = Self.projectPath(in: result) else {
            return L10n.tr("ss.msg.finished_no_project")
        }
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return L10n.format("ss.msg.finished", Self.clock(state.elapsedMs), name)
    }

    /// Whether a recording is running or paused, also one started in Screen Studio itself; nil when that can't be told.
    /// Only reads: it launches nothing and doesn't report to `onRecordingStatus`.
    func readIsRecording() async -> Bool? {
        do {
            return try await readState(launchIfNeeded: false).phase != .idle
        } catch ScreenStudioError.appNotRunning, ScreenStudioError.notInstalled {
            return false
        } catch {
            return nil
        }
    }

    private func status() async throws -> String {
        let state = try await readState(launchIfNeeded: false)
        onRecordingStatus?(state.phase != .idle)
        let markers = state.markerCount == 1
            ? L10n.tr("ss.msg.markers_one")
            : L10n.format("ss.msg.markers_many", String(state.markerCount))
        switch state.phase {
        case .idle:
            return state.isCaptureOpen
                ? L10n.tr("ss.msg.status_idle_open")
                : L10n.tr("ss.msg.status_idle")
        case .recording:
            return L10n.format("ss.msg.status_recording", Self.clock(state.elapsedMs), markers)
        case .paused:
            return L10n.format("ss.msg.status_paused", Self.clock(state.elapsedMs), markers)
        case .other(let name):
            return L10n.format("ss.msg.status_other", name)
        }
    }

    private func openControls(approve: Approval?) async throws -> String {
        if let approve {
            // Ask before anything happens: a running Screen Studio is read first (no launch), so a busy
            // recording is refused without a question; a closed one is launched only after the yes.
            do {
                try Self.checkOpenControls(try await readState(launchIfNeeded: false))
            } catch ScreenStudioError.appNotRunning {}
            try await approve()
            try Task.checkCancellation()
        }
        let state = try await readState(launchIfNeeded: true, activate: true)
        try Self.checkOpenControls(state)
        _ = try await client.callTool("recording_open_capture", action: L10n.tr("ss.action.open_controls"), timeout: timeouts.control)
        return L10n.tr("ss.msg.open_controls_done")
    }

    private static func checkOpenControls(_ state: ScreenStudioRecordingState) throws {
        switch state.phase {
        case .idle: return
        case .recording, .paused:
            throw ScreenStudioError.invalidState(L10n.format("ss.msg.open_controls_busy", Self.clock(state.elapsedMs)))
        case .other(let name): throw Self.busyState(name)
        }
    }

    // MARK: Steps

    /// Confirming every change: asks once for the recording in `state`, then reads the state again and returns it
    /// only when it is the same recording (same non-empty `recordingId`) in one of `phases`. A recording without an
    /// identifier is never asked about. Nothing is retried.
    private func confirmSameRecording(_ state: ScreenStudioRecordingState, phases: [ScreenStudioRecordingState.Phase],
                                      approve: Approval) async throws -> ScreenStudioRecordingState {
        guard let approvedID = state.recordingID else { throw Self.consentStopped(.unverifiable) }
        try await approve()
        try Task.checkCancellation()
        let current = try await readState(launchIfNeeded: false)
        try Task.checkCancellation()
        guard let currentID = current.recordingID else { throw Self.consentStopped(.unverifiable) }
        guard currentID == approvedID, phases.contains(current.phase) else { throw Self.consentStopped(.changed) }
        return current
    }

    private static func consentStopped(_ reason: ConsentStopReason) -> ScreenStudioError {
        .invalidState(reason.safeMessage)
    }

    private func exclusive(_ body: () async throws -> String) async throws -> String {
        try Task.checkCancellation()
        guard !isBusy else { throw ScreenStudioError.busy }
        isBusy = true
        defer { isBusy = false }
        return try await body()
    }

    /// recording_get_state, launching Screen Studio first when allowed and nothing answers.
    private func readState(launchIfNeeded: Bool, activate: Bool = false) async throws -> ScreenStudioRecordingState {
        do {
            return try await fetchState()
        } catch let error as ScreenStudioTransportError {
            client.resetSession()
            try Task.checkCancellation() // no launch after cancellation
            guard error == .unreachable || error == .timedOut else { throw Self.mapReadError(error) }
            guard launcher.isInstalled else { throw ScreenStudioError.notInstalled }
            if launcher.isRunning { throw ScreenStudioError.mcpUnavailable }
            guard launchIfNeeded else { throw ScreenStudioError.appNotRunning }
            try await launcher.launch(activate: activate)
            try await waitForServer()
            do {
                return try await fetchState()
            } catch let error as ScreenStudioTransportError {
                throw Self.mapReadError(error)
            }
        }
    }

    private func fetchState() async throws -> ScreenStudioRecordingState {
        let json = try await client.callTool("recording_get_state", action: L10n.tr("ss.action.status"), timeout: timeouts.read)
        return try ScreenStudioRecordingState(json: json)
    }

    /// Polls `initialize` (read-only) until the freshly launched Screen Studio answers or time runs out.
    private func waitForServer() async throws {
        let deadline = Date().addingTimeInterval(timeouts.launchWait)
        while true {
            try Task.checkCancellation()
            do {
                try await client.connect(timeout: min(timeouts.connect, max(0.05, deadline.timeIntervalSinceNow)))
                return
            } catch is ScreenStudioTransportError {
                client.resetSession()
                guard Date().addingTimeInterval(timeouts.launchPoll) < deadline else { throw ScreenStudioError.mcpUnavailable }
                try await Task.sleep(nanoseconds: UInt64(timeouts.launchPoll * 1_000_000_000))
            }
        }
    }

    private func checkRecordingPermissions() async throws {
        let json = try await client.callTool("app_permissions_get", action: L10n.tr("ss.action.permissions"), timeout: timeouts.read)
        guard let object = json as? [String: Any] else {
            throw ScreenStudioError.protocolFailure(L10n.tr("ss.state.unreadable_permissions"))
        }
        if (object["canRecord"] as? Bool) == true { return }
        var missing: [String] = []
        if (object["isScreenRecordingAllowed"] as? Bool) == false { missing.append(L10n.tr("ss.perm.screen_recording")) }
        if (object["isAccessibilityAllowed"] as? Bool) == false { missing.append(L10n.tr("ss.perm.accessibility")) }
        let list = missing.isEmpty ? L10n.tr("ss.perm.recording_generic") : missing.joined(separator: ", ")
        throw ScreenStudioError.permissionNeeded(L10n.format("ss.error.permission_needed", list))
    }

    // MARK: Helpers

    private static func mapReadError(_ error: ScreenStudioTransportError) -> ScreenStudioError {
        switch error {
        case .unreachable, .timedOut: return .mcpUnavailable
        case .redirected: return .protocolFailure(L10n.tr("ss.state.redirect"))
        case .bodyTooLarge: return .protocolFailure(L10n.tr("ss.state.body_too_large"))
        }
    }

    private static func busyState(_ name: String) -> ScreenStudioError {
        .invalidState(L10n.format("ss.msg.busy_state", name))
    }

    /// The project path in recording_finish's result, whatever key Screen Studio uses for it.
    static func projectPath(in result: Any) -> String? {
        if let path = result as? String {
            return path.hasSuffix(".screenstudio") ? path : nil
        }
        guard let object = result as? [String: Any] else { return nil }
        for key in ["projectPath", "path", "project"] {
            if let path = object[key] as? String, !path.isEmpty { return path }
        }
        return nil
    }

    /// "mm:ss" or "h:mm:ss"; "0:00" when unknown.
    static func clock(_ milliseconds: Int?) -> String {
        let total = max(0, (milliseconds ?? 0) / 1000)
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}
