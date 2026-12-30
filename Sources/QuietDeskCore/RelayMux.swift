import Foundation

struct RelayMuxScope: Equatable {
    let endpoint: RelayEndpoint
    let authorities: [Data]
    let certificate: RelayNodeCertificate?
    let leafPin: RelayLeafPin?
}

/// Advertisements are scoped to the exact TLS trust settings used to obtain them.
enum RelayMuxSupport {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var nodes: [(scope: RelayMuxScope, expires: DispatchTime)] = []

    static func contains(_ scope: RelayMuxScope) -> Bool {
        lock.withLock { nodes.contains { $0.scope == scope && $0.expires > .now() } }
    }
    static func remember(_ scope: RelayMuxScope) {
        lock.withLock {
            nodes.removeAll { $0.scope == scope || $0.expires <= .now() }
            if nodes.count >= 32 { nodes.removeFirst() }
            nodes.append((scope, .now() + 600))
        }
    }
    static func forget(_ scope: RelayMuxScope) { lock.withLock { nodes.removeAll { $0.scope == scope } } }
}

/// The session one host registration or viewer bridge shares among its requests. Confined to `queue`.
final class RelayMuxLink {
    private let scope: RelayMuxScope
    private let queue: DispatchQueue
    private let credential: RelayAccessCredential
    private let makeTransport: () throws -> RelayTLSChannel
    /// Bulk circuits get a session of their own so their loss recovery cannot stall signaling and control.
    private var session: RelayMuxSession?, bulkSession: RelayMuxSession?

    init(scope: RelayMuxScope, queue: DispatchQueue, credential: RelayAccessCredential,
         makeTransport: @escaping () throws -> RelayTLSChannel) {
        self.scope = scope; self.queue = queue; self.credential = credential; self.makeTransport = makeTransport
    }

    /// Negotiate on the transport that will carry the first stream. A hint grants no authority.
    func prepare(_ completion: @escaping (Result<RelayMessage, Error>) -> Void) {
        let created = RelayMuxSession(scope: scope, queue: queue, credential: credential, makeTransport: makeTransport)
        session = created
        created.onPrepared = completion
        created.connect()
    }

    /// A channel that behaves like a fresh connection to the node, or nil when the node offers no sessions.
    func channel(bulk: Bool = false) -> RelayTLSChannel? {
        var current = bulk ? bulkSession : session
        if current?.usable != true {
            guard RelayMuxSupport.contains(scope) else { return nil }
            let created = RelayMuxSession(scope: scope, queue: queue, credential: credential, makeTransport: makeTransport)
            current = created; created.connect()
            if bulk { bulkSession = created } else { session = created }
        }
        return current?.open().map { RelayTLSChannel(stream: $0, queue: queue) }
    }

    func networkChanged() { session?.networkChanged(); bulkSession?.networkChanged() }
    func close() { session?.close(); bulkSession?.close(); session = nil; bulkSession = nil }
}

/// Client side of a node's `mux1` session; mirrors relay/mux.go. Confined to `queue`.
final class RelayMuxSession {
    private enum Frame {
        static let open: UInt8 = 1, data: UInt8 = 2, ack: UInt8 = 3, close: UInt8 = 4, reset: UInt8 = 5
        static let ping: UInt8 = 6, pong: UInt8 = 7, sync: UInt8 = 8, syncEnd: UInt8 = 9
    }
    static let headerBytes = 7, frameBytes = 16 << 10, window = 256 << 10
    private static let maximumStreams = 64
    /// One transport write; RelayTLSChannel accepts at most 64 KiB at a time.
    private static let writeBytes = 65_536 - headerBytes - frameBytes
    /// The node keeps a session without a transport for its registration grace, 30 seconds by default.
    private static let resumeFor = 30.0, linger = 30.0

