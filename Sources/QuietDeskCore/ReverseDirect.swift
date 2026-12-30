import CryptoKit
import Foundation
import Network

/// A viewer that owns a public endpoint asks a host behind NAT to dial back to it. Desktop TLS and
/// DTLS records pass through unchanged; this layer only authenticates and pairs the outer streams.
public struct ReverseDirectOffer: Codable, Equatable, Sendable {
    public struct Endpoint: Codable, Equatable, Sendable {
        public let host: String
        public let port: UInt16
        public init(host: String, port: UInt16) { self.host = host; self.port = port }
    }

    public let v: Int
    public let link: Data
    public let key: Data
    public let endpoint: Endpoint
    public let udp: Bool
    public let issued: Int64

    public init(link: Data, key: Data, endpoint: Endpoint, udp: Bool, issued: Date = Date()) {
        v = 1; self.link = link; self.key = key; self.endpoint = endpoint; self.udp = udp
        self.issued = Int64(issued.timeIntervalSince1970)
    }

    var wellFormed: Bool { v == 1 && link.count == 16 && key.count == 32 && endpoint.port > 0 && !endpoint.host.isEmpty }

    /// A captured offer can only make the host dial the viewer that sealed it, and only for this long.
    func isFresh(at now: Date = Date()) -> Bool {
        abs(now.timeIntervalSince1970 - TimeInterval(issued)) <= ReverseDirect.maximumOfferAge
    }
}

public struct ReverseDirectReply: Codable, Equatable, Sendable {
    public enum Reason: String, Sendable { case disabled, busy, invalid, unreachable, proxy }

    public let v: Int
    public let ok: Bool
    public let reason: String?

    public static let accepted = ReverseDirectReply(v: 1, ok: true, reason: nil)
    public static func refused(_ reason: Reason) -> ReverseDirectReply { .init(v: 1, ok: false, reason: reason.rawValue) }
}

public enum ReverseDirectError: Error, Equatable, Sendable {
    /// The peer closed the request before answering; listeners without this route do that.
    case unsupported
    case invalid, timeout, closed
}

public enum ReverseDirect {
    public static let offerPrefix = Data([0x52, 0x44, 0x50, 0x4f, 0x01])
    public static let linkPrefix = Data([0x52, 0x44, 0x50, 0x4c, 0x01])
    public static var firstByte: UInt8 { 0x52 }
    public static let maximumOfferAge: TimeInterval = 120
    static let maximumBoxBytes = 1024
    static let helloBytes = 86
    static let acknowledgementBytes = 32
    static let datagramMagic = Data([0x51, 0x44, 0x52, 0x55])
    static let datagramBytes = 45
    static let maximumCircuits = 16
    static let maximumHostLinks = 4
    static let maximumFramePayload = 64

    enum StreamKind: UInt8 { case control = 1, circuit = 2 }
    enum Frame: UInt8 { case open = 1, openFailed = 2, ping = 3, pong = 4, datagramReset = 5, close = 6, datagramStop = 7 }
    enum DatagramKind: UInt8 { case bind = 1, bindAck = 2 }

    public enum Ingress: Sendable { case offer, link }

    /// Reads the rest of the five-byte prefix an ingress handler already peeked into.
    public static func ingress(on connection: NWConnection, firstByte: UInt8) async throws -> Ingress {
        guard firstByte == Self.firstByte else { throw ReverseDirectError.invalid }
        let prefix = Data([firstByte]) + (try await TCPByteStream(connection).read(count: 4, incomplete: .invalid("反向直连请求已中断")))
        if prefix == offerPrefix { return .offer }
        if prefix == linkPrefix { return .link }
        throw ReverseDirectError.invalid
    }

