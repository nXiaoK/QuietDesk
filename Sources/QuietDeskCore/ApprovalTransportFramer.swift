import Foundation
import Network
import Security

public struct AuthenticatedConnectionCredential: Equatable, Sendable {
    public let id: UUID
    public let scope: ConnectionCredentialScope
}

extension ConnectionApproval {
    public static func serverParameters(
        legacyKey: PairingKey,
        lookup: @escaping @Sendable (UUID) -> PairingKey?
    ) throws -> NWParameters {
        guard legacyKey.approvedConnectionID == nil else { throw DeskError.invalid("本机配对码无效") }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.disableAckStretching = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols = [ApprovalTransportFramer.serverOptions(legacyKey: legacyKey, lookup: lookup)]
        return parameters
    }

    /// Reads the credential attribution after TLS is ready, including on standalone channels.
    public static func authenticatedCredential(on connection: NWConnection) -> AuthenticatedConnectionCredential? {
        guard connection.metadata(definition: NWProtocolTLS.definition) != nil else { return nil }
        if let credential = ApprovalTransportFramer.fullCredential(on: connection) { return credential }
        guard let id = authenticatedKey(on: connection)?.approvedConnectionID else { return nil }
        return AuthenticatedConnectionCredential(id: id, scope: .desktop)
    }

    /// Returns the single configured desktop PSK on an admitted desktop route.
    /// Standalone roles use other identities and never return a desktop credential.
    public static func authenticatedKey(on connection: NWConnection) -> PairingKey? {
        let role = MediaSecureTransport.negotiatedRole(on: connection)
        guard role != .portMapping, role != .fileTransfer else { return nil }
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        let prefix = role == .screenWall ? ApprovalTransportFramer.wallTLSIdentityPrefix : tlsIdentityPrefix
        var key: PairingKey?
        _ = sec_protocol_metadata_access_pre_shared_keys(metadata.securityProtocolMetadata) { psk, identity in
            guard let name = String(data: Data(identity as DispatchData), encoding: .utf8) else { return }
            let bytes = Data(psk as DispatchData)
            guard bytes.count == 32 else { return }
            if name == "quietdesk-v1", role != .screenWall {
                key = PairingKey(data: bytes)
            } else if name.hasPrefix(prefix),
                      let id = UUID(uuidString: String(name.dropFirst(prefix.count))) {
                let scope = ApprovalTransportFramer.fullCredential(on: connection)?.scope ?? .desktop
                key = PairingKey(data: bytes, approvedConnectionID: id, scope: scope)
            }
        }
        return key
    }
}

final class ApprovalTransportFramer: NWProtocolFramerImplementation {
    static let label = "quietdesk-approval-ingress"
    static let definition = NWProtocolFramer.Definition(implementation: ApprovalTransportFramer.self)

    private struct Endpoints: Hashable {
        let local: NWEndpoint
        let remote: NWEndpoint
    }

    private final class ServerConfiguration: @unchecked Sendable {
        let legacyKey: PairingKey
        let lookup: @Sendable (UUID) -> PairingKey?
        private let lock = NSLock()
        private var fullRoutes: [Endpoints: (credential: AuthenticatedConnectionCredential, token: UUID)] = [:]

        init(legacyKey: PairingKey, lookup: @escaping @Sendable (UUID) -> PairingKey?) {
            self.legacyKey = legacyKey
            self.lookup = lookup
        }

        // Standalone TLS identities are shared across credentials. Retain the consumed prefix
        // attribution for the lifetime of this accepted TCP flow.
        func record(_ credential: AuthenticatedConnectionCredential, endpoints: Endpoints, token: UUID) {
            lock.withLock { fullRoutes[endpoints] = (credential, token) }
        }

        func remove(endpoints: Endpoints, token: UUID) {
            lock.withLock {
                if fullRoutes[endpoints]?.token == token { fullRoutes.removeValue(forKey: endpoints) }
            }
        }

        func credential(endpoints: Endpoints) -> AuthenticatedConnectionCredential? {
            lock.withLock { fullRoutes[endpoints]?.credential }
        }
    }

    private let server: ServerConfiguration?
    private let outgoingPrefix: Data?
    private var routeReady = false
    private var fullKey: PairingKey?
    private var recordedEndpoints: Endpoints?
    private let token = UUID()

    static func fullCredential(on connection: NWConnection) -> AuthenticatedConnectionCredential? {
        guard let local = connection.currentPath?.localEndpoint, let remote = connection.currentPath?.remoteEndpoint,
              let server = connection.parameters.defaultProtocolStack.applicationProtocols.lazy
                .compactMap({ ($0 as? NWProtocolFramer.Options)?["server"] as? ServerConfiguration }).first
        else { return nil }
        return server.credential(endpoints: Endpoints(local: local, remote: remote))
    }

