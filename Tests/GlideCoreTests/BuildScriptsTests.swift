import Dispatch
import Foundation
import XCTest

final class BuildScriptsTests: XCTestCase {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var swiftVersionLibURL: URL {
        repoRoot.appendingPathComponent("scripts/lib/swift_version.sh")
    }

    private static var signingLibURL: URL {
        repoRoot.appendingPathComponent("scripts/lib/signing.sh")
    }

    private static var archLibURL: URL {
        repoRoot.appendingPathComponent("scripts/lib/arch.sh")
    }

    private static var releaseLibURL: URL {
        repoRoot.appendingPathComponent("scripts/lib/release.sh")
    }

    private static var entitlementsURL: URL {
        repoRoot.appendingPathComponent("scripts/Hyperglide.entitlements")
    }

    private static var buildScriptURL: URL {
        repoRoot.appendingPathComponent("scripts/build_app.sh")
    }

    private static var releaseScriptURL: URL {
        repoRoot.appendingPathComponent("scripts/release_dmg.sh")
    }

    private struct ProcessResult {
        let status: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
    }

    private func runBash(
        _ scriptBody: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeoutSeconds: TimeInterval = 20
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = arguments.isEmpty ? ["-c", scriptBody] : arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        try process.run()

        let timedOut = exitSemaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut
        if timedOut {
            process.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 2)
        }
        _ = group.wait(timeout: .now() + 2)