    static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    private static func offerKey(_ credentialKey: Data, credentialID: UUID, reply: Bool) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: credentialKey), salt: ConnectionApproval.uuidBytes(credentialID),
                               info: Data("QuietDesk reverse direct \(reply ? "reply" : "offer") v1".utf8), outputByteCount: 32)
    }

    static func sealOffer(_ offer: ReverseDirectOffer, credentialID: UUID, credentialKey: Data) throws -> Data {
        let id = ConnectionApproval.uuidBytes(credentialID)
        guard offer.wellFormed, credentialKey.count == 32,
              let box = try AES.GCM.seal(JSONEncoder().encode(offer), using: offerKey(credentialKey, credentialID: credentialID, reply: false),
                                         authenticating: offerPrefix + id).combined, box.count <= maximumBoxBytes else {
            throw ReverseDirectError.invalid
        }
        return offerPrefix + id + TCPByteStream.framed(box)
    }

    static func openOffer(_ box: Data, credentialID: UUID, credentialKey: Data) throws -> ReverseDirectOffer {
        let body = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: offerKey(credentialKey, credentialID: credentialID, reply: false),
                                    authenticating: offerPrefix + ConnectionApproval.uuidBytes(credentialID))
        let offer = try JSONDecoder().decode(ReverseDirectOffer.self, from: body)
        guard offer.wellFormed else { throw ReverseDirectError.invalid }
        return offer
    }

    static func sealReply(_ reply: ReverseDirectReply, link: Data, credentialID: UUID, credentialKey: Data) throws -> Data {
        guard let box = try AES.GCM.seal(JSONEncoder().encode(reply), using: offerKey(credentialKey, credentialID: credentialID, reply: true),
                                         authenticating: offerPrefix + ConnectionApproval.uuidBytes(credentialID) + link).combined,
              box.count <= maximumBoxBytes else { throw ReverseDirectError.invalid }
        return TCPByteStream.framed(box)
    }

    static func openReply(_ box: Data, link: Data, credentialID: UUID, credentialKey: Data) throws -> ReverseDirectReply {
        let body = try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: offerKey(credentialKey, credentialID: credentialID, reply: true),
                                    authenticating: offerPrefix + ConnectionApproval.uuidBytes(credentialID) + link)
        let reply = try JSONDecoder().decode(ReverseDirectReply.self, from: body)
        guard reply.v == 1 else { throw ReverseDirectError.invalid }
        return reply
    }

    /// Sends the offer over an already-ready plaintext stream to the host and closes it after the reply.
    public static func request(_ offer: ReverseDirectOffer, over connection: NWConnection, credential: AccountSessionCredential,
                               timeout: TimeInterval = 5) async throws -> ReverseDirectReply {
        let wire = TCPByteStream(connection)
        let started = SessionClock.uptime
        let deadline = wire.cancelAfter(seconds: timeout)
        defer { deadline.cancel(); connection.cancel() }
        try await wire.send(sealOffer(offer, credentialID: credential.id, credentialKey: credential.key))
        do {
            let header = try await wire.read(count: 2)
            let length = Int(header[header.startIndex]) << 8 | Int(header[header.startIndex + 1])
            guard (1...maximumBoxBytes).contains(length) else { throw ReverseDirectError.invalid }
            return try openReply(await wire.read(count: length), link: offer.link, credentialID: credential.id, credentialKey: credential.key)
        } catch let error as ReverseDirectError {
            throw error
        } catch is CryptoKitError {
            throw ReverseDirectError.invalid
        } catch {
            throw SessionClock.uptime - started >= timeout - 0.05 ? ReverseDirectError.timeout : ReverseDirectError.unsupported
        }
    }

    /// Host side of `request`, entered after `ingress` consumed the prefix. `decide` runs only for an
    /// offer sealed under a credential that `credentialKey` still vouches for.
    public static func serveOffer(on connection: NWConnection, credentialKey: @Sendable (UUID) -> Data?,
                                  decide: @Sendable (ReverseDirectOffer, UUID) async -> ReverseDirectReply) async throws {
        let wire = TCPByteStream(connection)
        let deadline = wire.cancelAfter(seconds: 10)
        defer { deadline.cancel(); connection.cancel() }
        let head = try await wire.read(count: 18)
        let length = Int(head[head.startIndex + 16]) << 8 | Int(head[head.startIndex + 17])
        guard let credentialID = ConnectionApproval.uuid(Data(head.prefix(16))), (1...maximumBoxBytes).contains(length),
              let key = credentialKey(credentialID) else { throw ReverseDirectError.invalid }
        let offer: ReverseDirectOffer
        do { offer = try openOffer(await wire.read(count: length), credentialID: credentialID, credentialKey: key) }
        catch { throw ReverseDirectError.invalid }
        let reply = offer.isFresh() ? await decide(offer, credentialID) : .refused(.invalid)
        try await wire.send(sealReply(reply, link: offer.link, credentialID: credentialID, credentialKey: key))
    }

    static func frame(_ kind: Frame, _ payload: Data = Data()) -> Data {
        Data([kind.rawValue, UInt8(payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)]) + payload
    }

    /// Delivers one control frame on `queue`. An unknown kind is reported so the caller can skip it.
    static func readFrame(_ connection: NWConnection, queue: DispatchQueue,
                          completion: @escaping @Sendable (Result<(UInt8, Data), ReverseDirectError>) -> Void) {
        connection.receive(minimumIncompleteLength: 3, maximumLength: 3) { header, _, _, error in
            guard error == nil, let header, header.count == 3 else { queue.async { completion(.failure(.closed)) }; return }
            let kind = header[header.startIndex]
            let length = Int(header[header.startIndex + 1]) << 8 | Int(header[header.startIndex + 2])
            guard length <= maximumFramePayload else { queue.async { completion(.failure(.invalid)) }; return }
            guard length > 0 else { queue.async { completion(.success((kind, Data()))) }; return }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, error in
                guard error == nil, let payload, payload.count == length else { queue.async { completion(.failure(.closed)) }; return }
                queue.async { completion(.success((kind, Data(payload)))) }
            }
        }
    }

    static func streamParameters(loopback: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.disableAckStretching = true
        if !loopback {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.connectionTimeout = 5
        }
        return NWParameters(tls: nil, tcp: tcp)
    }
}

/// The first bytes of every stream the host dials: which link it belongs to and proof of the link key.
struct ReverseDirectHello: Equatable {
    let link: Data
    let kind: ReverseDirect.StreamKind
    let circuit: Data
    let nonce: Data
    let tag: Data

    init(link: Data, kind: ReverseDirect.StreamKind, circuit: Data = Data(count: 16), key: Data) {
        self.link = link; self.kind = kind; self.circuit = circuit
        nonce = ReverseDirect.randomBytes(16)
        tag = Self.code("host", ReverseDirect.linkPrefix + link + Data([kind.rawValue]) + circuit + nonce, key: key)
    }

    init?(_ wire: Data) {
        let bytes = Data(wire)
        guard bytes.count == ReverseDirect.helloBytes, bytes.prefix(5) == ReverseDirect.linkPrefix,
              let kind = ReverseDirect.StreamKind(rawValue: bytes[21]) else { return nil }
        link = bytes.subdata(in: 5..<21); self.kind = kind
        circuit = bytes.subdata(in: 22..<38); nonce = bytes.subdata(in: 38..<54); tag = bytes.subdata(in: 54..<86)
        guard kind == .circuit || circuit.allSatisfy({ $0 == 0 }) else { return nil }
    }

    var wire: Data { ReverseDirect.linkPrefix + link + Data([kind.rawValue]) + circuit + nonce + tag }

    func verifies(key: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Self.message("host", wire.prefix(54)), using: SymmetricKey(data: key))
    }

    func acknowledgement(key: Data) -> Data {
        Self.code("viewer", link + Data([kind.rawValue]) + circuit + nonce, key: key)
    }

    func accepts(_ acknowledgement: Data, key: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(acknowledgement, authenticating: Self.message("viewer", link + Data([kind.rawValue]) + circuit + nonce),
                                               using: SymmetricKey(data: key))
    }

    private static func message(_ side: String, _ body: Data) -> Data { Data("QuietDesk reverse direct link v1 \(side)".utf8) + body }
    private static func code(_ side: String, _ body: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(side, body), using: SymmetricKey(data: key)))
    }
}

/// An authenticated datagram that pins the host's current NAT mapping at the viewer's public port.
struct ReverseDirectBinding: Equatable {
    let kind: ReverseDirect.DatagramKind
    let link: Data
    let counter: UInt64
    private let raw: Data