    private let scope: RelayMuxScope
    private let queue: DispatchQueue
    private let credential: RelayAccessCredential
    private let makeTransport: () throws -> RelayTLSChannel
    private var transport: RelayTLSChannel?
    private var identifier: String?
    private var secret: Data?
    private var attached = false, ready = false, writing = false, dead = false
    private var control = Data(), inbound = Data()
    private var streams: [UInt32: RelayMuxStream] = [:]
    private var lastID: UInt32 = 0, served: UInt32 = 0
    /// While resuming: the streams this side listed, then the offsets the node reported for them.
    private var listed: [UInt32] = []
    private var syncing: [UInt32: UInt64]?
    private var lastHeard = DispatchTime.now()
    private var timer: DispatchSourceTimer?
    private var resumeUntil: DispatchTime?
    private var idleSince: DispatchTime?
    private var backoff = 0.25
    private var attempt = UUID()

    var onPrepared: ((Result<RelayMessage, Error>) -> Void)?
    var usable: Bool { !dead }

    init(scope: RelayMuxScope, queue: DispatchQueue, credential: RelayAccessCredential,
         makeTransport: @escaping () throws -> RelayTLSChannel) {
        self.scope = scope; self.queue = queue; self.credential = credential; self.makeTransport = makeTransport
    }

    deinit { timer?.cancel(); transport?.close() }

    func open() -> RelayMuxStream? {
        guard !dead, streams.count < Self.maximumStreams, lastID < .max else { return nil }
        lastID += 1
        let stream = RelayMuxStream(id: lastID, session: self, queue: queue)
        streams[lastID] = stream
        queue.async { [weak self] in self?.flush() }
        return stream
    }

    func connect() {
        guard !dead, transport == nil else { return }
        attempt = UUID()
        let channel: RelayTLSChannel
        do { channel = try makeTransport() } catch { kill(error); return }
        transport = channel
        channel.onReady = { [weak self, weak channel] in
            guard let self, let channel, self.transport === channel else { return }
            let answered: (Result<RelayMessage, Error>) -> Void = { [weak self, weak channel] result in
                guard let self, let channel, self.transport === channel else { return }
                guard case .success(let reply) = result, reply.op == .muxReady else {
                    // A failed read also closes the channel; an answer that is not muxReady is a refusal.
                    if case .failure(let error) = result, (error as? RelayTransportError)?.retryable == true { return }
                    guard self.identifier == nil else { self.kill(); return }
                    RelayMuxSupport.forget(self.scope)
                    if self.onPrepared != nil {
                        switch result {
                        case .success(let reply): self.kill(reply.error ?? .invalid)
                        case .failure(let error): self.kill(error)
                        }
                        return
                    }
                    // A wrong access key ends the requests as it would on their own connections. Anything else,
                    // a refused ticket included, may only mean the node no longer offers sessions: the requests
                    // end like a lost connection and the retry asks the node directly.
                    if case .success(let reply) = result, reply.error == .unauthorized, !self.credential.usesTicket {
                        self.kill(RelayServiceError.unauthorized)
                    } else { self.kill() }
                    return
                }
                if self.identifier == nil {
                    guard let identifier = reply.session, let secret = reply.resume else { self.kill(); return }
                    if self.onPrepared != nil {
                        do { try self.credential.validateCapabilities(reply) }
                        catch { self.kill(error); return }
                        guard reply.capabilities?.contains("mux1") == true else { self.kill(RelayServiceError.unsupported); return }
                    }
                    self.identifier = identifier; self.secret = secret
                    self.attach(channel, resumed: false)
                    let prepared = self.onPrepared; self.onPrepared = nil
                    prepared?(.success(reply))
                } else {
                    self.attach(channel, resumed: true)
                }
            }
            if let identifier = self.identifier, let secret = self.secret {
                var request = RelayMessage(.mux); request.session = identifier; request.resume = secret
                channel.send(request); channel.readMessage(timeout: 5, completion: answered)
            } else {
                channel.request(RelayMessage(.mux), credential: self.credential, timeout: 5, completion: answered)
            }
        }
        channel.onClose = { [weak self, weak channel] error in
            guard let self, let channel else { return }; self.lost(channel, error)
        }
        channel.start()
    }

