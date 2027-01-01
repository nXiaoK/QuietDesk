import CryptoKit
import Foundation
import Security
import QuietDeskCore

/// Only the public leaf from the reviewed self-signed release is eligible.
/// A new signing identity needs an explicit review and a new fingerprint.
enum SigningCertificate {
    static let fingerprint = "8921968e828508ff80501a990fdbf97546a7cec01d8ff5e732d00a807ee9f954"

    enum Status: Equatable, Sendable {
        case notApplicable, unavailable, denied, needsReview, trusted
    }

    struct Inspection: Sendable {
        let status: Status
        private let certificate: Data?

        init(_ status: Status, leaf: SecCertificate? = nil) {
            self.status = status
            self.certificate = status == .needsReview ? leaf.map { SecCertificateCopyData($0) as Data } : nil
        }

        func makePanelTrust() -> SecTrust? {
            guard let certificate, let leaf = SecCertificateCreateWithData(nil, certificate as CFData) else { return nil }
            return SigningCertificate.codeSigningTrust(leaf)
        }
    }

    static func inspect() -> Inspection {
        guard Bundle.main.bundleIdentifier == UpdateURLPolicy.productionBundleIdentifier else {
            return Inspection(.notApplicable)
        }
        var process: SecCode?
        var code: SecStaticCode?
        guard SecCodeCopySelf([], &process) == errSecSuccess, let process,
              SecCodeCopyStaticCode(process, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(process, [], nil) == errSecSuccess else {
            return Inspection(.unavailable)
        }
        return inspect(code)
    }

    static func inspect(_ code: SecStaticCode) -> Inspection {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
              let info = information as? [String: Any],
              info[kSecCodeInfoIdentifier as String] as? String == UpdateURLPolicy.productionBundleIdentifier else {
            return Inspection(.unavailable)
        }
        guard let chain = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
              chain.count == 1, let leaf = chain.first,
              SecCertificateCopyNormalizedSubjectSequence(leaf) == SecCertificateCopyNormalizedIssuerSequence(leaf) else {
            return Inspection(.notApplicable)
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard digest == fingerprint, isCurrent(leaf),
              SecStaticCodeCheckValidity(code, strict.union(.noNetworkAccess), nil) == errSecSuccess,
              let trust = codeSigningTrust(leaf) else {
            return Inspection(.unavailable)
        }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return Inspection(.trusted) }
        var result = SecTrustResultType.invalid
        guard SecTrustGetTrustResult(trust, &result) == errSecSuccess else { return Inspection(.unavailable) }
        return Inspection(failure(result, errorCode: error.map(CFErrorGetCode)), leaf: leaf)
    }

    // Keep mutable trust objects on their owning thread. Never supply a custom trust anchor.
    private static func codeSigningTrust(_ leaf: SecCertificate) -> SecTrust? {
        var reference: SecTrust?
        guard let policy = SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil),
              SecTrustCreateWithCertificates(leaf, policy, &reference) == errSecSuccess, let trust = reference,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return nil }
        return trust
    }

    static func failure(_ result: SecTrustResultType, errorCode: Int?) -> Status {
        if result == .deny { return .denied }
        guard result == .recoverableTrustFailure,
              errorCode == Int(errSecNotTrusted) || errorCode == Int(errSecCreateChainFailed) else { return .unavailable }
        return .needsReview
    }

    // SecCertificateCopyNotValidAfterDate requires macOS 15. Support macOS 14 too.
    private static func isCurrent(_ certificate: SecCertificate) -> Bool {
        let start = kSecOIDX509V1ValidityNotBefore as String
        let end = kSecOIDX509V1ValidityNotAfter as String
        let value = kSecPropertyKeyValue as String
        guard let fields = SecCertificateCopyValues(certificate, [start, end] as CFArray, nil) as? [String: [String: Any]],
              let from = fields[start]?[value] as? NSNumber, let to = fields[end]?[value] as? NSNumber else { return false }
        let now = Date.timeIntervalSinceReferenceDate
        return from.doubleValue <= now && now < to.doubleValue
    }
}
