import AppKit
import GlideCore
import GlideTestSupport
import ImageIO
import XCTest
@testable import Glide

/// Pictures for the card: when they are taken, what is in them, and what makes one invalid. The screen, its windows and the clock
/// are made up. Nothing here captures.
@MainActor
final class TaskFramesTests: XCTestCase {
    /// Draws the windows of the apps a request names, as ScreenCaptureKit does with a filter for them, and nothing else.
    private final class Screen: PerceptionScreenCaptureBackend {
        struct Window { var info: ScreenWindow, id: String, color: CGColor }
        /// From front to back.
        var windows: [Window] = []
        var reads: [(key: PerceptionScreenCapture.StreamKey, crop: CGRect?)] = []
        var origin = CGPoint.zero
        /// Reads wait for `release`, with the picture taken and encoded.
        var isSlow = false
        /// They wait for it while macOS lists the apps, or while it takes the picture.
        enum Step { case filter, shot }
        var holds: Step?
        private(set) var shots = 0, encoded = 0
        /// macOS gives no picture.
        var isBroken = false
        private var held: [CheckedContinuation<Void, Never>] = []
        var waiting: Int { held.count }

        func invalidateDisplays() {}
        func startStream(key: PerceptionScreenCapture.StreamKey, frames: PerceptionFrameStore, generation: UInt64, sampleQueue: DispatchQueue,
                         onStop: @escaping @Sendable (UInt64) -> Void) async -> (any PerceptionStreamHandle)? {
            XCTFail("The card starts no stream")
            return nil
        }

        func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder, perfSlot: PerfTrace.Slot) async -> Data? {
            XCTFail("Nobody is asked before the shot")
            return nil
        }

        /// The steps are the ones of the real backend. Only what they ask macOS for is made up.
        func captureOnce(key: PerceptionScreenCapture.StreamKey, crop: CGRect?, encoder: PerceptionJPEGEncoder, perfSlot: PerfTrace.Slot,
                         isAllowed: @MainActor () -> Bool) async -> Data? {
            reads.append((key, crop))
            let picture = await PerceptionScreenCapture.shoot(isAllowed: isAllowed, filter: { () -> PerceptionScreenCapture.StreamKey? in
                if holds == .filter { await hold() }
                return key
            }, capture: { key in
                shots += 1
                let image = isBroken ? nil : draw(key)
                if holds == .shot { await hold() }
                guard let image else { throw CancellationError() }
                return image
            }, encode: { image in
                encoded += 1
                return encoder.jpeg(from: image, crop: crop)
            })
            if isSlow { await hold() }
            return picture
        }

        private func hold() async { await withCheckedContinuation { held.append($0) } }

        func release() {
            let all = held
            held = []
            all.forEach { $0.resume() }
        }

        private func draw(_ key: PerceptionScreenCapture.StreamKey) -> CGImage? {
            guard let area = key.area else { return nil }
            let context = CGContext(data: nil, width: key.width, height: key.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let scale = CGFloat(key.width) / area.width
            for window in windows.reversed() where key.scope.shows(processID: window.info.pid, bundleID: window.id) {
                let frame = window.info.frame.offsetBy(dx: -origin.x, dy: -origin.y)
                context.setFillColor(window.color)
                context.fill([CGRect(x: frame.minX * scale, y: CGFloat(key.height) - frame.maxY * scale, width: frame.width * scale, height: frame.height * scale)])
            }
            return context.makeImage()
        }
    }

    private final class Permissions: PermissionsProviding {
        var recording = true
        func state(_ kind: PermissionKind) -> PermissionState { kind == .screenRecording && recording ? .granted : .denied }
        func request(_ kind: PermissionKind) async -> PermissionState { XCTFail(); return .denied }
        func openSystemSettings(_ kind: PermissionKind) { XCTFail() }
    }

