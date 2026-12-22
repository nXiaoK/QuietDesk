import Darwin
import Foundation
import Network
import os
import QuietDeskCore

/// A test host binds TCP and UDP to the same number. Keep the actual TCP
/// listener running while reserving UDP, then release UDP at handoff.
final class MediaFixturePort: Sendable {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private let socketFD: OSAllocatedUnfairLock<Int32?>

    private init?(reserving port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw Failure("Could not reserve the fixture UDP socket (\(errno))") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            let error = errno
            close(fd)
            if error == EADDRINUSE { return nil }
            throw Failure("Could not reserve UDP port \(port) (\(error))")
        }
        socketFD = OSAllocatedUnfairLock(initialState: fd)
    }

    func releaseUDP() {
        socketFD.withLock { fd in
            if let socket = fd { close(socket); fd = nil }
        }
    }

    deinit { releaseUDP() }

    static func open<T>(reserveUDP: Bool = true, attempts: Int = 20, start: () throws -> (T, UInt16),
                        stop: (T) -> Void) throws -> (T, UInt16, MediaFixturePort?) {
        for _ in 0..<attempts {
            let (tcp, port) = try start()
            guard reserveUDP else { return (tcp, port, nil) }
            do {
                if let udp = try MediaFixturePort(reserving: port) { return (tcp, port, udp) }
            } catch {
                stop(tcp)
                throw error
            }
            stop(tcp)
        }
        throw Failure("No paired TCP/UDP fixture port available")
    }

    @discardableResult
    static func start(_ listener: NWListener, on queue: DispatchQueue, timeout: DispatchTimeInterval) throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        let status = OSAllocatedUnfairLock<NWListener.State?>(initialState: nil)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled:
                status.withLock { $0 = state }
                ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        let signaled = ready.wait(timeout: .now() + timeout) == .success
        listener.stateUpdateHandler = nil
        let state = status.withLock { $0 }
        guard signaled, case .ready = state, let port = listener.port else {
            listener.cancel()
            if case .failed(let error) = state { throw error }
            throw Failure(signaled ? "Loopback listener stopped before binding" : "Loopback listener timed out")
        }
        return port.rawValue
    }

    static func desktop(key: PairingKey, queue: DispatchQueue,
                        accept: @escaping (NWConnection, NWEndpoint.Port) -> Void) throws -> (NWListener, NWEndpoint.Port) {
        let bound = try listen(queue: queue, parameters: {
            try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
        }, accept: accept)
        bound.reservation.releaseUDP()
        return (bound.listener, bound.port)
    }

    static func listen(queue: DispatchQueue, timeout: DispatchTimeInterval = .seconds(8), attempts: Int = 20,
                       parameters: () throws -> NWParameters, accept: @escaping (NWConnection, NWEndpoint.Port) -> Void)
        throws -> (listener: NWListener, port: NWEndpoint.Port, reservation: MediaFixturePort) {
        let (listener, _, udp) = try open(attempts: attempts) {
            let options = try parameters()
            options.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: options)
            listener.newConnectionHandler = { [weak listener] connection in
                guard let port = listener?.port else { connection.cancel(); return }
                accept(connection, port)
            }
            return (listener, try start(listener, on: queue, timeout: timeout))
        } stop: { $0.cancel() }
        guard let port = listener.port, let udp else {
            listener.cancel()
            throw Failure("Loopback listener lost its port")
        }
        return (listener, port, udp)
    }
}