    static func encode(_ kind: ReverseDirect.DatagramKind, link: Data, counter: UInt64, key: Data) -> Data {
        var body = ReverseDirect.datagramMagic + Data([kind.rawValue]) + link
        body.put(counter)
        return body + tag(body, key: key)
    }

    init?(_ datagram: Data) {
        let bytes = Data(datagram)
        guard bytes.count == ReverseDirect.datagramBytes, bytes.prefix(4) == ReverseDirect.datagramMagic,
              let kind = ReverseDirect.DatagramKind(rawValue: bytes[4]) else { return nil }
        self.kind = kind; link = bytes.subdata(in: 5..<21)
        counter = bytes.subdata(in: 21..<29).reduce(0) { $0 << 8 | UInt64($1) }
        raw = bytes
    }

    func verifies(key: Data) -> Bool {
        let expected = Self.tag(raw.prefix(29), key: key)
        return zip(expected, raw.suffix(16)).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func tag(_ body: Data, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("QuietDesk reverse direct datagram v1".utf8) + body,
                                             using: SymmetricKey(data: key)).prefix(16))
    }
}

/// Copies two established streams into each other until either side ends.
final class ReverseDirectSplice: @unchecked Sendable {
    private let first: NWConnection
    private let second: NWConnection
    private let queue: DispatchQueue
    private var onClose: (() -> Void)?
    private var closed = false

    init(_ first: NWConnection, _ second: NWConnection, queue: DispatchQueue, onClose: @escaping () -> Void) {
        self.first = first; self.second = second; self.queue = queue; self.onClose = onClose
    }

    func start() { pump(from: first, to: second); pump(from: second, to: first) }

    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, ended, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                guard error == nil, let data, !data.isEmpty else { self.close(); return }
                destination.send(content: data, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    self.queue.async {
                        guard !self.closed else { return }
                        if error != nil || ended { self.close() } else { self.pump(from: source, to: destination) }
                    }
                })
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        first.cancel(); second.cancel()
        let callback = onClose; onClose = nil
        callback?()
    }
}

private final class ReverseDirectOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { if claimed { return false }; claimed = true; return true } }
}

// MARK: Viewer

/// Owns the links of one app instance and the UDP socket on the port its public endpoint forwards to.
public final class ReverseDirectViewerHub: @unchecked Sendable {
    let queue = DispatchQueue(label: "quietdesk.reverse-direct.viewer", qos: .userInteractive)
    private var links: [Data: ReverseDirectViewerLink] = [:]
    private var pinned: [RelayPeerAddress: ReverseDirectViewerLink] = [:]
    private var socket: RelayPeerSocket?
    private var yieldedUntil: TimeInterval = 0
    let startListener: @Sendable (NWListener, DispatchQueue) -> Void

    public convenience init() { self.init { $0.start(queue: $1) } }

    init(startListener: @escaping @Sendable (NWListener, DispatchQueue) -> Void) {
        self.startListener = startListener
    }

    /// Frees the public UDP port for this Mac's own inbound media listener, which cannot share it.
    /// Links keep their streams and their video moves to TCP. `completion` runs once the port is free.
    public func releaseDatagramPort(_ port: UInt16, completion: @escaping @Sendable () -> Void) {
        queue.async {
            // The listener binds right after this returns; a link made meanwhile must not take the port back.
            self.yieldedUntil = SessionClock.uptime + 3
            guard let socket = self.socket, socket.port == port else { completion(); return }
            self.socket = nil; self.pinned.removeAll()
            for link in self.links.values { link.datagramsLost() }
            socket.close(then: completion)
        }
    }

    /// Opens the loopback bridge a desktop session dials. `publicDatagramPort` is the local UDP port the
    /// public endpoint forwards to; datagrams stay unavailable while another socket holds that port.
    public func makeLink(publicDatagramPort: UInt16?) async throws -> ReverseDirectViewerLink {
        try Task.checkCancellation()
        let link: ReverseDirectViewerLink = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let link = ReverseDirectViewerLink(hub: self, queue: self.queue, datagrams: self.openSocket(publicDatagramPort))
                self.links[link.id] = link
                link.start { result in
                    self.closeUnusedSocket()
                    continuation.resume(with: result.map { link })
                }
            }
        }
        guard !Task.isCancelled else { link.stop(); throw CancellationError() }
        return link
    }

    /// Takes over a stream the public listener routed here once `ReverseDirect.ingress` consumed its
    /// prefix. Returns when that stream has ended; `onAuthenticated` runs as soon as a link accepted it.
    public func adopt(_ connection: NWConnection, onAuthenticated: @escaping @Sendable () -> Void = {}) async {
        let wire = TCPByteStream(connection)
        let deadline = wire.cancelAfter(seconds: 5)
        let rest = try? await wire.read(count: ReverseDirect.helloBytes - ReverseDirect.linkPrefix.count)
        deadline.cancel()
        guard let rest, let hello = ReverseDirectHello(ReverseDirect.linkPrefix + rest) else { connection.cancel(); return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let accepted = self.links[hello.link]?.accept(hello, connection: connection) { continuation.resume() } ?? false
                if accepted { onAuthenticated() } else { connection.cancel(); continuation.resume() }
            }
        }
    }

    private func openSocket(_ port: UInt16?) -> Bool {
        guard let port, port > 0, SessionClock.uptime >= yieldedUntil else { return false }
        if let socket {
            if socket.port == port { return true }
            guard !links.values.contains(where: \.usesDatagrams) else { return false }
            socket.close(); self.socket = nil
        }
        guard let opened = try? RelayPeerSocket(queue: queue, localPort: port) else { return false }
        opened.onPacket = { [weak self] data, source in self?.receive(data, from: source) }
        socket = opened
        return true
    }

    private func receive(_ data: Data, from source: RelayPeerAddress) {
        if let binding = ReverseDirectBinding(data) { links[binding.link]?.receive(binding, from: source) }
        else { pinned[source]?.receivePublicDatagram(data) }
    }

    var linkCount: Int { queue.sync { links.count } }

    func pin(_ address: RelayPeerAddress, to link: ReverseDirectViewerLink) {
        pinned = pinned.filter { $0.value !== link }
        pinned[address] = link
    }

    func send(_ data: Data, to address: RelayPeerAddress) { _ = socket?.send(data, to: address) }

    func remove(_ link: ReverseDirectViewerLink) {
        guard links[link.id] === link else { return }
        links.removeValue(forKey: link.id)
        pinned = pinned.filter { $0.value !== link }
        closeUnusedSocket()
    }

    private func closeUnusedSocket() {
        if !links.values.contains(where: \.usesDatagrams) { socket?.close(); socket = nil }
    }

    /// Ends every link; the sessions on them reconnect over the route they were resolved on.
    public func stopAll() { queue.async { for link in Array(self.links.values) { link.fail(nil, notifyPeer: true) } } }
}

