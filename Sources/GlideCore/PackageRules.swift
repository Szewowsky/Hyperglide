import Foundation

/// Why a downloaded package was refused. For the log and tests; people see "couldn't update" and a browser button.
public enum PackageRejection: Error, Equatable, Sendable {
    case size(Int64)
    case checksum
    /// The disk image doesn't mount or doesn't hold exactly one app.
    case image(String)
    /// The seal is broken, or the certificate isn't the publisher's Developer ID.
    case signature(String)
    case notarization
    case team(String?)
    case bundleID(String?)
    /// Not the version the manifest announced.
    case version(UpdateVersion?)
    case notNewer(UpdateVersion)
    case architecture
    case system(String?)
}

/// What the app inside a package says about itself, read from its signature and the sealed Info.plist.
public struct PackageFacts: Equatable, Sendable {
    public var teamID: String?
    public var bundleID: String?
    public var version: UpdateVersion?
    public var minimumSystemVersion: String?
    public var runsOnAppleSilicon: Bool

    public init(teamID: String?, bundleID: String?, version: UpdateVersion?, minimumSystemVersion: String?,
                runsOnAppleSilicon: Bool) {
        self.teamID = teamID
        self.bundleID = bundleID
        self.version = version
        self.minimumSystemVersion = minimumSystemVersion
        self.runsOnAppleSilicon = runsOnAppleSilicon
    }
}

/// Whose apps are accepted as an update: the publisher and bundle id of the running copy.
public struct PackageSigner: Equatable, Sendable {
    public let bundleID: String
    public let teamID: String?
    /// Code signing requirement the package has to satisfy.
    public let requirement: String
    public let mustBeNotarized: Bool

    public init(bundleID: String, teamID: String?, requirement: String, mustBeNotarized: Bool) {
        self.bundleID = bundleID
        self.teamID = teamID
        self.requirement = requirement
        self.mustBeNotarized = mustBeNotarized
    }

    /// The only rule the app itself uses. nil when the ids hold characters that could change the requirement's meaning.
    public static func developerID(bundleID: String, teamID: String) -> PackageSigner? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard !bundleID.isEmpty, !teamID.isEmpty, bundleID.allSatisfy(allowed.contains), teamID.allSatisfy(allowed.contains) else {
            return nil
        }
        // The two fields mark Apple's Developer ID authority and a Developer ID Application certificate. Without them
        // any certificate of the team would do, such as Apple Development.
        let requirement = "anchor apple generic and identifier \"\(bundleID)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
        return PackageSigner(bundleID: bundleID, teamID: teamID, requirement: requirement, mustBeNotarized: true)
    }
}

/// The checks on `PackageFacts`. Whether the signature is valid is checked where the files are (`PackageVerifier`).
public struct PackageExpectation: Equatable, Sendable {
    public var signer: PackageSigner
    /// From the manifest.
    public var announced: UpdateVersion
    public var installed: UpdateVersion
    public var system: [Int]

    public init(signer: PackageSigner, announced: UpdateVersion, installed: UpdateVersion, system: [Int]) {
        self.signer = signer
        self.announced = announced
        self.installed = installed
        self.system = system
    }

    public func check(_ facts: PackageFacts) throws {
        guard facts.teamID == signer.teamID else { throw PackageRejection.team(facts.teamID) }
        guard facts.bundleID == signer.bundleID else { throw PackageRejection.bundleID(facts.bundleID) }
        guard let version = facts.version, version == announced else { throw PackageRejection.version(facts.version) }
        // The manifest isn't signed, so an old package could be announced as a new one or as itself.
        guard version > installed else { throw PackageRejection.notNewer(version) }
        guard facts.runsOnAppleSilicon else { throw PackageRejection.architecture }
        guard let needed = facts.minimumSystemVersion.flatMap(UpdateVersion.numbers),
              !UpdateVersion.precedes(system, needed) else { throw PackageRejection.system(facts.minimumSystemVersion) }
    }
}
