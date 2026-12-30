import Foundation
import CryptoKit
import Network
import Security

// A node-specific leaf certificate, never a machine-wide trust anchor.
public struct RelayNodeCertificate: Equatable, Sendable {
    public let der: Data
    public static let maximumBytes = 65_536

    public init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { throw RelayTransportError.certificate }
        let decoded: Data
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN") {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
            guard trimmed.hasPrefix(start), trimmed.hasSuffix(end) else { throw RelayTransportError.certificate }
            let body = trimmed.dropFirst(start.count).dropLast(end.count).filter { !$0.isWhitespace }
            guard let value = Data(base64Encoded: String(body)) else { throw RelayTransportError.certificate }
            decoded = value
        } else { decoded = data }
        guard let certificate = SecCertificateCreateWithData(nil, decoded as CFData),
              (SecCertificateCopyData(certificate) as Data) == decoded else { throw RelayTransportError.certificate }
        der = decoded
    }

    public var fingerprint: String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public var expires: Date? { validityBounds?.notAfter }

    private var validityBounds: (notBefore: Date, notAfter: Date)? {
        #if os(macOS)
        guard let before = macOSValidity(kSecOIDX509V1ValidityNotBefore),
              let after = macOSValidity(kSecOIDX509V1ValidityNotAfter) else { return nil }
        return (before, after)
        #else
        return Self.derValidityBounds(der)
        #endif
    }

    #if os(macOS)
    private func macOSValidity(_ oid: CFString) -> Date? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let values = SecCertificateCopyValues(certificate, [oid] as CFArray, nil) as? [String: Any],
              let property = values[oid as String] as? [String: Any],
              let value = property[kSecPropertyKeyValue as String] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: value.doubleValue)
    }
    #endif

    /// Strictly parses RFC 5280 X.509 DER `Certificate -> tbsCertificate -> validity` (`UTCTime` / `GeneralizedTime`)
    /// for platforms such as iOS where `SecCertificateCopyValues` is unavailable.
    package static func derValidityBounds(_ der: Data) -> (notBefore: Date, notAfter: Date)? {
        guard let certBody = readDERElement(der, offset: 0, expectedTag: 0x30),
              certBody.nextOffset == der.count,
              let tbs = readDERElement(certBody.content, offset: 0, expectedTag: 0x30) else { return nil }
        var cursor = 0
        let tbsData = tbs.content
        if cursor < tbsData.count, tbsData[tbsData.startIndex + cursor] == 0xA0 {
            guard let versionField = readDERElement(tbsData, offset: cursor, expectedTag: 0xA0) else { return nil }
            cursor = versionField.nextOffset
        }
        // Skip serialNumber (INTEGER 0x02), signature (SEQUENCE 0x30), and issuer (SEQUENCE 0x30).
        for expectedTag: UInt8 in [0x02, 0x30, 0x30] {
            guard let skipped = readDERElement(tbsData, offset: cursor, expectedTag: expectedTag) else { return nil }
            cursor = skipped.nextOffset
        }
        guard let validitySeq = readDERElement(tbsData, offset: cursor, expectedTag: 0x30),
              let first = readAnyDERElement(validitySeq.content, offset: 0),
              let second = readAnyDERElement(validitySeq.content, offset: first.nextOffset),
              second.nextOffset == validitySeq.content.count,
              let notBefore = parseASN1Time(tag: first.tag, content: first.content),
              let notAfter = parseASN1Time(tag: second.tag, content: second.content) else { return nil }
        return (notBefore, notAfter)
    }

    private static func readDERElement(_ data: Data, offset: Int, expectedTag: UInt8) -> (content: Data, nextOffset: Int)? {
        guard let element = readAnyDERElement(data, offset: offset), element.tag == expectedTag else { return nil }
        return (element.content, element.nextOffset)
    }

    private static func readAnyDERElement(_ data: Data, offset: Int) -> (tag: UInt8, content: Data, nextOffset: Int)? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex
        let tag = data[base + offset]
        let lengthByte = data[base + offset + 1]
        let length: Int
        let headerBytes: Int
        if (lengthByte & 0x80) == 0 {
            length = Int(lengthByte)
            headerBytes = 2
        } else {
            let count = Int(lengthByte & 0x7F)
            guard count >= 1, count <= 3, offset + 2 + count <= data.count else { return nil }
            var value = 0
            for idx in 0..<count {
                let byte = Int(data[base + offset + 2 + idx])
                if idx == 0 && byte == 0 { return nil } // Reject non-minimal DER length.
                value = (value << 8) | byte
            }
            guard value >= 128 else { return nil }
            length = value
            headerBytes = 2 + count
        }
        let end = offset + headerBytes + length
        guard end <= data.count else { return nil }
        return (tag, Data(data[(base + offset + headerBytes)..<(base + end)]), end)
    }

    private static func parseASN1Time(tag: UInt8, content: Data) -> Date? {
        guard (tag == 0x17 || tag == 0x18), let text = String(data: content, encoding: .ascii),
              text.hasSuffix("Z") else { return nil }
        let digits = String(text.dropLast())
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let year: Int, rest: Substring
        if tag == 0x17 {
            guard digits.count == 12, let yy = Int(digits.prefix(2)) else { return nil }
            year = yy >= 50 ? (1900 + yy) : (2000 + yy)
            rest = digits.dropFirst(2)
        } else {
            guard digits.count == 14, let yyyy = Int(digits.prefix(4)) else { return nil }
            year = yyyy
            rest = digits.dropFirst(4)
        }
        let chars = Array(rest)
        guard chars.count == 10,
              let month = Int(String(chars[0..<2])), (1...12).contains(month),
              let day = Int(String(chars[2..<4])), (1...31).contains(day),
              let hour = Int(String(chars[4..<6])), (0...23).contains(hour),
              let minute = Int(String(chars[6..<8])), (0...59).contains(minute),
              let second = Int(String(chars[8..<10])), (0...59).contains(second) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }

    public func validate(for endpoint: RelayEndpoint, at date: Date = Date()) throws {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw RelayTransportError.certificate }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, endpoint.host as CFString), &trust) == errSecSuccess,
              let trust, evaluate(trust, endpoint: endpoint, date: date) else { throw RelayTransportError.certificate }
    }

    func evaluate(_ trust: SecTrust, endpoint: RelayEndpoint, date: Date = Date()) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let bounds = validityBounds,
              bounds.notBefore <= date, date <= bounds.notAfter,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, endpoint.host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess else { return false }
        // Copying the chain can trigger evaluation, so configure the node's trust first.
        guard SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return false }
        return (SecCertificateCopyData(leaf) as Data) == der
    }
}