/// One dial-back link: a loopback TCP and UDP port for the desktop session, a control stream the host
/// dialled, and one further dialled stream for every local stream.
public final class ReverseDirectViewerLink: @unchecked Sendable {
    private struct PendingCircuit {
        let local: NWConnection
        let expiry: DispatchWorkItem
    }

    public let id = ReverseDirect.randomBytes(16)
    public let key = ReverseDirect.randomBytes(32)
    private let stateLock = NSLock()
    private var publishedPort: UInt16 = 0
    private var datagramsOffered = false
    private var datagramsReady = false
    private var controlEndpoint: NWEndpoint?
    /// The loopback port that carries both TCP streams and datagrams.
    public var port: UInt16 { stateLock.withLock { publishedPort } }
    /// Whether this link holds the public UDP port and its loopback twin, so the host may send to it.
    public var offersDatagrams: Bool { stateLock.withLock { datagramsOffered } }
    /// True once the host's datagrams reached the public UDP port. It stays false when that port is
    /// taken or not forwarded, or its loopback twin could not be bound; video then uses TCP.
    public var datagramsAvailable: Bool { stateLock.withLock { datagramsReady } }
    /// Where the host dialled from, once its control stream is attached.
    public var remoteEndpoint: NWEndpoint? { stateLock.withLock { controlEndpoint } }
    private(set) var usesDatagrams: Bool
    private weak var hub: ReverseDirectViewerHub?
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var datagramListener: NWListener?
    private var bindAttempts = 0
    private var opening: (@Sendable (Result<Void, Error>) -> Void)?
    private var control: NWConnection?
    private var controlFinished: (() -> Void)?
    private var waiters: [@Sendable (Result<Void, Error>) -> Void] = []
    private var pending: [Data: PendingCircuit] = [:]
    private var splices: [Data: ReverseDirectSplice] = [:]
    private var localDatagram: NWConnection?
    private var startedDatagramFlow = false
    private var pendingDatagramReset: Data?
    private var peerDatagram: RelayPeerAddress?
    private var lastBinding: UInt64 = 0
    private var lastPong = SessionClock.uptime
    private var heartbeat: DispatchSourceTimer?
    private var closed = false

    init(hub: ReverseDirectViewerHub, queue: DispatchQueue, datagrams: Bool) {
        self.hub = hub; self.queue = queue; usesDatagrams = datagrams
    }

