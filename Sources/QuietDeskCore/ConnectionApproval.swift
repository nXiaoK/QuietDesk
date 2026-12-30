import CryptoKit
import Foundation
import Network
import Security

public struct ApprovedConnectionCredential: Sendable {
    public let id: UUID
    public let key: PairingKey
    public var pairingKey: PairingKey { key }
    public var scope: ConnectionCredentialScope { key.scope }

    public init(id: UUID, key: PairingKey, scope: ConnectionCredentialScope = .desktop) {
        self.id = id
        self.key = PairingKey(data: key.data, approvedConnectionID: id, scope: scope)
    }
}

public enum ConnectionApproval {
    static let approvalPrefix = Data([0x51, 0x44, 0x50, 0x41, 1])
    static let trustedPrefix = Data([0x51, 0x44, 0x50, 0x54, 1])
    static let tlsIdentityPrefix = "quietdesk-approved-v1-"
    static let maximumFrame = 160

    public static func request(
        endpoint: NWEndpoint,
        name: String,
        outboundProxy: OutboundProxy? = nil,
        onComparison: @escaping @Sendable (String) -> Void
    ) async throws -> ApprovedConnectionCredential {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        var dialEndpoint = endpoint
        if let outboundProxy {
            guard case .hostPort(let host, let port) = endpoint else { throw OutboundProxy.Failure.invalidTarget }
            dialEndpoint = try outboundProxy.endpoint(for: "\(host)", port: port, using: parameters)
        }
        let connection = NWConnection(to: dialEndpoint, using: parameters)
        let wire = TCPByteStream(connection)
        let deadline = wire.cancelAfter(seconds: 85)
        defer { deadline.cancel(); connection.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do { try await wire.start() }
            catch let error as NWError where outboundProxy != nil {
                throw OutboundProxy.Failure(transportError: error)
            }
            try await wire.send(approvalPrefix)
            let exchange = try ApprovalExchange(role: .requester, name: name)
            let keys = try await exchange.negotiate(wire)
            onComparison(keys.comparison)
            let sealed = try AES.GCM.SealedBox(combined: try await wire.readFrame())
            let grant = try AES.GCM.open(sealed, using: keys.encryption, authenticating: keys.transcript)
            try Task.checkCancellation()
            guard grant != Data([0]) else { throw DeskError.invalid("被控端拒绝了连接请求") }
            guard grant.count == 49, grant.first == 1, let id = uuid(Data(grant.dropFirst().prefix(16))) else {
                throw DeskError.invalid("连接授权凭据无效")
            }
            return ApprovedConnectionCredential(id: id, key: PairingKey(data: Data(grant.suffix(32))))
        } onCancel: {
            connection.cancel()
        }
    }

    /// Called only after the ingress framer routes an approval prefix to this unprivileged connection.
    public static func serve(
        connection: NWConnection,
        name: String,
        firstByte: UInt8? = nil,
        decide: @escaping @Sendable (String, String) async -> ApprovedConnectionCredential?
    ) async throws {
        let wire = TCPByteStream(connection)
        let deadline = wire.cancelAfter(seconds: 85)
        let handshakeDeadline = wire.cancelAfter(seconds: 12)
        defer { handshakeDeadline.cancel(); deadline.cancel(); connection.cancel() }
        let keys = try await ApprovalExchange(role: .host, name: name).negotiate(wire, firstByte: firstByte)
        handshakeDeadline.cancel()
        try Task.checkCancellation()
        let credential = await decide(keys.remoteName, keys.comparison)
        try Task.checkCancellation()
        var grant = Data([0])
        if let credential {
            grant = Data([1]) + uuidBytes(credential.id) + credential.key.data
        }
        guard let response = try AES.GCM.seal(grant, using: keys.encryption, authenticating: keys.transcript).combined else {
            throw DeskError.invalid("无法封装连接授权")
        }
        try await wire.sendFrame(response)
    }

    static func uuidBytes(_ value: UUID) -> Data {
        withUnsafeBytes(of: value.uuid) { Data($0) }
    }