public struct RelayLeafPin: Equatable, Sendable {
    private let digest: [UInt8]

    /// An absent account-server fingerprint selects system trust.
    public init?(sha256: String?) throws {
        guard let sha256, !sha256.isEmpty else { return nil }
        let bytes = Array(sha256.utf8)
        guard bytes.count == 64 else { throw RelayTransportError.certificate }
        func nibble(_ byte: UInt8) throws -> UInt8 {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: throw RelayTransportError.certificate
            }
        }
        digest = try stride(from: 0, to: bytes.count, by: 2).map { index in
            try nibble(bytes[index]) * 16 + nibble(bytes[index + 1])
        }
    }

    func evaluate(_ trust: SecTrust, endpoint: RelayEndpoint) -> Bool {
        guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return false }
        let der = SecCertificateCopyData(leaf) as Data
        let difference = zip(SHA256.hash(data: der), digest).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) }
        guard difference == 0, let certificate = try? RelayNodeCertificate(data: der) else { return false }
        return certificate.evaluate(trust, endpoint: endpoint)
    }
}

// Reads a candidate certificate, rejects the handshake, and never sends relay credentials.
// Only the settings UI may confirm and persist the returned candidate.
public final class RelayCertificateProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "quietdesk.relay-certificate-probe")
    private var connection: NWConnection?
    private var completion: ((Result<RelayNodeCertificate, Error>) -> Void)?
    private var started = false
    private var setupFailure: Error?
    private var usesProxy = false

    public init(endpoint: RelayEndpoint, completion: @escaping (Result<RelayNodeCertificate, Error>) -> Void) {
        self.completion = completion
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, endpoint.host)
        let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = 10
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { [weak self] _, supplied, complete in
            guard let self else { complete(false); return }
            let result = Result<RelayNodeCertificate, Error> {
                let trust = sec_trust_copy_ref(supplied).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                    throw RelayTransportError.certificate
                }
                let certificate = try RelayNodeCertificate(data: SecCertificateCopyData(leaf) as Data)
                try certificate.validate(for: endpoint)
                return certificate
            }
            complete(false)
            self.finish(result)
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: tcp)
        do {
            let port = NWEndpoint.Port(rawValue: endpoint.port)!
            let proxy = try OutboundProxyRouting.proxy(.relay)
            let upstream = try proxy?.endpoint(for: endpoint.host, port: port, using: parameters)
                ?? .hostPort(host: NWEndpoint.Host(endpoint.host), port: port)
            usesProxy = proxy != nil
            connection = NWConnection(to: upstream, using: parameters)
        } catch { setupFailure = error }
    }

    public func start() {
        queue.async { [self] in
            guard !started, completion != nil else { return }; started = true
            if let setupFailure { finish(.failure(setupFailure)); return }
            connection?.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let error), .waiting(let error):
                    guard let self else { return }
                    if self.usesProxy, RelayTLSChannel.failure(for: error) == .network {
                        self.finish(.failure(OutboundProxy.Failure(transportError: error)))
                    } else { self.finish(.failure(RelayTLSChannel.failure(for: error))) }
                case .cancelled: self?.finish(.failure(RelayTransportError.cancelled))
                default: break
                }
            }
            connection?.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finish(.failure(RelayTransportError.timeout)) }
        }
    }

    public func cancel() { queue.async { [self] in finish(.failure(RelayTransportError.cancelled)) } }

    private func finish(_ result: Result<RelayNodeCertificate, Error>) {
        guard let callback = completion else { return }; completion = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); callback(result)
    }

    deinit { connection?.cancel() }
}