    private func attach(_ channel: RelayTLSChannel, resumed: Bool) {
        attached = true; ready = !resumed; writing = false
        resumeUntil = nil; backoff = 0.25; lastHeard = .now()
        control = Data(); inbound = Data(); syncing = nil
        if resumed {
            listed = streams.keys.sorted()
            for id in listed {
                guard let stream = streams[id] else { continue }
                // Being listed announces a stream whose open frame the old transport lost.
                stream.announced = true
                queueFrame(Frame.sync, id, stream.received)
            }
            queueFrame(Frame.syncEnd, 0)
            syncing = [:]
        }
        channel.receiveRaw { [weak self, weak channel] data in
            guard let self, let channel, self.transport === channel else { return }
            self.receive(data)
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer; timer.resume()
        flush()
    }

    private func tick() {
        guard attached else { return }
        if lastHeard + 12 < .now() { dropTransport(); return }
        // An unused session gives its connection back to the node; the link opens another when needed.
        if !streams.isEmpty { idleSince = nil } else if let since = idleSince {
            if since + Self.linger < .now() { kill(); return }
        } else { idleSince = .now() }
        queueFrame(Frame.ping, 0)
        for (id, stream) in streams where stream.closing.map({ $0 + Self.linger < .now() }) == true {
            queueFrame(Frame.reset, id); retire(id)
        }
        flush()
    }

    /// Checks the transport at once instead of waiting for keepalives to go unanswered.
    func networkChanged() {
        guard !dead else { return }
        if attached, let channel = transport {
            let sent = DispatchTime.now()
            queueFrame(Frame.ping, 0); flush()
            queue.asyncAfter(deadline: .now() + 3) { [weak self, weak channel] in
                guard let self, let channel, self.transport === channel, self.lastHeard < sent else { return }
                self.dropTransport()
            }
        } else if transport == nil, identifier != nil {
            connect()
        }
    }

    private func dropTransport() {
        guard let channel = transport else { return }
        channel.close()
        lost(channel)
    }

    private func lost(_ channel: RelayTLSChannel, _ error: Error? = nil) {
        guard transport === channel else { return }
        transport = nil; attached = false; ready = false; writing = false
        control = Data(); inbound = Data(); syncing = nil
        timer?.cancel(); timer = nil
        guard !dead else { return }
        // The node drops a session that holds no stream as soon as its transport is gone.
        // Before a session exists its requests fail as their own connections would, certificate and proxy errors included.
        guard identifier != nil else { kill(error); return }
        guard !streams.isEmpty else { kill(); return }
        let now = DispatchTime.now()
        guard let until = resumeUntil else {
            resumeUntil = now + Self.resumeFor
            connect(); return
        }
        guard now + backoff < until else { kill(); return }
        let token = attempt
        queue.asyncAfter(deadline: .now() + backoff) { [weak self] in
            guard let self, self.attempt == token else { return }; self.connect()
        }
        backoff = min(backoff * 2, 2)
    }

    private func kill(_ error: Error? = nil) {
        guard !dead else { return }
        dead = true; attempt = UUID()
        timer?.cancel(); timer = nil
        let channel = transport; transport = nil; attached = false; ready = false
        channel?.onClose = nil; channel?.close()
        for id in Array(streams.keys) { retire(id, error) }
        let prepared = onPrepared; onPrepared = nil
        prepared?(.failure(error ?? RelayTransportError.network))
    }

    /// Ends every stream now, so the node does not hold registrations and circuits for its grace.
    func close() {
        guard !dead else { return }
        guard attached, let channel = transport else { kill(); return }
        var farewell = control
        for id in streams.keys { farewell.append(Self.frame(Frame.reset, id)) }
        transport = nil; channel.onClose = nil
        kill()
        guard !farewell.isEmpty, farewell.count <= 65_536 else { channel.close(); return }
        channel.sendRaw(farewell) { _ in channel.close() }
        queue.asyncAfter(deadline: .now() + 2) { channel.close() }
    }

    private func retire(_ id: UInt32, _ error: Error? = nil) { streams.removeValue(forKey: id)?.finish(error) }

    private static func frame(_ kind: UInt8, _ id: UInt32, _ payload: Data = Data()) -> Data {
        var frame = Data([kind]); frame.put(id); frame.put(UInt16(payload.count)); frame.append(payload); return frame
    }

    private func queueFrame(_ kind: UInt8, _ id: UInt32, _ value: UInt64? = nil) {
        guard attached else { return }
        var payload = Data()
        if let value { payload.put(value) }
        control.append(Self.frame(kind, id, payload))
    }

    func acknowledge(_ id: UInt32, _ consumed: UInt64) { queueFrame(Frame.ack, id, consumed); flush() }

    func flush() {
        guard attached, !writing, let channel = transport else { return }
        var out = control; control = Data()
        if ready {
            // Start after the stream served last, so a busy stream cannot starve the others.
            let ids = streams.keys.sorted()
            let first = ids.firstIndex(where: { $0 > served }) ?? 0
            for id in ids[first...] + ids[..<first] {
                guard out.count <= Self.writeBytes, let stream = streams[id] else { break }
                if !stream.announced { stream.announced = true; out.append(Self.frame(Frame.open, id)) }
                var start = Int(stream.flushed - stream.acked)
                while start < stream.unacked.count, out.count <= Self.writeBytes {
                    let count = min(stream.unacked.count - start, Self.frameBytes)
                    out.append(Self.frame(Frame.data, id, stream.unacked.subdata(in: start..<start + count)))
                    start += count; served = id
                }
                stream.flushed = stream.acked + UInt64(start)
                if stream.closing != nil, !stream.closeFlushed, start == stream.unacked.count {
                    stream.closeFlushed = true
                    out.append(Self.frame(Frame.close, id))
                    if stream.remoteClosed { retire(id) }
                }
            }
        }
        guard !out.isEmpty else { return }
        writing = true
        channel.sendRaw(out) { [weak self, weak channel] sent in
            guard let self, let channel, self.transport === channel else { return }
            self.writing = false
            if sent { self.flush() }
        }
    }

    private func receive(_ data: Data) {
        lastHeard = .now()
        inbound.append(data)
        var offset = 0
        while inbound.count - offset >= Self.headerBytes {
            let header = inbound.subdata(in: offset..<offset + Self.headerBytes)
            let length = Int(header[5]) << 8 | Int(header[6])
            guard length <= Self.frameBytes else { kill(); return }
            guard inbound.count - offset >= Self.headerBytes + length else { break }
            let id = UInt32(header[1]) << 24 | UInt32(header[2]) << 16 | UInt32(header[3]) << 8 | UInt32(header[4])
            let payload = inbound.subdata(in: offset + Self.headerBytes..<offset + Self.headerBytes + length)
            offset += Self.headerBytes + length
            guard apply(header[0], id, payload) else { kill(); return }
            guard attached else { return }
        }
        inbound = inbound.subdata(in: offset..<inbound.count)
        flush()
    }

    /// Applies one frame; false means the node broke the protocol and the session ends.
    private func apply(_ kind: UInt8, _ id: UInt32, _ payload: Data) -> Bool {
        var value: UInt64 = 0
        switch kind {
        case Frame.ack, Frame.sync:
            guard payload.count == 8 else { return false }
            value = payload.reduce(0) { $0 << 8 | UInt64($1) }
        case Frame.data: break
        default: guard payload.isEmpty else { return false }
        }
        switch kind {
        case Frame.data:
            guard let stream = streams[id] else { return true }
            guard ready, !stream.remoteClosed, Int(stream.received - stream.consumed) + payload.count <= Self.window else { return false }
            stream.accept(payload)
        case Frame.ack:
            guard let stream = streams[id] else { return true }
            guard value >= stream.acked, value <= stream.flushed else { return false }
            stream.acknowledged(value)
        case Frame.close:
            guard let stream = streams[id] else { return true }
            stream.remoteClose()
            if stream.closeFlushed { retire(id) }
        case Frame.reset: retire(id)
        case Frame.ping: queueFrame(Frame.pong, 0)
        case Frame.pong: break
        case Frame.sync:
            guard var offsets = syncing, offsets.count < Self.maximumStreams else { return false }
            offsets[id] = value; syncing = offsets
        case Frame.syncEnd:
            guard let offsets = syncing else { return false }
            syncing = nil
            for id in listed {
                guard let stream = streams[id] else { continue }
                guard let received = offsets[id] else { retire(id); continue }
                guard received >= stream.acked, received <= stream.acked + UInt64(stream.unacked.count) else { return false }
                stream.flushed = received; stream.closeFlushed = false
                // Acknowledgements lost with the old transport would leave the node waiting.
                stream.ackSent = stream.consumed
                queueFrame(Frame.ack, id, stream.consumed)
            }
            listed = []; ready = true
        default: return false
        }
        return true
    }
}

/// One request's bytes within a session. Everything runs on the session's queue; completions are never called inline.
final class RelayMuxStream {
    let id: UInt32
    private weak var session: RelayMuxSession?
    private let queue: DispatchQueue
    var announced = false
    private(set) var unacked = Data()
    private(set) var acked: UInt64 = 0
    var flushed: UInt64 = 0
    private(set) var closing: DispatchTime?
    var closeFlushed = false
    private(set) var remoteClosed = false
    private(set) var received: UInt64 = 0
    private(set) var consumed: UInt64 = 0
    var ackSent: UInt64 = 0
    private var inbox: [Data] = []
    private var reader: (maximum: Int, complete: (Data?) -> Void)?
    private var writers: [(data: Data, complete: (Bool) -> Void)] = []
    private var finished = false, abandoned = false
    /// Why the session ended the stream, when the node gave a reason.
    private(set) var failure: Error?