    static func serverOptions(legacyKey: PairingKey, lookup: @escaping @Sendable (UUID) -> PairingKey?) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options["server"] = ServerConfiguration(legacyKey: legacyKey, lookup: lookup)
        return options
    }

    static let wallTLSIdentityPrefix = "quietdesk-screen-wall-v1-"
    private static let wallPrefix = Data([0x51, 0x44, 0x57, 0x4c, 0x01])

    static func clientOptions(id: UUID, screenWall: Bool) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options["prefix"] = (screenWall ? wallPrefix : ConnectionApproval.trustedPrefix) + ConnectionApproval.uuidBytes(id)
        return options
    }

    init(framer: NWProtocolFramer.Instance) {
        server = framer.options["server"] as? ServerConfiguration
        outgoingPrefix = framer.options["prefix"] as? Data
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        if let outgoingPrefix {
            framer.writeOutput(data: outgoingPrefix)
            routeReady = true
            return .ready
        }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        if !routeReady {
            guard let server else { return fail(framer) }
            if fullKey == nil {
                switch chooseRoute(framer) {
                case .pending(let length): return length
                case .invalid: return fail(framer)
                case .approval, .exchange: break
                case .legacy(let files):
                    guard installTLS(framer, key: server.legacyKey, roles: Self.roles(offersFiles: files)) else {
                        return fail(framer)
                    }
                case .screenWall(let id):
                    guard let key = server.lookup(id), installTLS(framer, key: key, roles: [.screenWall]) else {
                        return fail(framer)
                    }
                case .trusted(let id):
                    guard let saved = server.lookup(id) else { return fail(framer) }
                    let key = PairingKey(data: saved.data, approvedConnectionID: id, scope: saved.scope)
                    if key.scope == .full {
                        fullKey = key
                    } else if !installTLS(framer, key: key, roles: [.control, .video, .bulk, .applicationOnly]) {
                        return fail(framer)
                    }
                }
            }
            if let key = fullKey {
                switch tlsRoute(framer) {
                case .pending(let length): return length
                case .legacy(let files):
                    guard let local = framer.local, let remote = framer.remote, let id = key.approvedConnectionID,
                          installTLS(framer, key: key, roles: Self.roles(offersFiles: files)) else { return fail(framer) }
                    let endpoints = Endpoints(local: local, remote: remote)
                    server.record(AuthenticatedConnectionCredential(id: id, scope: .full), endpoints: endpoints, token: token)
                    recordedEndpoints = endpoints
                    fullKey = nil
                default: return fail(framer)
                }
            }
            routeReady = true
            framer.markReady()
        }
        while true {
            var count = 0
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65_536) { buffer, _ in
                count = buffer?.count ?? 0
                return 0
            }
            guard count > 0 else { return 1 }
            let delivered = framer.deliverInputNoCopy(length: count, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
            guard delivered else { return 0 }
            if count < 65_536 { return 1 }
        }
    }

    private enum Route { case legacy(files: Bool), approval, exchange, trusted(UUID), screenWall(UUID), pending(Int), invalid }

    private static func roles(offersFiles: Bool) -> [MediaChannelRole] {
        // TLS 1.2 does not bind the PSK identity to ALPN. Keep the file PSK in a separate TLS configuration.
        offersFiles ? [.fileTransfer] : MediaChannelRole.desktopRoles.filter { $0 != .fileTransfer }
    }

    /// Inspect the bounded ClientHello without consuming it. It can span multiple TLS records.
    private func tlsRoute(_ framer: NWProtocolFramer.Instance) -> Route {
        let maximumHello = 64 * 1024
        var handshake = Data()
        var offset = 0
        for _ in 0..<16 {
            let headerEnd = offset + 5
            guard let prefix = peek(framer, count: headerEnd) else { return .pending(headerEnd) }
            let header = Array(prefix.suffix(5))
            let length = Int(header[3]) * 256 + Int(header[4])
            guard header[0] == 22, length > 0, length <= 16 * 1024 else { return .invalid }
            let recordEnd = headerEnd + length
            guard recordEnd <= maximumHello + 16 * 1024 else { return .invalid }
            guard let records = peek(framer, count: recordEnd) else { return .pending(recordEnd) }
            handshake.append(records.suffix(length))
            if handshake.count >= 4 {
                let bytes = Array(handshake.prefix(4))
                let helloLength = Int(bytes[1]) * 65_536 + Int(bytes[2]) * 256 + Int(bytes[3])
                guard bytes[0] == 1, helloLength <= maximumHello else { return .invalid }
                if handshake.count >= 4 + helloLength {
                    do { return .legacy(files: try offersFileTransfer(handshake.dropFirst(4).prefix(helloLength))) }
                    catch { return .invalid }
                }
            }
            offset = recordEnd
        }
        return .invalid
    }

    private func peek(_ framer: NWProtocolFramer.Instance, count: Int) -> Data? {
        var result: Data?
        _ = framer.parseInput(minimumIncompleteLength: count, maximumLength: count) { buffer, _ in
            if let buffer, buffer.count >= count { result = Data(buffer.prefix(count)) }
            return 0
        }
        return result
    }

    private func offersFileTransfer(_ hello: Data) throws -> Bool {
        var reader = ByteReader(hello)
        try reader.skip(34) // Legacy TLS version and random.
        let sessionBytes: UInt8 = try reader.take()
        try reader.skip(Int(sessionBytes))
        let cipherBytes: UInt16 = try reader.take()
        try reader.skip(Int(cipherBytes))
        let compressionBytes: UInt8 = try reader.take()
        try reader.skip(Int(compressionBytes))
        if reader.remaining == 0 { return false }
        let extensionBytes: UInt16 = try reader.take()
        guard reader.remaining == Int(extensionBytes) else { throw DeskError.invalid("TLS ClientHello 长度无效") }
        while reader.remaining > 0 {
            let type: UInt16 = try reader.take()
            let length: UInt16 = try reader.take()
            var value = ByteReader(try reader.bytes(Int(length)))
            guard type == 16 else { continue } // Application-Layer Protocol Negotiation.
            let protocolBytes: UInt16 = try value.take()
            guard value.remaining == Int(protocolBytes) else { throw DeskError.invalid("TLS ALPN 长度无效") }
            let files = Data(MediaChannelRole.fileTransfer.applicationProtocol.utf8)
            while value.remaining > 0 {
                let size: UInt8 = try value.take()
                if try value.bytes(Int(size)) == files { return true }
            }
        }
        return false
    }

    private func chooseRoute(_ framer: NWProtocolFramer.Instance) -> Route {
        var first: UInt8?
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { buffer, _ in
            first = buffer?.first
            return 0
        }
        // The unchanged TLS 1.2 ClientHello begins with a TLS handshake record.
        guard let first else { return .pending(1) }
        if first == 0x16 { return tlsRoute(framer) }
        guard first == 0x51 || first == AccountExchange.previewPrefix.first || first == ReverseDirect.firstByte else { return .invalid }

        var prefix: Data?
        _ = framer.parseInput(minimumIncompleteLength: 5, maximumLength: 5) { buffer, _ in
            guard let buffer, buffer.count == 5 else { return 0 }
            prefix = Data(buffer)
            return prefix == ConnectionApproval.approvalPrefix ? 5 : 0
        }
        guard let prefix else { return .pending(5) }
        if prefix == ConnectionApproval.approvalPrefix { return .approval }
        if prefix == AccountExchange.prefix || prefix == AccountExchange.previewPrefix { return .exchange }
        if prefix == ReverseDirect.offerPrefix || prefix == ReverseDirect.linkPrefix { return .exchange }
        guard prefix == ConnectionApproval.trustedPrefix || prefix == Self.wallPrefix else { return .invalid }

        var route = Route.pending(21)
        _ = framer.parseInput(minimumIncompleteLength: 21, maximumLength: 21) { buffer, _ in
            guard let buffer, buffer.count == 21 else { return 0 }
            if let id = ConnectionApproval.uuid(Data(buffer.dropFirst(5))) {
                route = prefix == Self.wallPrefix ? .screenWall(id) : .trusted(id)
            } else {
                route = .invalid
            }
            return 21
        }
        return route
    }

    private func installTLS(_ framer: NWProtocolFramer.Instance, key: PairingKey, roles: [MediaChannelRole]) -> Bool {
        do {
            let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: roles)
            guard let options = parameters.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options else { return false }
            try framer.prependApplicationProtocol(options: options)
            return true
        } catch { return false }
    }

    private func fail(_ framer: NWProtocolFramer.Instance) -> Int {
        framer.markFailed(error: .posix(.ECONNREFUSED))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        do { try framer.writeOutputNoCopy(length: messageLength) }
        catch { framer.markFailed(error: .posix(.EBADMSG)) }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {
        if let recordedEndpoints { server?.remove(endpoints: recordedEndpoints, token: token) }
    }
}