    func start(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        // Only the serial viewer queue consumes this completion. A cancelled listener may never
        // deliver another state, so close, UDP handover and timeout must all settle it themselves.
        opening = completion
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.opening != nil else { return }
            self.fail(ReverseDirectError.timeout)
        }
        bind()
    }

    private func bind() {
        bindAttempts += 1
        let parameters = ReverseDirect.streamParameters(loopback: true)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { rebind(); return }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.acceptLocalStream(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener, !self.closed else { return }
            switch state {
            case .ready:
                guard self.opening != nil, self.datagramListener == nil else { return }
                guard let port = listener.port else { self.rebind(); return }
                if self.usesDatagrams { self.startDatagramListener(port) } else { self.publish(port) }
            case .failed, .cancelled:
                if self.opening == nil { self.fail(ReverseDirectError.closed) } else { self.rebind() }
            default: break
            }
        }
        hub?.startListener(listener, queue)
    }

    // The desktop session dials one port number for TCP and UDP, so a taken UDP number moves both.
    private func startDatagramListener(_ port: NWEndpoint.Port) {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        guard let listener = try? NWListener(using: parameters) else { datagramBindFailed(port); return }
        datagramListener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.acceptLocalDatagrams(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.datagramListener === listener, !self.closed else { return }
            switch state {
            case .ready: self.publish(port)
            case .failed, .cancelled:
                if self.opening != nil { self.datagramBindFailed(port) } else { self.datagramsLost() }
            default: break
            }
        }
        hub?.startListener(listener, queue)
    }

    private func datagramBindFailed(_ port: NWEndpoint.Port) {
        datagramListener?.stateUpdateHandler = nil; datagramListener?.cancel(); datagramListener = nil
        if bindAttempts < 4 { rebind() } else { publish(port) }
    }

    private func rebind() {
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        datagramListener?.stateUpdateHandler = nil; datagramListener?.cancel(); datagramListener = nil
        guard opening != nil, !closed else { return }
        if bindAttempts < 4 { bind(); return }
        fail(ReverseDirectError.closed)
    }

    private func publish(_ port: NWEndpoint.Port) {
        guard let completion = opening, !closed else { return }
        opening = nil
        if datagramListener == nil { usesDatagrams = false }
        stateLock.withLock { publishedPort = port.rawValue; datagramsOffered = usesDatagrams }
        completion(.success(()))
    }

    /// Resolves once the host's control stream is attached.
    public func waitForControl(timeout: TimeInterval) async throws {
        try await CallbackOperation.run { (finish: @escaping @Sendable (Result<Void, Error>) -> Void) in
            self.queue.async {
                if self.closed { finish(.failure(ReverseDirectError.closed)); return }
                if self.control != nil { finish(.success(())); return }
                self.waiters.append(finish)
                self.queue.asyncAfter(deadline: .now() + timeout) { finish(.failure(ReverseDirectError.timeout)) }
            }
        }
    }

    public func stop() { queue.async { self.fail(nil, notifyPeer: true) } }

    // MARK: Streams

    func accept(_ hello: ReverseDirectHello, connection: NWConnection, finished: @escaping () -> Void) -> Bool {
        guard !closed, hello.link == id, hello.verifies(key: key) else { return false }
        switch hello.kind {
        case .control:
            guard control == nil else { return false }
            control = connection; controlFinished = finished
            stateLock.withLock { controlEndpoint = connection.endpoint }
            lastPong = SessionClock.uptime
            connection.send(content: hello.acknowledgement(key: key), completion: .contentProcessed { [weak self] error in
                guard error != nil, let self else { return }
                self.queue.async { self.fail(ReverseDirectError.closed) }
            })
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in
                guard let self, !self.closed else { return }
                if SessionClock.uptime - self.lastPong > 15 { self.fail(ReverseDirectError.timeout) }
                else { self.send(.ping, ReverseDirect.randomBytes(8)) }
            }
            heartbeat = timer; timer.resume()
            readControl(connection)
            let ready = waiters; waiters.removeAll()
            for waiter in ready { waiter(.success(())) }
        case .circuit:
            guard let entry = pending.removeValue(forKey: hello.circuit) else { return false }
            entry.expiry.cancel(); entry.local.stateUpdateHandler = nil
            connection.send(content: hello.acknowledgement(key: key), completion: .contentProcessed { _ in })
            let splice = ReverseDirectSplice(entry.local, connection, queue: queue) { [weak self] in
                self?.splices.removeValue(forKey: hello.circuit)
                finished()
            }
            splices[hello.circuit] = splice
            splice.start()
        }
        return true
    }

    private func acceptLocalStream(_ local: NWConnection) {
        guard !closed, control != nil, pending.count + splices.count < ReverseDirect.maximumCircuits else { local.cancel(); return }
        let circuit = ReverseDirect.randomBytes(16)
        let expiry = DispatchWorkItem { [weak self] in self?.dropPending(circuit) }
        pending[circuit] = PendingCircuit(local: local, expiry: expiry)
        local.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.dropPending(circuit)
            default: break
            }
        }
        local.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10, execute: expiry)
        send(.open, circuit)
    }

    private func dropPending(_ circuit: Data) {
        guard let entry = pending.removeValue(forKey: circuit) else { return }
        entry.expiry.cancel(); entry.local.stateUpdateHandler = nil; entry.local.cancel()
    }

    private func readControl(_ connection: NWConnection) {
        ReverseDirect.readFrame(connection, queue: queue) { [weak self] result in
            guard let self, !self.closed, self.control === connection else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success((let kind, let payload)):
                switch ReverseDirect.Frame(rawValue: kind) {
                case .pong:
                    self.lastPong = SessionClock.uptime
                    if payload == self.pendingDatagramReset, let local = self.localDatagram {
                        self.pendingDatagramReset = nil
                        self.receiveLocalDatagram(local)
                    }
                case .openFailed: self.dropPending(payload)
                case .close: self.fail(nil); return
                default: break
                }
                self.readControl(connection)
            }
        }
    }

    private func send(_ kind: ReverseDirect.Frame, _ payload: Data = Data()) {
        control?.send(content: ReverseDirect.frame(kind, payload), completion: .contentProcessed { [weak self] error in
            guard error != nil, let self else { return }
            self.queue.async { self.fail(ReverseDirectError.closed) }
        })
    }

    // MARK: Datagrams

    func receive(_ binding: ReverseDirectBinding, from source: RelayPeerAddress) {
        guard !closed, usesDatagrams, binding.kind == .bind, binding.verifies(key: key), binding.counter > lastBinding else { return }
        lastBinding = binding.counter
        if peerDatagram != source {
            peerDatagram = source
            hub?.pin(source, to: self)
            stateLock.withLock { datagramsReady = true }
        }
        hub?.send(ReverseDirectBinding.encode(.bindAck, link: id, counter: binding.counter, key: key), to: source)
    }

    /// The hub gave the public UDP port to this Mac's own inbound video.
    func datagramsLost() {
        guard !closed, usesDatagrams else { return }
        let waitingForUDP = opening != nil && datagramListener != nil
        usesDatagrams = false; peerDatagram = nil; pendingDatagramReset = nil
        stateLock.withLock { datagramsReady = false; datagramsOffered = false }
        datagramListener?.stateUpdateHandler = nil; datagramListener?.newConnectionHandler = nil
        datagramListener?.cancel(); datagramListener = nil
        localDatagram?.stateUpdateHandler = nil; localDatagram?.cancel(); localDatagram = nil
        if waitingForUDP {
            // TCP already bound while the now-cancelled UDP listener was starting.
            if let port = listener?.port { publish(port) } else { rebind() }
            return
        }
        send(.datagramStop)
    }

    func receivePublicDatagram(_ data: Data) {
        guard !closed, pendingDatagramReset == nil else { return }
        localDatagram?.send(content: data, completion: .idempotent)
    }

    private func acceptLocalDatagrams(_ local: NWConnection) {
        guard !closed, usesDatagrams, control != nil else { local.cancel(); return }
        localDatagram?.stateUpdateHandler = nil; localDatagram?.cancel()
        localDatagram = local
        local.stateUpdateHandler = { [weak self, weak local] state in
            guard let self, let local, self.localDatagram === local else { return }
            switch state {
            case .failed, .cancelled: self.localDatagram = nil
            default: break
            }
        }
        local.start(queue: queue)
        // The first DTLS flow has nothing to reset. A reset sent alongside its ClientHello
        // can arrive later over TCP and tear down the very flow we just created.
        guard startedDatagramFlow else {
            startedDatagramFlow = true
            receiveLocalDatagram(local)
            return
        }
        // On retries, the host handles reset and ping in order on the same stream. Wait for
        // this flow's pong before reading its first datagram, even with an older host.
        let nonce = ReverseDirect.randomBytes(16)
        pendingDatagramReset = nonce
        send(.datagramReset)
        send(.ping, nonce)
    }

    private func receiveLocalDatagram(_ local: NWConnection) {
        local.receiveMessage { [weak self, weak local] data, _, _, error in
            guard let self, let local, self.localDatagram === local, !self.closed else { return }
            if let data, !data.isEmpty, let peer = self.peerDatagram { self.hub?.send(data, to: peer) }
            if error == nil { self.receiveLocalDatagram(local); return }
            local.stateUpdateHandler = nil; local.cancel(); self.localDatagram = nil
        }
    }

    fileprivate func fail(_ error: Error?, notifyPeer: Bool = false) {
        guard !closed else { return }
        closed = true
        heartbeat?.cancel(); heartbeat = nil
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        datagramListener?.stateUpdateHandler = nil; datagramListener?.newConnectionHandler = nil
        datagramListener?.cancel(); datagramListener = nil
        stateLock.withLock { datagramsReady = false; datagramsOffered = false }
        for entry in pending.values { entry.expiry.cancel(); entry.local.stateUpdateHandler = nil; entry.local.cancel() }
        pending.removeAll()
        for splice in Array(splices.values) { splice.close() }
        localDatagram?.stateUpdateHandler = nil; localDatagram?.cancel(); localDatagram = nil
        if let control {
            if notifyPeer {
                control.send(content: ReverseDirect.frame(.close), completion: .contentProcessed { _ in control.cancel() })
            } else { control.cancel() }
        }
        control = nil
        let finished = controlFinished; controlFinished = nil
        finished?()
        let waiting = waiters; waiters.removeAll()
        for waiter in waiting { waiter(.failure(error ?? ReverseDirectError.closed)) }
        hub?.remove(self)
        let completion = opening; opening = nil
        completion?(.failure(error ?? ReverseDirectError.closed))
    }
}