    init(id: UInt32, session: RelayMuxSession, queue: DispatchQueue) {
        self.id = id; self.session = session; self.queue = queue
    }

    /// Completes with the next bytes, or nil once the stream has ended.
    func receive(maximumLength: Int, completion: @escaping (Data?) -> Void) {
        guard !abandoned, reader == nil, maximumLength > 0 else { queue.async { completion(nil) }; return }
        reader = (maximumLength, completion); deliver()
    }

    private func deliver() {
        guard let pending = reader else { return }
        if var part = inbox.first {
            if part.count > pending.maximum {
                inbox[0] = part.subdata(in: pending.maximum..<part.count)
                part = part.subdata(in: 0..<pending.maximum)
            } else {
                inbox.removeFirst()
            }
            reader = nil; credit(part.count)
            queue.async { pending.complete(part) }
        } else if remoteClosed || finished {
            reader = nil
            queue.async { pending.complete(nil) }
        }
    }

    private func credit(_ count: Int) {
        consumed += UInt64(count)
        guard !finished, !remoteClosed, consumed - ackSent >= UInt64(RelayMuxSession.window / 4) else { return }
        ackSent = consumed
        session?.acknowledge(id, consumed)
    }

    /// Completes once the bytes are in the stream's window; false when the stream no longer takes any.
    func send(_ data: Data, completion: @escaping (Bool) -> Void) {
        guard closing == nil, !finished, data.count <= RelayMuxSession.window else { queue.async { completion(false) }; return }
        writers.append((data, completion)); pump()
    }

