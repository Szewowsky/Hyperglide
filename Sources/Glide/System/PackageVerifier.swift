import CryptoKit
import Foundation
import GlideCore
import Security

/// Checks a downloaded disk image without trusting anything that came with it. The order matters: size and SHA-256
/// before macOS mounts the file, the signature before anything in the app is believed.
///
/// Everything here blocks (hashing, `hdiutil`); call it off the main thread.
enum PackageVerifier {
    /// Runs `body` with the checked app while its image is still mounted, so what gets copied is what was checked.
    /// The image is always unmounted.
    static func withVerifiedApp<T>(in package: URL, manifest: UpdateManifest, expectation: PackageExpectation,
                                   mounts: URL, body: (URL) throws -> T) throws -> T {
        let size = try FileManager.default.attributesOfItem(atPath: package.path)[.size] as? Int64 ?? -1
        guard size == manifest.size else { throw PackageRejection.size(size) }
        guard try sha256(of: package) == manifest.sha256 else { throw PackageRejection.checksum }
        let image = try DiskImage.attach(package, under: mounts)
        defer { image.detach() }
        let app = try image.singleApp()
        try check(app, expectation)
        return try body(app)
    }

    /// Signature, publisher, identity, version, architecture and notarization of one app bundle.
    static func check(_ app: URL, _ expectation: PackageExpectation) throws {
        let code = try staticCode(app)
        // Seal of the whole bundle first: only then does its Info.plist mean anything.
        let whole = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
                               | kSecCSRestrictSymlinks)
        var status = SecStaticCodeCheckValidity(code, whole, nil)
        guard status == errSecSuccess else { throw PackageRejection.signature(message(status)) }
        try expectation.check(facts(code, app: app))
        status = satisfies(code, expectation.signer.requirement)
        guard status == errSecSuccess else { throw PackageRejection.signature(message(status)) }
        // Known from the stapled ticket, or from Apple by the code's hash. A Developer ID signature alone doesn't pass.
        if expectation.signer.mustBeNotarized, satisfies(code, "notarized") != errSecSuccess {
            throw PackageRejection.notarization
        }
    }

    /// The requirement for every architecture in the file. Resources were covered by the check of the whole bundle.
    private static func satisfies(_ code: SecStaticCode, _ text: String) -> OSStatus {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else { return status == errSecSuccess ? errSecCSReqInvalid : status }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSDoNotValidateResources)
        return SecStaticCodeCheckValidity(code, flags, requirement)
    }

    private static func facts(_ code: SecStaticCode, app: URL) -> PackageFacts {
        let info = signingInformation(code)
        // The Info.plist the signature covers.
        let plist = info[kSecCodeInfoPList as String] as? [String: Any] ?? [:]
        let architectures = CFBundleCopyExecutableArchitecturesForURL(app as CFURL) as? [Int] ?? []
        return PackageFacts(teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
                            bundleID: plist["CFBundleIdentifier"] as? String,
                            version: UpdateVersion(infoPlist: plist),
                            minimumSystemVersion: plist["LSMinimumSystemVersion"] as? String,
                            runsOnAppleSilicon: architectures.contains(NSBundleExecutableArchitectureARM64))
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func staticCode(_ app: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(app as CFURL, [], &code)
        guard status == errSecSuccess, let code else { throw PackageRejection.signature(message(status)) }
        return code
    }

    fileprivate static func signingInformation(_ code: SecStaticCode) -> [String: Any] {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return [:] }
        return info as? [String: Any] ?? [:]
    }

    private static func message(_ status: OSStatus) -> String {
        "\((SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus") (\(status))"
    }
}

extension PackageSigner {
    /// The publisher of the running app. nil unless macOS confirms it is signed with Developer ID: a build from
    /// source has nobody to compare a package with, and an unreadable certificate must not weaken the rule.
    static func running() -> PackageSigner? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        let info = PackageVerifier.signingInformation(staticCode)
        var requirement: SecRequirement?
        guard let bundleID = info[kSecCodeInfoIdentifier as String] as? String,
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              let signer = PackageSigner.developerID(bundleID: bundleID, teamID: teamID),
              SecRequirementCreateWithString(signer.requirement as CFString, [], &requirement) == errSecSuccess,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return signer
    }
}

extension UpdateVersion {
    init?(infoPlist: [String: Any]) {
        guard let short = infoPlist["CFBundleShortVersionString"] as? String,
              let build = infoPlist["CFBundleVersion"] as? String else { return nil }
        self.init(shortVersion: short, build: build)
    }
}

/// A disk image mounted read-only and out of Finder's sight.
struct DiskImage {
    let device: String
    let mountPoint: URL

    /// - Parameter mounts: a folder only this user can open; the image gets a random folder in it.
    static func attach(_ file: URL, under mounts: URL) throws -> DiskImage {
        let output: Data
        do {
            output = try SystemTool.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                                                             "-mountrandom", mounts.path, "-plist", file.path])
        } catch {
            throw PackageRejection.image("\(error)")
        }
        let plist = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any]
        let entities = plist?["system-entities"] as? [[String: Any]] ?? []
        // The whole disk has the shortest name (/dev/disk7, its partitions /dev/disk7s1).
        guard let device = entities.compactMap({ $0["dev-entry"] as? String }).min(by: { $0.count < $1.count }) else {
            throw PackageRejection.image("no device")
        }
        let mountPoints = entities.compactMap { $0["mount-point"] as? String }
        let image = DiskImage(device: device, mountPoint: URL(fileURLWithPath: mountPoints.first ?? mounts.path, isDirectory: true))
        guard mountPoints.count == 1 else {
            image.detach()
            throw PackageRejection.image("\(mountPoints.count) volumes")
        }
        return image
    }

    /// The one app at the top of the image: a real folder, not a link to somewhere else.
    func singleApp() throws -> URL {
        let items = (try? FileManager.default.contentsOfDirectory(at: mountPoint, includingPropertiesForKeys: nil)) ?? []
        let apps = items.filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first else { throw PackageRejection.image("\(apps.count) apps") }
        guard UpdateFiles.isRealDirectory(app) else { throw PackageRejection.image("app is not a folder") }
        return app
    }

    func detach() { Self.detach(device) }

    static func detach(_ deviceOrMountPoint: String) {
        if (try? SystemTool.run("/usr/bin/hdiutil", ["detach", deviceOrMountPoint, "-quiet"])) == nil {
            _ = try? SystemTool.run("/usr/bin/hdiutil", ["detach", deviceOrMountPoint, "-force", "-quiet"])
        }
    }
}

/// Runs a tool that ships with macOS, without a shell.
enum SystemTool {
    struct Failure: Error, CustomStringConvertible {
        let tool: String
        let status: Int32
        let message: String
        var description: String { "\((tool as NSString).lastPathComponent) \(status): \(message)" }
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 120) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = DispatchWorkItem {
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        // Both pipes are read while the tool runs: a full one would block it.
        let message = Collected()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) { message.data = errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: message.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(tool: tool, status: process.terminationStatus, message: text)
        }
        return data
    }

    private final class Collected: @unchecked Sendable {
        var data = Data()
    }
}