// MARK: Host

/// Dials the viewers that invited this host and forwards their streams to the local desktop listener.
public final class ReverseDirectHostHub: @unchecked Sendable {
    private struct Reservation {
        let id: UUID
        let isCurrent: @Sendable () -> Bool
        var connection: NWConnection?
    }

    let queue = DispatchQueue(label: "quietdesk.reverse-direct.host", qos: .userInteractive)
    private let allowLoopback: Bool
    private let resolve: @Sendable (AccountPublicDirectEndpoint) async -> [AccountPublicDirectEndpoint.ResolvedTarget]
    private var links: [Data: ReverseDirectHostLink] = [:]
    private var reserved: [Data: Reservation] = [:]
    private let portsLock = NSLock()
    private var localPorts: [UInt16: Int] = [:]

    public convenience init() { self.init(allowLoopback: false) }
    init(allowLoopback: Bool, resolve: @escaping @Sendable (AccountPublicDirectEndpoint) async -> [AccountPublicDirectEndpoint.ResolvedTarget] = {
        await $0.resolvedTargets(timeout: .milliseconds(1200))
    }) {
        self.allowLoopback = allowLoopback
        self.resolve = resolve
    }

    /// Dials the offered endpoint and keeps the link while its control stream lives. `localPort` is the
    /// desktop listener every dialled stream is forwarded to. `onClose` runs once after an accepted link ended.
    public func accept(_ offer: ReverseDirectOffer, localPort: UInt16,
                       onClose: @escaping @Sendable () -> Void = {}) async -> ReverseDirectReply {
        await accept(offer, localPort: localPort, attemptID: UUID(), onClose: onClose)
    }

    /// A credential attachment ID scopes cancellation to one attempt. Recheck the credential on the
    /// hub queue in case it expired before reservation, during resolution or during the handshake.
    public func accept(_ offer: ReverseDirectOffer, localPort: UInt16, attemptID: UUID,
                       isCurrent: @escaping @Sendable () -> Bool = { true },
                       onClose: @escaping @Sendable () -> Void = {}) async -> ReverseDirectReply {
        guard offer.wellFormed, offer.isFresh(), localPort > 0, !Task.isCancelled, isCurrent() else { return .refused(.invalid) }
        let endpoint = AccountPublicDirectEndpoint(ip: offer.endpoint.host, port: offer.endpoint.port)
        guard endpoint != nil || (allowLoopback && IPv4Address(offer.endpoint.host)?.isLoopback == true) else { return .refused(.invalid) }
        // Reserve before DNS so shutdown and revocation cover every stage. Only the locally generated
        // attempt ID may finish or release this reservation, even when the same offer is seen again.
        guard await reserve(offer.link, attempt: Reservation(id: attemptID, isCurrent: isCurrent)) else { return .refused(.busy) }
        // The viewer waits about four seconds for the answer before it starts on the route it already has.
        let deadline = SessionClock.uptime + 3
        let targets: [AccountPublicDirectEndpoint.ResolvedTarget]
        if let endpoint {
            // A peer-provided domain must never direct a callback to a local proxy's synthetic address.
            targets = await resolve(endpoint).filter { !$0.isFakeIP }
        } else {
            targets = [.init(host: offer.endpoint.host, port: offer.endpoint.port)]
        }
        for target in targets.prefix(3) {
            let remaining = deadline - SessionClock.uptime
            guard remaining > 0.2, !Task.isCancelled else { break }
            let hello = ReverseDirectHello(link: offer.link, kind: .control, key: offer.key)
            guard let control = await dial(attemptID: attemptID, host: target.host, port: target.port, hello: hello, key: offer.key,
                                           timeout: min(1.5, remaining)) else { continue }
            guard !Task.isCancelled else { control.cancel(); break }
            return await install(offer, attemptID: attemptID, host: target.host, port: target.port, control: control, localPort: localPort, onClose: onClose)
                ? .accepted : .refused(.busy)
        }
        await release(offer.link, attemptID: attemptID)
        return .refused(.unreachable)
    }

    public func stopAll() {
        queue.async {
            for attempt in self.reserved.values { attempt.connection?.cancel() }
            self.reserved.removeAll()
            for link in Array(self.links.values) { link.stop() }
        }
    }

    public func stop(link: Data, attemptID: UUID? = nil) {
        queue.async {
            if attemptID == nil || self.reserved[link]?.id == attemptID {
                self.reserved.removeValue(forKey: link)?.connection?.cancel()
            }
            if attemptID == nil || self.links[link]?.attemptID == attemptID { self.links[link]?.stop() }
        }
    }

