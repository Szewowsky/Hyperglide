import Darwin
import Foundation
import Security

/// Which program may be on the other end of the socket. Being the same user is always required.
///
/// This recognizes our own programs. It isn't a consent: anyone can start the helper, so its signature gives no access.
public struct MCPPeerTrust: Sendable {
    /// Code signing requirement of the running process, checked by macOS. nil only for controlled tests.
    let requirement: String?

    init(requirement: String?) {
        self.requirement = requirement
    }

    #if DEBUG
    /// For the helper started by tests.
    public static func controlled(requirement: String?) -> MCPPeerTrust { MCPPeerTrust(requirement: requirement) }
    #endif

    /// Only the program with this identifier signed with Developer ID by the same publisher as the running one. nil when
    /// the running program isn't signed that way: with nobody to compare with, nothing is trusted.
    public static func samePublisher(identifier: String) -> MCPPeerTrust? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let facts = info as? [String: Any],
              let own = facts[kSecCodeInfoIdentifier as String] as? String,
              let team = facts[kSecCodeInfoTeamIdentifier as String] as? String,
              let running = PackageSigner.developerID(bundleID: own, teamID: team),
              let peer = PackageSigner.developerID(bundleID: identifier, teamID: team),
              satisfies(code, running.requirement) else { return nil }
        return MCPPeerTrust(requirement: peer.requirement)
    }

    /// Asks macOS about the process that opened the connection, by its audit token: unlike a process id, it can't pass
    /// to another program.
    func accepts(peerOf socket: Int32) -> Bool {
        var user = uid_t.max, group = gid_t.max
        guard getpeereid(socket, &user, &group) == 0, user == geteuid() else { return false }
        guard let requirement else { return true }
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size) else { return false }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return Self.satisfies(code, requirement)
    }

    private static func satisfies(_ code: SecCode, _ text: String) -> Bool {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