    private let app = TaskApp(bundleID: "com.example.notes", name: "Notes")
    private let pid: pid_t = 42, foreign: pid_t = 51
    private let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), green = CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
    private let blue = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
    private let main = TaskFrames.Screen(id: 8, frame: CGRect(x: 0, y: 0, width: 1600, height: 1000), pixelsPerPoint: 2)
    private var mac: RemoteMac!
    private var front: pid_t = 42
    private var ends: [AgentTaskReason] = []
    private var place: TaskPlace!
    private var screen: Screen!
    private var permissions: Permissions!
    private var engine: PerceptionEngine!
    private var frames: TaskFrames { engine.taskFrames }
    private var time: UInt64 = 0
    private var sleepers: [CheckedContinuation<Void, Never>] = []
    private let id = UUID()

    override func setUp() async throws {
        mac = try RemoteMac(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        mac.turnOn()
        mac.settings.screenshotPolicy = .always
        begin()
    }

    override func tearDown() async throws {
        place.close()
        engine.taskPlace = nil
        screen.release()
        wake()
        mac.close()
    }

    /// A new task, with everything it needs.
    private func begin() {
        place?.close()
        front = pid
        ends = []
        time = 1000 * NSEC_PER_SEC
        mac.settings.screenshotPolicy = .always
        mac.settings.appsWithoutScreenshots = AppsWithoutScreenshots()
        let copy = InstalledApps.Copy(process: pid, bundle: nil)
        let host = RemoteTasks.Host(running: { _ in [copy] }, activate: { _ in }, front: { [unowned self] in front })
        place = TaskPlace(app: app, copy: copy, host: host, remote: mac.remote, end: { [unowned self] in ends.append($0) })
        screen = Screen()
        screen.windows = [window(pid, app.bundleID, CGRect(x: 100, y: 100, width: 800, height: 500), red)]
        permissions = Permissions()
        let rules = ScreenshotRules(settings: mac.settings, running: { XCTFail("Only the task's app"); return [] })
        engine = PerceptionEngine(settings: mac.settings, capture: PerceptionScreenCapture(backend: screen, rules: rules), permissions: permissions)
        let made = TaskFrames(engine, settings: mac.settings, windows: { [unowned self] in screen.windows.map(\.info) }, screens: { [main] in [main] },
                              now: { [unowned self] in time }, sleep: { [unowned self] _ in await withCheckedContinuation { sleepers.append($0) } })
        engine.taskFrames = made
        engine.taskPlace = place
    }

    private func window(_ pid: pid_t, _ id: String, _ frame: CGRect, _ color: CGColor, layer: Int = 0) -> Screen.Window {
        .init(info: ScreenWindow(pid: pid, layer: layer, frame: frame), id: id, color: color)
    }

    private func wake() {
        let all = sleepers
        sleepers = []
        all.forEach { $0.resume() }
    }

    private func turns() async { for _ in 0..<40 { await Task.yield() } }

    private func pass(_ seconds: Double) async {
        time += UInt64(seconds * 1e9)
        wake()
        await turns()
    }

    /// The card's question, and then whatever it set off.
    @discardableResult
    private func ask(_ task: UUID? = nil) async -> MCPTaskPicture {
        let answer = frames.answer(task ?? id)
        await turns()
        return answer
    }

    private func isFrame(_ answer: MCPTaskPicture) -> Bool { if case .frame = answer { true } else { false } }

    // MARK: When

    func testPicturesOnlyWhileTheCardAsks() async {
        await pass(20)
        XCTAssertEqual(screen.reads.count, 0, "no card, no picture")
        let first = await ask()
        XCTAssertEqual(first, .waiting, "an answer never waits for a picture")
        XCTAssertEqual(screen.reads.count, 1)
        // Two cards of one conversation, or one that asks faster: still one a second.
        for second in 1...4 {
            for _ in 0..<3 { let next = await ask(); XCTAssertTrue(isFrame(next)) }
            XCTAssertEqual(screen.reads.count, second)
            await pass(1)
        }
        XCTAssertEqual(screen.reads.count, 5)
        // The last question was a second ago. For five seconds after it, and then never again.
        for _ in 0..<60 { await pass(0.5) }
        XCTAssertEqual(screen.reads.count, 8, accuracy: 1)
        XCTAssertTrue(sleepers.isEmpty, "nothing ticks on")
        let reads = screen.reads.count, later = await ask()
        XCTAssertEqual(later, .waiting, "the old one is gone from memory")
        XCTAssertEqual(screen.reads.count, reads + 1)
    }

    func testNoShotOrEncodingOnceTheCardStopsAsking() async {
        for step in [Screen.Step.filter, .shot] {
            for delay in [5.0, 7.0] {
                begin()
                screen.holds = step
                await ask()
                XCTAssertEqual(screen.waiting, 1)
                await pass(delay)
                screen.release()
                await turns()
                XCTAssertEqual(screen.shots, step == .filter ? 0 : 1, "\(step) after \(delay)s")
                XCTAssertEqual(screen.encoded, 0, "\(step) after \(delay)s")
                XCTAssertEqual(screen.reads.count, 1)
            }
        }
    }

    func testAnotherQuestionKeepsThePendingReadAllowed() async {
        screen.holds = .filter
        await ask()
        await pass(4)
        await ask()
        await pass(3)
        XCTAssertEqual(screen.waiting, 1)
        screen.release()
        await turns()
        // The next read is still at the filter. Only the first could have taken a picture.
        XCTAssertEqual(screen.shots, 1)
        XCTAssertEqual(screen.encoded, 1)
    }

    func testASlowReadHoldsUpNothingAndItsAgeCountsFromItsStart() async {
        screen.isSlow = true
        await ask()
        for _ in 0..<3 {
            await pass(1)
            let answer = await ask()
            XCTAssertEqual(answer, .waiting)
        }
        XCTAssertEqual(screen.reads.count, 1, "no second one beside it")
        screen.release()
        await turns()
        guard case .frame(_, let age) = await ask() else { return XCTFail() }
        XCTAssertEqual(age, 3000)
        // The next one takes longer than a picture may be old.
        XCTAssertEqual(screen.waiting, 1)
        for _ in 0..<7 { await pass(1); await ask() }
        XCTAssertEqual(screen.reads.count, 2)
        screen.release()
        await turns()
        let late = await ask()
        XCTAssertEqual(late, .waiting)
    }

    func testAPictureThatFailsLeavesTheLastOneToGetOlder() async {
        await ask()
        screen.isBroken = true
        for second in 1...4 {
            await pass(1)
            guard case .frame(_, let age) = await ask() else { return XCTFail("\(second)") }
            XCTAssertEqual(age, Int64(second) * 1000)
        }
        await pass(1)
        let old = await ask()
        XCTAssertEqual(old, .waiting, "at five seconds it is none")
    }

    // MARK: What makes one invalid

    func testEveryLossTakesThePictureAtOnce() async {
        let losses: [(String, MCPTaskPicture.Note, () -> Void, () -> Void)] = [
            ("the app's switch", .protectedApp, { self.mac.settings.appsWithoutScreenshots.set(true, self.app.bundleID, name: "Notes") },
             { self.mac.settings.appsWithoutScreenshots.set(false, self.app.bundleID, name: "Notes") }),
            ("never", .off, { self.mac.settings.screenshotPolicy = .never }, { self.mac.settings.screenshotPolicy = .always }),
            ("screen recording", .off, { self.permissions.recording = false }, { self.permissions.recording = true }),
            ("the front", .notInFront, { self.front = self.foreign; _ = self.place.inFront }, { self.front = self.pid }),
        ]
        for (name, note, lose, regain) in losses {
            for isDuringRead in [false, true] {
                begin()
                await ask()
                let before = await ask()
                XCTAssertTrue(isFrame(before), name)
                if isDuringRead {
                    screen.isSlow = true
                    await pass(1)
                    XCTAssertEqual(screen.waiting, 1, name)
                }
                lose()
                let lost = await ask()
                XCTAssertEqual(lost, .none(note), name)
                regain()
                screen.release()
                await turns()
                let after = await ask()
                XCTAssertEqual(after, .waiting, "\(name): what was seen before doesn't come back")
                screen.isSlow = false
                screen.release()
                await pass(1)
                let new = await ask()
                XCTAssertTrue(isFrame(new), "\(name): a new one does")
                XCTAssertTrue(ends.isEmpty)
            }
        }
    }

    /// Off and on again between two questions: the card must not get what was read before, not even what is still being read.
    func testALossNobodyAskedAboutCountsToo() async {
        let losses: [(String, () -> Void)] = [
            ("the app's switch", { for on in [true, false] { self.mac.settings.appsWithoutScreenshots.set(on, self.app.bundleID, name: "Notes") } }),
            ("never", { self.mac.settings.screenshotPolicy = .never; self.mac.settings.screenshotPolicy = .always }),
            ("the front", { self.front = self.foreign; _ = self.place.inFront; self.front = self.pid }),
        ]
        for (name, blink) in losses {
            for isDuringRead in [false, true] {
                begin()
                if isDuringRead { screen.isSlow = true }
                await ask()
                blink()
                screen.release()
                screen.isSlow = false
                await turns()
                let after = await ask()
                XCTAssertEqual(after, .waiting, "\(name) \(isDuringRead)")
            }
        }
        // Without a question the consent is looked at before every read.
        begin()
        await ask()
        permissions.recording = false
        await pass(1)
        permissions.recording = true
        let after = await ask()
        XCTAssertEqual(after, .waiting)
        XCTAssertEqual(screen.reads.count, 1)
    }

    func testTheEndAndAnotherTaskTakeNothingAlong() async {
        for isDuringRead in [false, true] {
            begin()
            if isDuringRead { screen.isSlow = true }
            await ask()
            // The next task in the same app: its question gets nothing of the one before.
            let other = await ask(UUID())
            XCTAssertEqual(other, .waiting)
            screen.isSlow = false
            screen.release()
            await turns()
            begin()
            if isDuringRead { screen.isSlow = true }
            await ask()
            // A stop doesn't wait for the read.
            place.close()
            engine.taskPlace = nil
            let ended = await ask()
            XCTAssertEqual(ended, .none(.off))
            let reads = screen.reads.count
            screen.release()
            await pass(1)
            for _ in 0..<5 { await pass(1) }
            XCTAssertEqual(screen.reads.count, reads)
            XCTAssertTrue(sleepers.isEmpty)
        }
    }

    /// While macOS still lists the apps, nothing is taken yet. After a loss nothing is taken any more, and what was taken isn't encoded.
    func testNoShotBeginsAfterALoss() async {
        let losses: [(String, () -> Void)] = [
            ("a stop", { self.place.close(); self.engine.taskPlace = nil }),
            ("the Mac is locked, and nobody said so yet", { self.mac.presence = LiveSystemPresence(screenLocked: true, sessionOnConsole: true, displaysAsleep: false) }),
            ("the app's switch", { self.mac.settings.appsWithoutScreenshots.set(true, self.app.bundleID, name: "Notes") }),
            ("the switch on and off", { for on in [true, false] { self.mac.settings.appsWithoutScreenshots.set(on, self.app.bundleID, name: "Notes") } }),
            ("never", { self.mac.settings.screenshotPolicy = .never }),
            ("never and always again", { self.mac.settings.screenshotPolicy = .never; self.mac.settings.screenshotPolicy = .always }),
            ("screen recording, which nobody reports", { self.permissions.recording = false }),
            ("the front, which nobody reported yet", { self.front = self.foreign }),
            ("another task", { _ = self.frames.answer(UUID()) }),
        ]
        for step in [Screen.Step.filter, .shot] {
            for (name, lose) in [("nothing", {})] as [(String, () -> Void)] + losses {
                begin()
                mac.presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
                screen.holds = step
                await ask()
                XCTAssertEqual(screen.waiting, 1, name)
                XCTAssertEqual(screen.shots, step == .filter ? 0 : 1, name)
                lose()
                let before = screen.shots
                screen.holds = nil
                screen.release()
                await turns()
                let isLost = name != "nothing"
                XCTAssertEqual(screen.shots, isLost || step == .shot ? before : before + 1, "\(step) \(name)")
                XCTAssertEqual(screen.encoded, isLost ? 0 : 1, "\(step) \(name)")
                let answer = await ask()
                XCTAssertEqual(isFrame(answer), !isLost, "\(step) \(name)")
            }
        }
        mac.presence = LiveSystemPresence(screenLocked: false, sessionOnConsole: true, displaysAsleep: false)
    }

    /// The model's pictures of a task take the same way.
    func testNoShotForTheModelBeginsAfterALoss() async throws {
        for (name, lose) in [("nothing", {}), ("a stop", { self.place.close(); self.engine.taskPlace = nil }), ("screen recording", { self.permissions.recording = false }),
                             ("the front", { self.front = self.foreign })] as [(String, () -> Void)] {
            begin()
            screen.holds = .filter
            let look = Task { await engine.observe(includeScreenshot: true) }
            defer { look.cancel(); screen.holds = nil; screen.release() }
            try await eventually(within: .seconds(5)) { screen.waiting == 1 }
            guard screen.waiting == 1 else { return XCTFail("No pending filter: \(name)") }
            lose()
            screen.holds = nil
            screen.release()
            let seen = await look.value
            XCTAssertEqual(screen.shots, name == "nothing" ? 1 : 0, name)
            XCTAssertEqual(seen.screenshotJPEG != nil, name == "nothing", name)
        }
    }

    // MARK: What is in it

    /// The scenes of the contract (section 13, stage 3), each without a switch, with one for the other app and with one for the task's.
    func testOnlyTheTasksWindowsInEveryScene() async throws {
        let own = CGRect(x: 100, y: 100, width: 800, height: 500), notes = app.bundleID
        let scenes: [(String, [Screen.Window], CGRect, [CGPoint])] = [
            // The points: where the other app's window lies over the own one.
            ("a foreign window over it", [window(foreign, "com.example.bank", CGRect(x: 600, y: 300, width: 700, height: 600), blue), window(pid, notes, own, red)], own, [CGPoint(x: 700, y: 400)]),
            ("a second window", [window(pid, notes, own, red), window(foreign, "com.example.bank", CGRect(x: 950, y: 100, width: 100, height: 800), blue),
                                 window(pid, notes, CGRect(x: 1100, y: 500, width: 300, height: 400), green)], CGRect(x: 100, y: 100, width: 1300, height: 800), [CGPoint(x: 1000, y: 300)]),
            ("a dialog", [window(pid, notes, CGRect(x: 700, y: 400, width: 400, height: 300), green, layer: Int(CGWindowLevelForKey(.modalPanelWindow))), window(pid, notes, own, red)],
             CGRect(x: 100, y: 100, width: 1000, height: 600), []),
            ("the whole screen", [window(pid, notes, main.frame, red)], main.frame, []),
        ]
        for (name, windows, seen, covered) in scenes {
            for protected in [nil, "com.example.bank", notes] {
                begin()
                screen.windows = windows
                if let protected { mac.settings.appsWithoutScreenshots.set(true, protected, name: "x") }
                // Each also after a return from the background.
                for isBack in [false, true] {
                    if isBack {
                        front = foreign
                        let away = await ask()
                        XCTAssertEqual(away, .none(.notInFront), name)
                        front = pid
                        await pass(1)
                    }
                    await ask()
                    let answer = await ask()
                    guard protected != notes else {
                        XCTAssertEqual(answer, .none(.protectedApp), name)
                        XCTAssertEqual(screen.reads.count, 0, name)
                        continue
                    }
                    guard case .frame(let jpeg, _) = answer else { return XCTFail(name) }
                    let picture = try Picture(jpeg)
                    XCTAssertLessThanOrEqual(max(picture.width, picture.height), 960, name)
                    XCTAssertGreaterThanOrEqual(max(picture.width, picture.height), 950, name)
                    XCTAssertEqual(CGFloat(picture.width) / CGFloat(picture.height), seen.width / seen.height, accuracy: 0.02, name)
                    XCTAssertFalse(picture.has { $0.b > 100 && $0.r < 100 && $0.g < 100 }, "\(name): a foreign window")
                    XCTAssertEqual(picture.has { $0.g > 150 && $0.r < 100 }, windows.contains { $0.color == green }, name)
                    for point in covered {
                        let pixel = picture[(point.x - seen.minX) / seen.width, (point.y - seen.minY) / seen.height]
                        // The own window under it, or nothing, which is white.
                        XCTAssertLessThan(Int(pixel.b) - Int(pixel.r), 60, "\(name) \(point)")
                    }
                    XCTAssertTrue(screen.reads.allSatisfy { $0.key.scope == .only([.init(processID: pid, bundleID: notes)]) }, name)
                }
            }
        }
    }

    /// The same task leaves the whole screen: the next picture is of the window, not of the place it had.
    func testFromTheWholeScreenToAWindow() async throws {
        let small = CGRect(x: 300, y: 200, width: 500, height: 400), notes = app.bundleID
        for protected in [nil, "com.example.bank", notes] {
            begin()
            if let protected { mac.settings.appsWithoutScreenshots.set(true, protected, name: "x") }
            screen.windows = [window(pid, notes, main.frame, red)]
            for frame in [main.frame, small, main.frame] {
                if frame == small { // What was behind it comes into sight, and over it.
                    screen.windows = [window(foreign, "com.example.bank", CGRect(x: 600, y: 100, width: 900, height: 800), blue), window(pid, notes, small, green)]
                } else { screen.windows = [window(pid, notes, main.frame, red)] }
                await ask()
                await pass(1)
                let answer = await ask()
                guard protected != notes else {
                    XCTAssertEqual(answer, .none(.protectedApp))
                    XCTAssertEqual(screen.reads.count, 0)
                    continue
                }
                guard case .frame(let jpeg, let age) = answer else { return XCTFail("\(frame)") }
                XCTAssertEqual(age, 0)
                let picture = try Picture(jpeg), isSmall = frame == small
                XCTAssertEqual(CGFloat(picture.width) / CGFloat(picture.height), frame.width / frame.height, accuracy: 0.02)
                XCTAssertLessThanOrEqual(max(picture.width, picture.height), 960)
                XCTAssertFalse(picture.has { $0.b > 100 && $0.r < 100 && $0.g < 100 }, "a foreign window")
                XCTAssertEqual(picture.has { $0.g > 150 && $0.r < 100 }, isSmall)
                XCTAssertEqual(picture.has { $0.r > 150 && $0.g < 100 }, !isSmall)
                // To its edges only the window.
                for (x, y) in [(0.02, 0.02), (0.98, 0.02), (0.02, 0.98), (0.98, 0.98)] as [(CGFloat, CGFloat)] {
                    let pixel = picture[x, y]
                    XCTAssertGreaterThan(isSmall ? pixel.g : pixel.r, 150, "\(frame) \(x) \(y)")
                }
                XCTAssertTrue(screen.reads.allSatisfy { $0.key.scope == .only([.init(processID: pid, bundleID: notes)]) })
            }
        }
    }

    private struct Picture {
        let width: Int, height: Int
        private let bytes: [UInt8]

        init(_ jpeg: Data) throws {
            let image = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            width = image.width
            height = image.height
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            self.bytes = bytes
        }

        typealias Pixel = (r: UInt8, g: UInt8, b: UInt8)
        private func pixel(_ n: Int) -> Pixel { (bytes[n * 4], bytes[n * 4 + 1], bytes[n * 4 + 2]) }
        /// Shares of the width and the height, from the top left corner.
        subscript(x: CGFloat, y: CGFloat) -> Pixel { pixel(min(height - 1, Int(y * CGFloat(height))) * width + min(width - 1, Int(x * CGFloat(width)))) }
        func has(_ test: (Pixel) -> Bool) -> Bool { (0..<width * height).contains { test(pixel($0)) } }
    }

    func testThePartOfTheScreen() throws {
        let left = TaskFrames.Screen(id: 9, frame: CGRect(x: -1200, y: -300, width: 1200, height: 1920), pixelsPerPoint: 1)
        func shot(_ windows: [ScreenWindow]) -> TaskFrames.Shot? { TaskFrames.shot(of: pid, windows: windows, screens: [main, left]) }
        func own(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, layer: Int = 0, alpha: Double = 1, pid: pid_t = 42) -> ScreenWindow {
            ScreenWindow(pid: pid, layer: layer, frame: CGRect(x: x, y: y, width: width, height: height), alpha: alpha)
        }
        /// In points of the screen, whole pixels aside.
        func check(_ windows: [ScreenWindow], on id: CGDirectDisplayID, _ expected: CGRect, _ line: UInt = #line) throws {
            let shot = try XCTUnwrap(shot(windows), line: line), screen = id == 8 ? main : left
            XCTAssertEqual(shot.displayID, id, line: line)
            XCTAssertEqual(shot.canvas.displayFrame, screen.frame, line: line)
            XCTAssertEqual(shot.crop, shot.crop.integral, line: line)
            XCTAssertNotNil(PerceptionJPEGEncoder.ciRegion(crop: shot.crop, in: shot.canvas.size), line: line)
            XCTAssertLessThanOrEqual(max(shot.crop.width, shot.crop.height), 960, line: line)
            XCTAssertLessThanOrEqual(shot.canvas.scale, screen.pixelsPerPoint, line: line)
            let part = shot.canvas.toScreen(shot.crop), slack = 1.5 / shot.canvas.scale
            for (one, other) in [(part.minX, expected.minX), (part.minY, expected.minY), (part.maxX, expected.maxX), (part.maxY, expected.maxY)] {
                XCTAssertEqual(one, other, accuracy: slack, line: line)
            }
        }
        try check([own(100, 100, 800, 500)], on: 8, CGRect(x: 100, y: 100, width: 800, height: 500))
        // Another monitor, to the left and higher, of another size of pixels. Upright.
        try check([own(-1100, -200, 900, 1500)], on: 9, CGRect(x: -1100, y: -200, width: 900, height: 1500))
        // The active window decides, also below a palette. What is on the other monitor stays out, and so does what hangs over.
        try check([own(20, 20, 200, 300, layer: 3), own(-900, 0, 600, 400), own(300, 300, 500, 500)], on: 9, CGRect(x: -900, y: 0, width: 600, height: 400))
        try check([own(-100, 100, 900, 500)], on: 8, CGRect(x: 0, y: 100, width: 800, height: 500))
        // Menus of the app belong to it. Its sign in the menu bar, what nobody sees and other apps don't.
        try check([own(700, 60, 300, 400, layer: Int(CGWindowLevelForKey(.popUpMenuWindow))), own(1500, 0, 40, 24, layer: Int(CGWindowLevelForKey(.statusWindow))),
                   own(0, 0, 1600, 1000, alpha: 0), own(0, 0, 1600, 1000, pid: 51), own(100, 100, 800, 500)], on: 8, CGRect(x: 100, y: 60, width: 900, height: 540))
        // A small window at the screen's own size, no larger.
        let small = try XCTUnwrap(shot([own(10, 10, 200, 100)]))
        XCTAssertEqual(small.canvas.scale, 2)
        XCTAssertEqual(small.crop.size, CGSize(width: 400, height: 200))
        for none in [[], [own(0, 0, 500, 500, pid: 51)], [own(5000, 5000, 100, 100)]] { XCTAssertNil(shot(none)) }
        XCTAssertNil(TaskFrames.shot(of: pid, windows: [own(0, 0, 500, 500)], screens: []))
    }

    /// Whatever the screen and its pixels: never one more than 960, never cut, never larger than on the screen.
    func testNeverMoreThan960Pixels() throws {
        func check(_ window: CGRect, _ screen: TaskFrames.Screen, _ line: UInt = #line) {
            guard let shot = TaskFrames.shot(of: pid, windows: [ScreenWindow(pid: pid, layer: 0, frame: window)], screens: [screen]) else { return XCTFail("\(window) \(screen)", line: line) }
            let what = "\(window) \(screen) \(shot)", part = window.intersection(screen.frame), seen = shot.canvas.toScreen(shot.crop)
            guard max(shot.crop.width, shot.crop.height) <= 960, shot.crop == shot.crop.integral, PerceptionJPEGEncoder.ciRegion(crop: shot.crop, in: shot.canvas.size) != nil,
                  shot.canvas.scale <= screen.pixelsPerPoint,
                  // The height of the canvas is rounded: half a pixel of it at the lower edge of the screen.
                  seen.insetBy(dx: -0.01, dy: -0.51 / shot.canvas.scale).contains(part) else { return XCTFail(what, line: line) }
        }
        // 961 before.
        check(CGRect(x: 0, y: 7, width: 1440, height: 3410), TaskFrames.Screen(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 3440), pixelsPerPoint: 1))
        for (width, height) in [(1440, 3440), (3440, 1440), (1512, 982), (1728, 1117), (1080, 1920), (2560, 1440), (5120, 1440), (1147, 745)] as [(CGFloat, CGFloat)] {
            for pixels in [1, 1.25, 1.5, 1.7777, 2] as [CGFloat] {
                for origin in [CGPoint.zero, CGPoint(x: -width, y: -333)] {
                    let screen = TaskFrames.Screen(id: 1, frame: CGRect(origin: origin, size: CGSize(width: width, height: height)), pixelsPerPoint: pixels)
                    for share in stride(from: 0.05, through: 1, by: 0.0317) as StrideThrough<CGFloat> {
                        for offset in [0, 1, 7, 13.5] as [CGFloat] {
                            check(CGRect(x: origin.x + offset, y: origin.y + offset, width: width * share, height: height * (share > 0.5 ? 0.99 : 1.4 * share)), screen)
                        }
                    }
                }
            }
        }
    }

    func testAPictureFitsOrThereIsNone() throws {
        func image(_ width: Int, _ height: Int, _ fill: (Int) -> UInt8) -> CGImage {
            var bytes = (0..<width * height * 4).map(fill)
            return bytes.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
            }
        }
        let encoder = TaskFrameEncoder()
        var random = SystemRandomNumberGenerator()
        XCTAssertNil(encoder.jpeg(from: image(960, 960) { _ in UInt8.random(in: 0...255, using: &random) }), "too large even at its worst")
        let page = image(960, 600) { ($0 / 40) % 7 == 0 && ($0 / 3840) % 18 < 9 ? 20 : 250 } // Something like lines of text.
        let best = try XCTUnwrap(encoder.jpeg(from: page)), whole = try Picture(best)
        XCTAssertLessThanOrEqual(best.count, TaskFrameEncoder.limit)
        XCTAssertEqual([whole.width, whole.height], [960, 600])
        // Weaker, but there.
        let busy = image(700, 500) { _ in UInt8.random(in: 0...70, using: &random) }
        XCTAssertGreaterThan(try XCTUnwrap(encoder.jpeg(from: busy, quality: 0.6)).count, TaskFrameEncoder.limit)
        XCTAssertLessThanOrEqual(try XCTUnwrap(encoder.jpeg(from: busy)).count, TaskFrameEncoder.limit)
        XCTAssertEqual(PerceptionJPEGEncoder().jpeg(from: page), PerceptionJPEGEncoder().jpeg(from: page, quality: PerceptionJPEGEncoder.defaultQuality), "the model's as before")
    }
}