    /// Whether a loopback stream at the desktop listener was forwarded from a dial-back link.
    public func ownsLocalEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard let port = RelayHostRegistration.loopbackPort(of: endpoint) else { return false }
        return portsLock.withLock { localPorts[port] != nil }
    }

    private func reserve(_ link: Data, attempt: Reservation) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let free = self.links[link] == nil && self.reserved[link] == nil
                    && self.links.count + self.reserved.count < ReverseDirect.maximumHostLinks && attempt.isCurrent()
                if free { self.reserved[link] = attempt }
                continuation.resume(returning: free)
            }
        }
    }

    private func release(_ link: Data, attemptID: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.reserved[link]?.id == attemptID { self.reserved.removeValue(forKey: link) }
                continuation.resume()
            }
        }
    }

    private func install(_ offer: ReverseDirectOffer, attemptID: UUID, host: String, port: UInt16, control: NWConnection, localPort: UInt16,
                         onClose: @escaping @Sendable () -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.reserved[offer.link]?.id == attemptID, let attempt = self.reserved.removeValue(forKey: offer.link),
                      attempt.isCurrent() else { control.cancel(); continuation.resume(returning: false); return }
                let datagramTarget = offer.udp ? RelayCandidate.canonicalAddress(host, allowLoopback: self.allowLoopback)
                    .map { RelayPeerAddress(host: $0, port: port) } : nil
                let link = ReverseDirectHostLink(hub: self, queue: self.queue, id: offer.link, attemptID: attemptID, key: offer.key, host: host, port: port,
                                                 localPort: localPort, datagramTarget: datagramTarget, control: control, onClose: onClose)
                self.links[offer.link] = link
                link.start()
                continuation.resume(returning: true)
            }
        }
    }

    private func dial(attemptID: UUID, host: String, port: UInt16, hello: ReverseDirectHello, key: Data, timeout: TimeInterval) async -> NWConnection? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let attempt = self.reserved[hello.link], attempt.id == attemptID, attempt.isCurrent() else {
                    continuation.resume(returning: nil); return
                }
                let connection = self.connect(host: host, port: port, hello: hello, key: key, timeout: timeout) { continuation.resume(returning: $0) }
                self.reserved[hello.link]?.connection = connection
            }
        }
    }

    /// Dials, proves the link key and checks the viewer's answer. `completion` runs once on the queue.
    func connect(host: String, port: UInt16, hello: ReverseDirectHello, key: Data, timeout: TimeInterval,
                 completion: @escaping @Sendable (NWConnection?) -> Void) -> NWConnection? {
        guard let port = NWEndpoint.Port(rawValue: port) else { completion(nil); return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: ReverseDirect.streamParameters(loopback: false))
        let once = ReverseDirectOnce()
        let queue = queue
        let finish: @Sendable (Bool) -> Void = { success in
            queue.async {
                guard once.claim() else { return }
                connection.stateUpdateHandler = nil
                if !success { connection.cancel() }
                completion(success ? connection : nil)
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: hello.wire, completion: .contentProcessed { error in if error != nil { finish(false) } })
                connection.receive(minimumIncompleteLength: ReverseDirect.acknowledgementBytes,
                                   maximumLength: ReverseDirect.acknowledgementBytes) { data, _, _, error in
                    finish(error == nil && data.map { hello.accepts($0, key: key) } == true)
                }
            case .failed, .cancelled, .waiting: finish(false)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        return connection
    }

    var linkCount: Int { queue.sync { links.count } }
    func sendsDatagrams(link: Data) -> Bool { queue.sync { links[link]?.sendsDatagrams ?? false } }

    func remove(_ link: ReverseDirectHostLink) {
        if links[link.id] === link { links.removeValue(forKey: link.id) }
    }

    func noteLocalPort(_ port: UInt16, open: Bool) {
        portsLock.withLock {
            let count = (localPorts[port] ?? 0) + (open ? 1 : -1)
            localPorts[port] = count > 0 ? count : nil
        }
    }
}

final class ReverseDirectHostLink: @unchecked Sendable {
    private struct Circuit {
        var remote: NWConnection?
        var local: NWConnection?
    }

    let id: Data
    let attemptID: UUID
    private let key: Data
    private let host: String
    private let port: UInt16
    private let localPort: UInt16
    private weak var hub: ReverseDirectHostHub?
    private let queue: DispatchQueue
    private let control: NWConnection
    private var circuits: [Data: Circuit] = [:]
    private var splices: [Data: ReverseDirectSplice] = [:]
    private var lastReceived = SessionClock.uptime
    private var timer: DispatchSourceTimer?
    private var closed = false
    private let datagramTarget: RelayPeerAddress?
    private var socket: RelayPeerSocket?
    private var localDatagram: NWConnection?
    private var bindCounter: UInt64 = 0
    private var acknowledged: UInt64 = 0
    private var unanswered = 0
    private var onClose: (@Sendable () -> Void)?

    init(hub: ReverseDirectHostHub, queue: DispatchQueue, id: Data, attemptID: UUID, key: Data, host: String, port: UInt16, localPort: UInt16,
         datagramTarget: RelayPeerAddress?, control: NWConnection, onClose: @escaping @Sendable () -> Void) {
        self.hub = hub; self.queue = queue; self.id = id; self.attemptID = attemptID; self.key = key; self.host = host; self.port = port
        self.localPort = localPort; self.datagramTarget = datagramTarget; self.control = control; self.onClose = onClose
    }