        return ProcessResult(
            status: timedOut ? -1 : process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: errData, as: UTF8.self),
            timedOut: timedOut
        )
    }

    func testSwiftVersionParsingAndComparison() throws {
        let lib = Self.swiftVersionLibURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib), "Missing \(lib)")

        func runLib(_ command: String) throws -> ProcessResult {
            let result = try runBash("set -euo pipefail; source \"\(lib)\" && \(command)")
            XCTAssertFalse(result.timedOut, "Command timed out: \(command)")
            return result
        }

        // Sourcing the library alone must not execute anything or fail.
        let sourceOnly = try runBash("set -euo pipefail; source \"\(lib)\"")
        XCTAssertFalse(sourceOnly.timedOut)
        XCTAssertEqual(sourceOnly.status, 0)
        XCTAssertEqual(sourceOnly.stdout, "")

        let parsed642 = try runLib(
            #"parse_swift_version "swift-driver version: 1.168.6 Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9 clang-2100.4.1.1)""#
        )
        XCTAssertEqual(parsed642.status, 0)
        XCTAssertEqual(parsed642.stdout, "6.4.2")

        let parsed619 = try runLib(
            #"parse_swift_version "Apple Swift version 6.1.9 (swiftlang-6.1.9.1)""#
        )
        XCTAssertEqual(parsed619.status, 0)
        XCTAssertEqual(parsed619.stdout, "6.1.9")

        let parsed62 = try runLib(
            #"parse_swift_version "Swift version 6.2 (swift-6.2-RELEASE)""#
        )
        XCTAssertEqual(parsed62.status, 0)
        XCTAssertEqual(parsed62.stdout, "6.2")

        for rejected in ["5.10.1", "6.0", "6.1", "6.1.9"] {
            let result = try runLib(#"swift_version_at_least "\#(rejected)" "6.2""#)
            XCTAssertNotEqual(result.status, 0, "Expected \(rejected) to be rejected below 6.2")
        }

        for accepted in ["6.2", "6.2.0", "6.2.1", "6.4.2", "7.0"] {
            let result = try runLib(#"swift_version_at_least "\#(accepted)" "6.2""#)
            XCTAssertEqual(result.status, 0, "Expected \(accepted) to be accepted for >= 6.2")
        }
    }

    func testRequireSwiftVersionFailsWithClearMessageBelow62() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-swift-stub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubSwift = tempDir.appendingPathComponent("swift")
        let stubContent = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "Apple Swift version 6.1.9 (swiftlang-6.1.9.1)"
          exit 0
        fi
        exit 1
        """
        try stubContent.write(to: stubSwift, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubSwift.path)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(tempDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"

        let result = try runBash(
            "",
            arguments: [Self.buildScriptURL.path],
            environment: env,
            timeoutSeconds: 20
        )

        XCTAssertFalse(result.timedOut, "build_app.sh timed out instead of failing before build")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stderr.contains("6.2"), result.stderr)
        XCTAssertTrue(result.stderr.contains("Package@swift-6.2.swift"), result.stderr)
        XCTAssertTrue(result.stderr.contains("GPL-3.0") || result.stderr.contains("FluidAudio"), result.stderr)
        XCTAssertTrue(result.stderr.contains("Xcode 26") || result.stderr.contains("xcode-select"), result.stderr)
    }

    func testSigningHelpersAndMinimalEntitlements() throws {
        let lib = Self.signingLibURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib), "Missing \(lib)")

        func runSigning(_ command: String) throws -> ProcessResult {
            let result = try runBash("set -euo pipefail; source \"\(lib)\" && \(command)")
            XCTAssertFalse(result.timedOut, "Command timed out: \(command)")
            return result
        }

        // Sourcing signing.sh alone must not execute anything.
        let sourceOnly = try runBash("set -euo pipefail; source \"\(lib)\"")
        XCTAssertFalse(sourceOnly.timedOut)
        XCTAssertEqual(sourceOnly.status, 0)
        XCTAssertEqual(sourceOnly.stdout, "")

        let devID = try runSigning(#"is_developer_id_identity "Developer ID Application: Example Corp (TEAM123)""#)
        XCTAssertEqual(devID.status, 0)

        let appleDev = try runSigning(#"is_developer_id_identity "Apple Development: Example Person (TEAM123)""#)
        XCTAssertNotEqual(appleDev.status, 0)

        let adHoc = try runSigning(#"is_developer_id_identity "ad hoc""#)
        XCTAssertNotEqual(adHoc.status, 0)

        let redactedDevID = try runSigning(#"redact_identity_label "HASH" "Developer ID Application: Secret Name (TEAM123)""#)
        XCTAssertEqual(redactedDevID.status, 0)
        XCTAssertEqual(redactedDevID.stdout, "Developer ID Application")
        XCTAssertFalse(redactedDevID.stdout.contains("Secret Name"))

        let redactedAppleDev = try runSigning(#"redact_identity_label "HASH" "Apple Development: Secret Name (TEAM123)""#)
        XCTAssertEqual(redactedAppleDev.status, 0)
        XCTAssertEqual(redactedAppleDev.stdout, "Apple Development")
        XCTAssertFalse(redactedAppleDev.stdout.contains("Secret Name"))

        let redactedAdHoc = try runSigning(#"redact_identity_label "-" "ad hoc""#)
        XCTAssertEqual(redactedAdHoc.status, 0)
        XCTAssertEqual(redactedAdHoc.stdout, "ad hoc")

        let redactedCustom = try runSigning(#"redact_identity_label "Secret Name" "Secret Name""#)
        XCTAssertEqual(redactedCustom.status, 0)
        XCTAssertEqual(redactedCustom.stdout, "configured signing identity")
        XCTAssertFalse(redactedCustom.stdout.contains("Secret Name"))

        let entitlementsData = try Data(contentsOf: Self.entitlementsURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: entitlementsData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist.keys.sorted(), ["com.apple.security.automation.apple-events", "com.apple.security.device.audio-input"])
        XCTAssertEqual(plist["com.apple.security.automation.apple-events"] as? Bool, true)
        XCTAssertEqual(plist["com.apple.security.device.audio-input"] as? Bool, true)
    }

    func testAppleSiliconRequirementAndArm64BuildFlags() throws {
        let lib = Self.archLibURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib), "Missing \(lib)")

        let sourceOnly = try runBash("set -euo pipefail; source \"\(lib)\"")
        XCTAssertFalse(sourceOnly.timedOut)
        XCTAssertEqual(sourceOnly.status, 0)
        XCTAssertEqual(sourceOnly.stdout, "")

        let armResult = try runBash("set -euo pipefail; source \"\(lib)\" && require_apple_silicon \"arm64\"")
        XCTAssertEqual(armResult.status, 0)

        let intelResult = try runBash("set -euo pipefail; source \"\(lib)\" && require_apple_silicon \"x86_64\"")
        XCTAssertNotEqual(intelResult.status, 0)
        XCTAssertTrue(intelResult.stderr.contains("Apple Silicon") || intelResult.stderr.contains("arm64"), intelResult.stderr)
        XCTAssertTrue(intelResult.stderr.contains("Neural Engine"), intelResult.stderr)

        // Verify scripts/build_app.sh stops before running swift build when uname -m reports x86_64.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-intel-stub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubUname = tempDir.appendingPathComponent("uname")
        try """
        #!/bin/sh
        if [ "$1" = "-m" ]; then
          echo "x86_64"
          exit 0
        fi
        /usr/bin/uname "$@"
        """.write(to: stubUname, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubUname.path)

        let stubSwift = tempDir.appendingPathComponent("swift")
        try "#!/bin/sh\nexit 1\n".write(to: stubSwift, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubSwift.path)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(tempDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"

        let buildResult = try runBash(
            "",
            arguments: [Self.buildScriptURL.path],
            environment: env,
            timeoutSeconds: 20
        )
        XCTAssertFalse(buildResult.timedOut)
        XCTAssertNotEqual(buildResult.status, 0)
        XCTAssertTrue(buildResult.stderr.contains("Apple Silicon"), buildResult.stderr)
        XCTAssertTrue(buildResult.stderr.contains("arm64"), buildResult.stderr)

        let buildScript = try String(contentsOf: Self.buildScriptURL, encoding: .utf8)
        XCTAssertTrue(buildScript.contains("--arch arm64"), "build_app.sh must pass --arch arm64 explicitly")
        XCTAssertTrue(buildScript.contains("lipo -archs"), "build_app.sh should verify arm64 via lipo -archs")
    }

    func testReleaseLibraryHelpersAndRedaction() throws {
        let lib = Self.releaseLibURL.path
        let signingLib = Self.signingLibURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: lib), "Missing \(lib)")

        func runReleaseLib(_ command: String, env: [String: String]? = nil) throws -> ProcessResult {
            let result = try runBash(
                "set -euo pipefail; source \"\(signingLib)\"; source \"\(lib)\" && \(command)",
                environment: env
            )
            XCTAssertFalse(result.timedOut, "Command timed out: \(command)")
            return result
        }

        // Sourcing release.sh alone must not execute anything.
        let sourceOnly = try runBash("set -euo pipefail; source \"\(signingLib)\"; source \"\(lib)\"")
        XCTAssertFalse(sourceOnly.timedOut)
        XCTAssertEqual(sourceOnly.status, 0)
        XCTAssertEqual(sourceOnly.stdout, "")

        let dmgName = try runReleaseLib(#"dmg_filename "0.4.1""#)
        XCTAssertEqual(dmgName.status, 0)
        XCTAssertEqual(dmgName.stdout, "Hyperglide-0.4.1-arm64.dmg")

        let spacedName = try runReleaseLib(#"dmg_filename "0.4.1 beta 1""#)
        XCTAssertEqual(spacedName.status, 0)
        XCTAssertEqual(spacedName.stdout, "Hyperglide-0.4.1-beta-1-arm64.dmg")

        let extracted = try runReleaseLib(
            #"extract_developer_id_identity $'Executable=/tmp/Hyperglide.app/Contents/MacOS/Glide\nAuthority=Developer ID Application: Example Corp (TEAM123)\nAuthority=Developer ID Certification Authority'"#
        )
        XCTAssertEqual(extracted.status, 0)
        XCTAssertEqual(extracted.stdout, "Developer ID Application: Example Corp (TEAM123)")

        let missingDevID = try runReleaseLib(
            #"extract_developer_id_identity $'Authority=Apple Development: Example Person (TEAM123)'"#
        )
        XCTAssertNotEqual(missingDevID.status, 0)

        let gatePass = try runReleaseLib(
            #"check_gatekeeper_output $'/tmp/Hyperglide.app: accepted\nsource=Notarized Developer ID\norigin=Developer ID Application: Example Corp (TEAM123)'"#
        )
        XCTAssertEqual(gatePass.status, 0)

        let gateFail = try runReleaseLib(
            #"check_gatekeeper_output $'/tmp/Hyperglide.app: rejected\nsource=Unnotarized Developer ID'"#
        )
        XCTAssertNotEqual(gateFail.status, 0)

        let redactedGate = try runReleaseLib(
            #"redact_spctl_output $'/tmp/Hyperglide.app: accepted\nsource=Notarized Developer ID\norigin=Developer ID Application: Secret Holder (TEAM999)'"#
        )
        XCTAssertEqual(redactedGate.status, 0)
        XCTAssertTrue(redactedGate.stdout.contains("source=Notarized Developer ID"))
        XCTAssertTrue(redactedGate.stdout.contains("origin=Developer ID Application"))
        XCTAssertFalse(redactedGate.stdout.contains("Secret Holder"))
        XCTAssertFalse(redactedGate.stdout.contains("TEAM999"))

        // validate_notary_profile against stub xcrun (never touches real notarytool or network).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-notary-stub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubXcrun = tempDir.appendingPathComponent("xcrun")
        try """
        #!/bin/sh
        if [ "$1" = "notarytool" ] && [ "$2" = "history" ] && [ "$3" = "--keychain-profile" ]; then
          if [ "$4" = "valid-stub" ]; then
            exit 0
          fi
          echo "Error: No Keychain password item found for profile: $4" >&2
          exit 69
        fi
        exit 1
        """.write(to: stubXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubXcrun.path)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(tempDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"

        let validProfile = try runReleaseLib(#"validate_notary_profile "valid-stub""#, env: env)
        XCTAssertEqual(validProfile.status, 0)

        let invalidProfile = try runReleaseLib(#"validate_notary_profile "nie-ma""#, env: env)
        XCTAssertNotEqual(invalidProfile.status, 0)
        XCTAssertTrue(invalidProfile.stderr.contains("nie-ma"), invalidProfile.stderr)
    }

    /// Runs build_app.sh with stand-ins for the tools and returns the calls to strip and codesign, in order.
    private func bundleBuild(strip: String) throws -> (result: ProcessResult, contents: URL, calls: [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glide bundle \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func stub(_ name: String, _ body: String) throws {
            let url = root.appendingPathComponent(name)
            try ("#!/bin/bash\nset -eu\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try stub("swift", #"""
        case "$*" in
          --version) echo "Apple Swift version 6.4.2" ;;
          *--show-bin-path) echo "$BUILD_DIR" ;;
          *--product*) printf '%s' "${!#}" > "$BUILD_DIR/${!#}"; chmod +x "$BUILD_DIR/${!#}" ;;
          *) exit 1 ;;
        esac
        """#)
        try stub("lipo", "echo arm64")
        try stub("security", "exit 1")
        try stub("codesign", #"echo "$*" >> "$BUILD_DIR/calls""#)
        try stub("strip", strip)
        let icon = root.appendingPathComponent("AppIcon.icns")
        try Data().write(to: icon)
        let result = try runBash("", arguments: [Self.buildScriptURL.path], environment: [
            "PATH": "\(root.path):/usr/bin:/bin", "HOME": root.path, "BUILD_DIR": root.path, "ICON_CACHE": icon.path,
            "CODESIGN_IDENTITY": "Developer ID Application: Example",
        ])
        let calls = try String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)
        return (result, root.appendingPathComponent("Hyperglide.app/Contents"), calls.split(separator: "\n").map(String.init))
    }

    private static let stripStub = #"""
    [ "$1" = -S ]; shift
    for file in "$@"; do [ -x "$file" ]; echo "strip $file" >> "$BUILD_DIR/calls"; done
    """#

    func testBundleBuildStripsBothExecutablesBeforeSigning() throws {
        let (result, contents, calls) = try bundleBuild(strip: Self.stripStub)
        guard result.status == 0 else { return XCTFail(result.stderr) }
        XCTAssertEqual(Array(calls.prefix(2)), ["strip \(contents.path)/MacOS/Glide", "strip \(contents.path)/Helpers/hyperglide-mcp"])
        XCTAssertEqual(calls.filter { $0.hasPrefix("strip ") }.count, 2)
        XCTAssertTrue(calls.contains { $0.contains("--sign ") })

        let failed = try bundleBuild(strip: #"echo "strip failed" >> "$BUILD_DIR/calls"; exit 1"#)
        XCTAssertNotEqual(failed.result.status, 0)
        XCTAssertEqual(failed.calls, ["strip failed"], "nothing gets signed after strip fails")
    }

    func testBundleBuildSignsTheHelperBeforeTheAppWithoutSharingEntitlements() throws {
        let (result, contents, allCalls) = try bundleBuild(strip: Self.stripStub)
        guard result.status == 0 else { return XCTFail(result.stderr) }
        let helper = contents.appendingPathComponent("Helpers/hyperglide-mcp")
        XCTAssertEqual(try String(contentsOf: helper, encoding: .utf8), "hyperglide-mcp")
        let calls = allCalls.filter { $0.contains("--sign ") }
        XCTAssertEqual(calls.count, 2)
        let first = try XCTUnwrap(calls.first)
        XCTAssertTrue(first.hasSuffix("/Contents/Helpers/hyperglide-mcp"))
        XCTAssertTrue(first.contains("--identifier app.hyperglide.mac.mcp"))
        XCTAssertTrue(first.contains("--options runtime") && first.contains("--timestamp"))
        XCTAssertFalse(first.contains("--entitlements"))
        XCTAssertTrue(try XCTUnwrap(calls.last).contains("--entitlements"))
        XCTAssertFalse(calls.contains { $0.contains("--deep") })
    }

    func testVerifyReleaseAppSignatureRequiresAppleEventsEntitlement() throws {
        let lib = Self.releaseLibURL.path
        let signingLib = Self.signingLibURL.path
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-codesign-stub-\(UUID().uuidString)", isDirectory: true)
        let appDir = tempDir.appendingPathComponent("Hyperglide.app", isDirectory: true)
        let macOSDir = appDir.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let executable = macOSDir.appendingPathComponent("Glide")
        try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let infoPlist = appDir.appendingPathComponent("Contents/Info.plist")
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleIdentifier</key>
            <string>app.hyperglide.mac</string>
        </dict>
        </plist>
        """.write(to: infoPlist, atomically: true, encoding: .utf8)

        let stubLipo = tempDir.appendingPathComponent("lipo")
        try "#!/bin/sh\necho arm64\n".write(to: stubLipo, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubLipo.path)

        let stubCodesign = tempDir.appendingPathComponent("codesign")
        try """
        #!/bin/sh
        if [ "$1" = "-dvv" ]; then
          case "$2" in
            */hyperglide-mcp) echo "Identifier=$STUB_HELPER_ID"; echo "TeamIdentifier=$STUB_HELPER_TEAM" ;;
            *) echo "TeamIdentifier=TEAM123" ;;
          esac
          cat <<'EOF'
        Authority=Developer ID Application: Example Corp (TEAM123)
        flags=0x10000(runtime)
        Timestamp=Dec 24, 2026 at 12:00:00
        EOF
          exit 0
        fi
        if [ "$1" = "--verify" ]; then
          exit 0
        fi
        if [ "$1" = "-d" ] && [ "$2" = "--entitlements" ]; then
          case "$4" in
            */hyperglide-mcp) echo "$STUB_HELPER_ENTITLEMENTS" ;;
            *) echo "$STUB_ENTITLEMENTS" ;;
          esac
          exit 0
        fi
        exit 1
        """.write(to: stubCodesign, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubCodesign.path)

        func verify(entitlements: String, helperID: String = "app.hyperglide.mac.mcp",
                    helperTeam: String = "TEAM123", helperEntitlements: String = "") throws -> ProcessResult {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(tempDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
            env["STUB_ENTITLEMENTS"] = entitlements
            env["STUB_HELPER_ID"] = helperID
            env["STUB_HELPER_TEAM"] = helperTeam
            env["STUB_HELPER_ENTITLEMENTS"] = helperEntitlements
            let result = try runBash(
                "set -euo pipefail; source \"\(signingLib)\"; source \"\(lib)\" && verify_release_app_signature \"\(appDir.path)\"",
                environment: env
            )
            XCTAssertFalse(result.timedOut)
            return result
        }

        let both = "<key>com.apple.security.device.audio-input</key><true/><key>com.apple.security.automation.apple-events</key><true/>"
        XCTAssertNotEqual(try verify(entitlements: both).status, 0, "missing helper")
        let helper = appDir.appendingPathComponent("Contents/Helpers/hyperglide-mcp")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: executable, to: helper)
        XCTAssertNotEqual(try verify(entitlements: both, helperID: "app.hyperglide.mac").status, 0)
        XCTAssertNotEqual(try verify(entitlements: both, helperTeam: "OTHER").status, 0)
        XCTAssertNotEqual(try verify(entitlements: both, helperEntitlements: both).status, 0)
        let complete = try verify(entitlements: both)
        XCTAssertEqual(complete.status, 0, complete.stderr)

        let missingAppleEvents = try verify(
            entitlements: "<key>com.apple.security.device.audio-input</key><true/>"
        )
        XCTAssertNotEqual(missingAppleEvents.status, 0)
        XCTAssertTrue(missingAppleEvents.stderr.contains("apple-events"), missingAppleEvents.stderr)
    }

    func testReleaseDmgScriptPreBuildGatesAndContract() throws {
        let releasePath = Self.releaseScriptURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: releasePath), "Missing \(releasePath)")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: releasePath), "release_dmg.sh must be executable")

        let helpResult = try runBash("", arguments: [releasePath, "--help"])
        XCTAssertFalse(helpResult.timedOut)
        XCTAssertEqual(helpResult.status, 0)
        XCTAssertTrue(helpResult.stdout.contains("--notarize"), helpResult.stdout)

        let badFlagResult = try runBash("", arguments: [releasePath, "--upload"])
        XCTAssertFalse(badFlagResult.timedOut)
        XCTAssertNotEqual(badFlagResult.status, 0)
        XCTAssertTrue(badFlagResult.stderr.contains("unknown option") || badFlagResult.stderr.contains("--upload"), badFlagResult.stderr)

        // With --notarize and a missing keychain profile, release_dmg.sh must fail BEFORE invoking swift build.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glide-release-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubXcrun = tempDir.appendingPathComponent("xcrun")
        try """
        #!/bin/sh
        if [ "$1" = "notarytool" ] && [ "$2" = "history" ]; then
          echo "Error: No Keychain password item found for profile: $4" >&2
          exit 69
        fi
        exit 1
        """.write(to: stubXcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubXcrun.path)

        let stubSwift = tempDir.appendingPathComponent("swift")
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "Apple Swift version 6.4.2 (swiftlang-6.4.2.1.9)"
          exit 0
        fi
        echo "ERROR: swift build must not be reached when notary profile validation fails" >&2
        exit 99
        """.write(to: stubSwift, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubSwift.path)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(tempDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
        env["NOTARY_PROFILE"] = "nie-ma"
        env["RELEASE_DIR"] = tempDir.appendingPathComponent("out").path

        let failProfileResult = try runBash("", arguments: [releasePath, "--notarize"], environment: env)
        XCTAssertFalse(failProfileResult.timedOut)
        XCTAssertNotEqual(failProfileResult.status, 0)
        XCTAssertNotEqual(failProfileResult.status, 99, "swift build was reached despite invalid notary profile")
        XCTAssertTrue(failProfileResult.stderr.contains("nie-ma"), failProfileResult.stderr)

        // Verify release_dmg.sh reuses shared libs and excludes okienko upload URLs / gh release.
        let releaseScript = try String(contentsOf: Self.releaseScriptURL, encoding: .utf8)
        XCTAssertTrue(releaseScript.contains("lib/arch.sh"))
        XCTAssertTrue(releaseScript.contains("lib/swift_version.sh"))
        XCTAssertTrue(releaseScript.contains("lib/signing.sh"))
        XCTAssertTrue(releaseScript.contains("lib/release.sh"))
        XCTAssertTrue(releaseScript.contains("build_app.sh"))
        XCTAssertTrue(releaseScript.contains("LICENSE"))
        XCTAssertTrue(releaseScript.contains("THIRD_PARTY_NOTICES.md"))
        XCTAssertTrue(releaseScript.contains("/Applications"))
        XCTAssertTrue(releaseScript.contains("shasum -a 256"))
        XCTAssertFalse(releaseScript.contains("dl.zeroklikania.pl"))
        XCTAssertFalse(releaseScript.contains("gh release"))

        let buildScript = try String(contentsOf: Self.buildScriptURL, encoding: .utf8)
        XCTAssertTrue(buildScript.contains("for lang in en pl"))
        XCTAssertTrue(buildScript.contains("InfoPlist.strings"))
        XCTAssertTrue(buildScript.contains("Localizable.strings"))
        XCTAssertTrue(buildScript.contains("<key>CFBundleLocalizations</key>"))
    }
}