    private func pump() {
        var moved = false
        while let next = writers.first, unacked.count + next.data.count <= RelayMuxSession.window {
            writers.removeFirst(); unacked.append(next.data); moved = true
            queue.async { next.complete(true) }
        }
        if moved { session?.flush() }
    }

    private func failWriters() {
        let pending = writers; writers.removeAll()
        for writer in pending { queue.async { writer.complete(false) } }
    }

    func cancel() {
        guard !abandoned else { return }
        abandoned = true; reader = nil; failWriters()
        let unread = inbox.reduce(0) { $0 + $1.count }
        inbox.removeAll(); credit(unread)
        if closing == nil { closing = .now() }
        session?.flush()
    }

    // MARK: Session side

    func accept(_ payload: Data) {
        received += UInt64(payload.count)
        // An empty frame occupies no window, so queueing it would be unbounded.
        guard !payload.isEmpty else { return }
        if abandoned { credit(payload.count) } else { inbox.append(payload); deliver() }
    }

    func acknowledged(_ total: UInt64) {
        unacked.removeSubrange(0..<Int(total - acked)); acked = total
        pump()
    }

    func remoteClose() {
        remoteClosed = true
        // The node stopped reading: answer its close and refuse what the application still writes.
        if closing == nil { closing = .now(); failWriters() }
        deliver()
    }

    /// The session let go of the stream; what was already received stays readable.
    func finish(_ error: Error? = nil) {
        finished = true; failure = error; failWriters(); deliver()
    }
}