    static func uuid(_ value: Data) -> UUID? {
        guard value.count == 16, value.contains(where: { $0 != 0 }) else { return nil }
        return value.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

private struct ApprovalExchange {
    enum Role: UInt8 { case requester, host }

    struct Keys {
        let remoteName: String
        let comparison: String
        let transcript: Data
        let encryption: SymmetricKey
    }

    private let role: Role
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let opening: Data

    init(role: Role, name: String) throws {
        self.role = role
        let cleanName = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let normalized = String(String.UnicodeScalarView(cleanName)).trimmingCharacters(in: .whitespacesAndNewlines)
        var label = Data()
        for character in normalized.isEmpty ? "QuietDesk" : normalized {
            let next = Data(String(character).utf8)
            if label.count + next.count > 96 { break }
            label.append(next)
        }
        if label.isEmpty { label = Data("QuietDesk".utf8) }
        let nonce = try PairingKey.generate().data
        opening = privateKey.publicKey.rawRepresentation + nonce + label
    }

    private static func commitment(role: Role, opening: Data) -> Data {
        Data(SHA256.hash(data: Data("QuietDesk Approval Commit v1".utf8) + Data([role.rawValue]) + opening))
    }

    func negotiate(_ wire: TCPByteStream, firstByte: UInt8? = nil) async throws -> Keys {
        let localCommitment = Self.commitment(role: role, opening: opening)
        let remoteCommitment: Data
        let remoteOpening: Data
        switch role {
        case .requester:
            try await wire.sendFrame(localCommitment)
            remoteCommitment = try await wire.readFrame()
            guard remoteCommitment.count == 32 else { throw DeskError.invalid("连接确认握手无效") }
            try await wire.sendFrame(opening)
            remoteOpening = try await wire.readFrame()
        case .host:
            remoteCommitment = try await wire.readFrame(firstByte: firstByte)
            guard remoteCommitment.count == 32 else { throw DeskError.invalid("连接确认握手无效") }
            try await wire.sendFrame(localCommitment)
            remoteOpening = try await wire.readFrame()
        }
        let other: Role = role == .host ? .requester : .host
        guard (65...ConnectionApproval.maximumFrame).contains(remoteOpening.count),
              remoteCommitment == Self.commitment(role: other, opening: remoteOpening),
              let name = String(data: remoteOpening.dropFirst(64), encoding: .utf8),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw DeskError.invalid("连接确认握手无效")
        }
        let remoteKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteOpening.prefix(32))
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: remoteKey)
        if role == .host { try await wire.sendFrame(opening) }
        let client = role == .requester ? opening : remoteOpening
        let server = role == .host ? opening : remoteOpening
        let transcript = Data(SHA256.hash(data: Data("QuietDesk Approval Transcript v1".utf8)
            + TCPByteStream.framed(client) + TCPByteStream.framed(server)))
        let sas = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                sharedInfo: Data("QuietDesk Approval SAS v1".utf8), outputByteCount: 4)
        let digits = sas.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) % 100_000_000 }
        let encryption = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                       sharedInfo: Data("QuietDesk Approval Grant v1".utf8), outputByteCount: 32)
        return Keys(remoteName: name, comparison: String(format: "%08u", digits), transcript: transcript, encryption: encryption)
    }
}

struct TCPByteStream: Sendable {
    let connection: NWConnection

    init(_ connection: NWConnection) { self.connection = connection }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let pending = ApprovalConnectionStart(continuation)
            connection.stateUpdateHandler = { state in
                let result: Result<Void, any Error>
                switch state {
                case .ready: result = .success(())
                case .failed(let error): result = .failure(error)
                case .cancelled: result = .failure(DeskError.invalid("连接确认已取消或超时"))
                default: return
                }
                pending.finish(result)
            }
            connection.start(queue: DispatchQueue(label: "quietdesk.approval"))
        }
    }

    func cancelAfter(seconds: Double) -> DispatchWorkItem {
        let item = DispatchWorkItem { connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    static func framed(_ data: Data) -> Data {
        Data([UInt8(data.count >> 8), UInt8(truncatingIfNeeded: data.count)]) + data
    }

    fileprivate func readFrame(firstByte: UInt8? = nil) async throws -> Data {
        let header: Data
        if let firstByte {
            header = Data([firstByte]) + (try await read(count: 1))
        } else {
            header = try await read(count: 2)
        }
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...ConnectionApproval.maximumFrame).contains(length) else {
            throw DeskError.invalid("连接确认数据长度无效")
        }
        return try await read(count: length)
    }

    fileprivate func sendFrame(_ data: Data) async throws { try await send(Self.framed(data)) }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func read(count: Int, incomplete: DeskError = .invalid("连接确认已中断")) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: incomplete) }
            }
        }
    }
}

private final class ApprovalConnectionStart: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    init(_ continuation: CheckedContinuation<Void, any Error>) { self.continuation = continuation }

    func finish(_ result: Result<Void, any Error>) {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(with: result)
    }
}