    func start() {
        control.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.stop()
            default: break
            }
        }
        if datagramTarget != nil, let socket = try? RelayPeerSocket(queue: queue) {
            self.socket = socket
            socket.onPacket = { [weak self] data, source in self?.receive(data, from: source) }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now())
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer; timer.resume()
        read()
    }

    func stop() {
        guard !closed else { return }
        closed = true
        timer?.cancel(); timer = nil
        control.stateUpdateHandler = nil; control.cancel()
        for (id, circuit) in circuits where splices[id] == nil {
            circuit.local?.stateUpdateHandler = nil; circuit.local?.cancel(); circuit.remote?.cancel()
        }
        for splice in Array(splices.values) { splice.close() }
        circuits.removeAll()
        stopDatagrams()
        hub?.remove(self)
        let callback = onClose; onClose = nil
        callback?()
    }

    var sendsDatagrams: Bool { socket != nil }

    private func stopDatagrams() {
        socket?.close(); socket = nil
        localDatagram?.stateUpdateHandler = nil; localDatagram?.cancel(); localDatagram = nil
    }

    private func tick() {
        guard !closed else { return }
        if SessionClock.uptime - lastReceived > 20 { stop(); return }
        guard let socket, let datagramTarget else { timer?.schedule(deadline: .now() + 5); return }
        bindCounter += 1; unanswered += 1
        _ = socket.send(ReverseDirectBinding.encode(.bind, link: id, counter: bindCounter, key: key), to: datagramTarget)
        // An unanswered binding is retried quickly for five seconds, then every two; an answered one is
        // refreshed after three, so a rebinding NAT is pinned again before video gives up on the path.
        timer?.schedule(deadline: .now() + (unanswered <= 25 ? 0.2 : 2))
    }

    private func read() {
        ReverseDirect.readFrame(control, queue: queue) { [weak self] result in
            guard let self, !self.closed else { return }
            switch result {
            case .failure: self.stop()
            case .success((let kind, let payload)):
                self.lastReceived = SessionClock.uptime
                switch ReverseDirect.Frame(rawValue: kind) {
                case .open: self.open(payload)
                case .ping: self.send(.pong, payload)
                case .datagramReset:
                    self.localDatagram?.stateUpdateHandler = nil; self.localDatagram?.cancel(); self.localDatagram = nil
                case .datagramStop: self.stopDatagrams()
                case .close: self.stop(); return
                default: break
                }
                self.read()
            }
        }
    }

    private func send(_ kind: ReverseDirect.Frame, _ payload: Data = Data()) {
        control.send(content: ReverseDirect.frame(kind, payload), completion: .contentProcessed { [weak self] error in
            guard error != nil, let self else { return }
            self.queue.async { self.stop() }
        })
    }

    /// The viewer wants one more stream. The local leg opens only for a stream the viewer has
    /// acknowledged, and carries bytes only once its source port is on record as this link's.
    private func open(_ circuit: Data) {
        guard circuit.count == 16, circuits[circuit] == nil, circuits.count < ReverseDirect.maximumCircuits, let hub else {
            send(.openFailed, circuit); return
        }
        circuits[circuit] = Circuit()
        let hello = ReverseDirectHello(link: id, kind: .circuit, circuit: circuit, key: key)
        let dialing = hub.connect(host: host, port: port, hello: hello, key: key, timeout: 8) { [weak self] remote in
            guard let self, !self.closed, self.circuits[circuit] != nil, let remote,
                  let localPort = NWEndpoint.Port(rawValue: self.localPort) else {
                remote?.cancel()
                self?.drop(circuit)
                return
            }
            let local = NWConnection(host: "127.0.0.1", port: localPort, using: ReverseDirect.streamParameters(loopback: true))
            self.circuits[circuit]?.remote = remote
            self.circuits[circuit]?.local = local
            local.stateUpdateHandler = { [weak self, weak local] state in
                guard let self, let local, self.circuits[circuit]?.local === local else { return }
                switch state {
                case .ready:
                    guard case .hostPort(_, let source)? = local.currentPath?.localEndpoint else { self.drop(circuit); return }
                    local.stateUpdateHandler = nil
                    self.hub?.noteLocalPort(source.rawValue, open: true)
                    let splice = ReverseDirectSplice(local, remote, queue: self.queue) { [weak self] in
                        guard let self else { return }
                        self.splices.removeValue(forKey: circuit)
                        if self.circuits.removeValue(forKey: circuit) != nil { self.hub?.noteLocalPort(source.rawValue, open: false) }
                    }
                    self.splices[circuit] = splice
                    splice.start()
                case .failed, .cancelled, .waiting: self.drop(circuit)
                default: break
                }
            }
            local.start(queue: self.queue)
        }
        circuits[circuit]?.remote = dialing
    }

    private func drop(_ id: Data) {
        guard splices[id] == nil, let circuit = circuits.removeValue(forKey: id) else { return }
        circuit.local?.stateUpdateHandler = nil; circuit.local?.cancel(); circuit.remote?.cancel()
        if !closed { send(.openFailed, id) }
    }

    // MARK: Datagrams

    private func receive(_ data: Data, from source: RelayPeerAddress) {
        guard !closed, source == datagramTarget else { return }
        if let binding = ReverseDirectBinding(data) {
            guard binding.kind == .bindAck, binding.link == id, binding.counter <= bindCounter, binding.counter > acknowledged,
                  binding.verifies(key: key) else { return }
            acknowledged = binding.counter; unanswered = 0
            timer?.schedule(deadline: .now() + 3)
            return
        }
        localDatagramConnection()?.send(content: data, completion: .idempotent)
    }

    private func localDatagramConnection() -> NWConnection? {
        if let localDatagram { return localDatagram }
        guard let port = NWEndpoint.Port(rawValue: localPort) else { return nil }
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let local = NWConnection(host: "127.0.0.1", port: port, using: parameters)
        localDatagram = local
        local.stateUpdateHandler = { [weak self, weak local] state in
            guard let self, let local, self.localDatagram === local else { return }
            switch state {
            case .failed, .cancelled: self.localDatagram = nil
            default: break
            }
        }
        local.start(queue: queue)
        receiveLocalDatagram(local)
        return local
    }

    private func receiveLocalDatagram(_ local: NWConnection) {
        local.receiveMessage { [weak self, weak local] data, _, _, error in
            guard let self, let local, self.localDatagram === local, !self.closed else { return }
            if let data, !data.isEmpty, let socket = self.socket, let target = self.datagramTarget { _ = socket.send(data, to: target) }
            if error == nil { self.receiveLocalDatagram(local); return }
            // The desktop listener was not there yet; the next datagram from the viewer starts over.
            local.stateUpdateHandler = nil; local.cancel(); self.localDatagram = nil
        }
    }
}
