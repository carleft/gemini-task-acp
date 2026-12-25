import Foundation
import Security

/// Read-only code-signature metadata for the running binary (`doctor` / `bugreport`).
/// Contains only public signing classification and identifier strings — never keys or certificates.
struct CodeSignatureInfo: Equatable {
    enum Status: String, Equatable {
        case signed
        case selfSigned = "self-signed"
        case adhoc
        case unsigned
        case unknown
    }

    var status: Status
    var identifier: String? = nil
    var teamIdentifier: String? = nil
    var authority: String? = nil

    func jsonObject() -> [String: Any] {
        [
            "status": status.rawValue,
            "identifier": identifier ?? NSNull(),
            "teamIdentifier": teamIdentifier ?? NSNull(),
            "authority": authority ?? NSNull(),
        ]
    }
}

enum CodeSignatureProbe {
    /// Inspects the running process's code signature via `Security.framework`.
    static func currentProcess() -> CodeSignatureInfo {
        var code: SecCode?
        let selfStatus = SecCodeCopySelf(SecCSFlags(), &code)
        guard selfStatus == errSecSuccess, let code else {
            return CodeSignatureInfo(status: selfStatus == errSecCSUnsigned ? .unsigned : .unknown)
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return CodeSignatureInfo(status: staticStatus == errSecCSUnsigned ? .unsigned : .unknown)
        }

        var rawInfo: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, infoFlags, &rawInfo)
        if infoStatus == errSecCSUnsigned {
            return CodeSignatureInfo(status: .unsigned)
        }
        guard infoStatus == errSecSuccess, let info = rawInfo as? [String: Any] else {
            return CodeSignatureInfo(status: .unknown)
        }

        let identifier = RuntimeConfig.cleaned(info[kSecCodeInfoIdentifier as String] as? String)
        let teamIdentifier = RuntimeConfig.cleaned(info[kSecCodeInfoTeamIdentifier as String] as? String)
        let rawFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdhoc = (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0

        var authority: String?
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certs.first {
            var commonName: CFString?
            if SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess, let commonName {
                authority = RuntimeConfig.cleaned(commonName as String)
            }
        }

        let status = classify(isAdhoc: isAdhoc, teamIdentifier: teamIdentifier, authority: authority)
        return CodeSignatureInfo(
            status: status,
            identifier: identifier,
            teamIdentifier: teamIdentifier,
            authority: authority
        )
    }

    static func classify(
        isAdhoc: Bool,
        teamIdentifier: String?,
        authority: String?
    ) -> CodeSignatureInfo.Status {
        if isAdhoc {
            return .adhoc
        }
        if RuntimeConfig.cleaned(teamIdentifier) != nil {
            return .signed
        }
        if RuntimeConfig.cleaned(authority) != nil {
            return .selfSigned
        }
        return .unknown
    }

    static func osVersionString() -> String {
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        return "\(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"
    }

    static func cpuArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}
