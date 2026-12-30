import Foundation
import Network

/// A non-blocking dual-stack UDP socket, optionally scoped to a local interface.
final class RelayPeerSocket {
    enum SendResult {
        case sent, dropped, localNetworkBlocked, failed
        var isFailure: Bool { self == .failed || self == .localNetworkBlocked }
    }
    var onPacket: ((Data, RelayPeerAddress) -> Void)?
    let port: UInt16
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private var buffer = [UInt8](repeating: 0, count: 2048)
    private var closed = false

    private enum InterfaceBindingError: Error { case ipv4OptionUnsupported }

    convenience init(queue: DispatchQueue, boundInterfaceIndex: UInt32? = nil) throws {
        try self.init(queue: queue, boundInterfaceIndex: boundInterfaceIndex, useIPv6BindingOptionOnly: false)
    }

    /// Binds one fixed local port, as a port-forwarded listener needs; fails while another socket holds it.
    convenience init(queue: DispatchQueue, localPort: UInt16) throws {
        try self.init(queue: queue, boundInterfaceIndex: nil, useIPv6BindingOptionOnly: false, localPort: localPort)
    }

    static func bound(to index: UInt32, queue: DispatchQueue) throws -> RelayPeerSocket {
        do {
            return try RelayPeerSocket(queue: queue, boundInterfaceIndex: index)
        } catch InterfaceBindingError.ipv4OptionUnsupported {
            // Darwin's IPv6 option sets the shared PCB interface for IPv6 and mapped IPv4.
            return try RelayPeerSocket(queue: queue, boundInterfaceIndex: index, useIPv6BindingOptionOnly: true)
        }
    }

    private init(queue: DispatchQueue, boundInterfaceIndex: UInt32?, useIPv6BindingOptionOnly: Bool, localPort: UInt16 = 0) throws {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw RelayTransportError.network }
        func option(_ level: Int32, _ name: Int32, _ value: Int32) -> Bool {
            var value = value
            return setsockopt(descriptor, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        address.sin6_port = localPort.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let bound = option(IPPROTO_IPV6, IPV6_V6ONLY, 0) && option(SOL_SOCKET, SO_NOSIGPIPE, 1) &&
            withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            } && fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0
        guard bound else { Darwin.close(descriptor); throw RelayTransportError.network }
        if let boundInterfaceIndex, boundInterfaceIndex > 0 {
            let index = Int32(bitPattern: boundInterfaceIndex)
            guard option(IPPROTO_IPV6, IPV6_BOUND_IF, index) else {
                Darwin.close(descriptor)
                throw RelayTransportError.network
            }
            if !useIPv6BindingOptionOnly, !option(IPPROTO_IP, IP_BOUND_IF, index) {
                let error = errno
                Darwin.close(descriptor)
                if error == EINVAL { throw InterfaceBindingError.ipv4OptionUnsupported }
                throw RelayTransportError.network
            }
        }
        // Video bursts are much larger than the default UDP buffers; a smaller system limit only means more drops.
        if !option(SOL_SOCKET, SO_RCVBUF, 4 << 20) { _ = option(SOL_SOCKET, SO_RCVBUF, 2 << 20) }
        if !option(SOL_SOCKET, SO_SNDBUF, 4 << 20) { _ = option(SOL_SOCKET, SO_SNDBUF, 2 << 20) }
        // The punched path carries the same interactive video as the relayed one.
        _ = option(SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_VI)
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin6_port)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    private func drain() {
        for _ in 0..<256 where !closed {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &storage) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, bytes.baseAddress, bytes.count, 0, $0, &length) }
                }
            }
            guard count >= 0 else { return }
            guard let from = RelayPeerAddress(storage: storage) else { continue }
            onPacket?(Data(buffer[0..<count]), from)
        }
    }

    func send(_ data: Data, to destination: RelayPeerAddress) -> SendResult {
        guard !closed else { return .failed }
        var written: Int?
        var error: Int32 = 0
        for attempt in 0..<2 {
            written = data.withUnsafeBytes { bytes in
                destination.withSocketAddress { sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, $1) }
            }
            guard let current = written else { return .failed }
            if current == data.count { return .sent }
            guard current < 0 else { return .failed }
            error = errno
            if error == EINTR { continue }
            if attempt == 0 && error == ENOBUFS {
                sched_yield()
                continue
            }
            break
        }
        if error == EAGAIN || error == EWOULDBLOCK || error == ENOBUFS { return .dropped }
        if error == EPERM || error == EACCES || error == EHOSTUNREACH,
           IPv4Address(destination.host)?.isPrivateLAN == true { return .localNetworkBlocked }
        return .failed
    }

    func close() {
        guard !closed else { return }
        closed = true; onPacket = nil; source.cancel()
    }

    /// Closes and reports once the descriptor is gone and its port can be bound again.
    func close(then released: @escaping @Sendable () -> Void) {
        guard !closed else { released(); return }
        let descriptor = descriptor
        source.setCancelHandler { Darwin.close(descriptor); released() }
        close()
    }

    deinit { close() }
}
