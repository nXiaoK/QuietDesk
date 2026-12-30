import CryptoKit
import Foundation
import Network
import Security

// An end-to-end record layer for the negotiated in-process relay path. The
// node has the outer lease key, never these DTLS exporter keys. The wire
// nonce is QDM1 || sequence (network order), followed by ciphertext and tag.
// Each direction gets a different key. Never reset a counter on a path switch.
struct RelayMediaRecords {
    static let magic = Data("QDM1".utf8)
    static let maximumBytes = MediaFragment.maximumDatagramBytes + 1
    private let outbound, inbound: SymmetricKey
    private var sequence: UInt64 = 0
    private var replay = RelayReplayWindow()

    init?(exported: Data, host: Bool) {
        guard exported.count == 64 else { return nil }
        let viewerKey = SymmetricKey(data: exported.prefix(32))
        let hostKey = SymmetricKey(data: exported.suffix(32))
        outbound = host ? hostKey : viewerKey
        inbound = host ? viewerKey : hostKey
    }

    mutating func seal(_ bytes: Data) -> Data? {
        guard !bytes.isEmpty, bytes.count <= Self.maximumBytes + 1, sequence < UInt64.max else { return nil }
        sequence += 1
        var nonce = Data(capacity: 12)
        nonce.append(Self.magic)
        nonce.put(sequence)
        return try? ChaChaPoly.seal(bytes, using: outbound, nonce: ChaChaPoly.Nonce(data: nonce)).combined
    }

    mutating func open(_ packet: Data) -> Data? {
        guard (29...Self.maximumBytes + 29).contains(packet.count), packet.starts(with: Self.magic),
              let box = try? ChaChaPoly.SealedBox(combined: packet),
              let bytes = try? ChaChaPoly.open(box, using: inbound) else { return nil }
        // Advance the window only after authentication, including for probes.
        let number = packet.dropFirst(4).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return replay.accept(number) ? bytes : nil
    }
}

/// A single DTLS association can be attached to exactly one local relay lease.
/// Only encrypted records cross the queue boundary. The bridge never handles
/// cleartext, exported keys, or a callback for injecting unverified media.
public final class RelayMediaLink: @unchecked Sendable {
    let mediaPort: UInt16
    let bridgePort: UInt16
    private let queue: DispatchQueue
    private let receive: (Data) -> Void
    private let lock = NSLock()
    // Installed exactly once under lock, then read only on the pipe queue.
    private var sendOnPipe: ((Data, @escaping @Sendable (Bool) -> Void) -> Void)?
    private var counter: RelayPeerTrafficCounter?
    private var inbox: [Data] = []
    private var drainScheduled = false
    // Everything below is confined to the DTLS peer's serial queue.
    private var records: RelayMediaRecords
    private var pipeQueue: DispatchQueue?
    private var confirmed = false
    private var answers = 0

    init?(connection: NWConnection, host: Bool, queue: DispatchQueue, receive: @escaping (Data) -> Void) {
        guard let local = connection.currentPath?.localEndpoint,
              let mediaPort = RelayHostRegistration.loopbackPort(of: local),
              let bridgePort = RelayHostRegistration.loopbackPort(of: connection.endpoint),
              let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        let label = "EXPERIMENTAL-QuietDesk-relay-media-v1"
        guard let secret = label.withCString({ sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata,
                                                                                   label.utf8.count, $0, 64) }),
              let records = RelayMediaRecords(exported: Data(secret as DispatchData), host: host) else { return nil }
        self.mediaPort = mediaPort
        self.bridgePort = bridgePort
        self.queue = queue
        self.receive = receive
        self.records = records
    }

    func attach(on pipeQueue: DispatchQueue, counter: RelayPeerTrafficCounter,
                send: @escaping (Data, @escaping @Sendable (Bool) -> Void) -> Void) -> Bool {
        guard lock.withLock({
            guard sendOnPipe == nil else { return false }
            sendOnPipe = send
            return true
        }) else { return false }
        queue.async { [weak self] in
            self?.counter = counter
            self?.pipeQueue = pipeQueue
            self?.probe(remaining: 6)
        }
        return true
    }

    private func transmit(_ packet: Data, completion: @escaping @Sendable (Bool) -> Void) {
        guard let pipeQueue else { completion(false); return }
        pipeQueue.async { [weak self] in
            guard let send = self?.sendOnPipe else { completion(false); return }
            send(packet, completion)
        }
    }

    // Until the far end authenticates and answers a probe, keep using the
    // working system DTLS path, even if both ends advertised the capability.
    private func probe(remaining: Int) {
        guard !confirmed, remaining > 0, let packet = records.seal(Data([0])) else { return }
        transmit(packet) { _ in }
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.probe(remaining: remaining - 1) }
    }

    func send(_ payload: Data, completion: @escaping @Sendable (Bool) -> Void) -> Bool {
        guard confirmed else { return false }
        var plain = Data(capacity: 1 + payload.count)
        plain.append(2)
        plain.append(payload)
        guard let packet = records.seal(plain) else { return false }
        transmit(packet) { [weak self] success in
            self?.queue.async { [weak self] in
                if !success { self?.confirmed = false }
                completion(success)
            }
        }
        return true
    }

    func enqueue(_ packet: Data) {
        let shouldSchedule = lock.withLock { () -> Bool in
            guard inbox.count < 1024 else { return false }
            inbox.append(packet)
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        queue.async { [weak self] in self?.drainInbox() }
    }

    private func drainInbox() {
        let batch: [Data] = lock.withLock {
            let count = min(inbox.count, 64)
            let taken = Array(inbox.prefix(count))
            inbox.removeFirst(count)
            drainScheduled = !inbox.isEmpty
            return taken
        }
        for packet in batch {
            guard let body = records.open(packet) else { continue }
            switch body.first {
            case 0 where body.count == 1 && answers < 6:
                answers += 1
                if let reply = records.seal(Data([1])) { transmit(reply) { _ in } }
            case 1 where body.count == 1: confirmed = true
            case 2 where body.count > 1:
                counter?.recordInProcess()
                receive(Data(body.dropFirst()))
            default: break
            }
        }
        if lock.withLock({ drainScheduled }) {
            queue.async { [weak self] in self?.drainInbox() }
        }
    }
}
