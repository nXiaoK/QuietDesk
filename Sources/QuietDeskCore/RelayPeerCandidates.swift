import Foundation
import Network

public struct RelayPeerAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    var isPublicTarget: Bool {
        if let v4 = IPv4Address(host) {
            let ip = v4.rawValue
            return !v4.isPrivateLAN && !v4.isLoopback && ip[0] != 0 && ip[0] < 224 &&
                !(ip[0] == 100 && (64...127).contains(ip[1])) &&
                !(ip[0] == 198 && (18...19).contains(ip[1]))
        }
        guard let first = IPv6Address(host)?.rawValue.first else { return false }
        return first & 0xe0 == 0x20
    }

    static func text(v4 bytes: Data) -> String { bytes.map(String.init).joined(separator: ".") }

    static func text(v6 bytes: Data) -> String {
        var address = in6_addr()
        withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes.prefix(16)) }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil else { return "" }
        return String(cString: text)
    }

    init?(storage: sockaddr_storage) {
        var storage = storage
        switch Int32(storage.ss_family) {
        case AF_INET6:
            let address = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in6.self) }
            guard address.sin6_scope_id == 0 else { return nil }
            let bytes = withUnsafeBytes(of: address.sin6_addr) { Data($0) }
            let mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            host = mapped ? Self.text(v4: Data(bytes.suffix(4))) : Self.text(v6: bytes)
            port = UInt16(bigEndian: address.sin6_port)
        case AF_INET:
            let address = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in.self) }
            host = Self.text(v4: withUnsafeBytes(of: address.sin_addr) { Data($0) })
            port = UInt16(bigEndian: address.sin_port)
        default: return nil
        }
    }

    /// Dual-stack sockets reach IPv4 peers through IPv4-mapped IPv6 addresses.
    func withSocketAddress<Result>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result? {
        var bytes: Data
        if let v4 = IPv4Address(host) { bytes = Data(count: 10) + Data([0xff, 0xff]) + v4.rawValue }
        else if let v6 = IPv6Address(host), v6.interface == nil { bytes = v6.rawValue }
        else { return nil }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    }

    public static func isRoutable(_ address: RelayPeerAddress) -> Bool {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var zero: Int32 = 0
        _ = setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        return address.withSocketAddress { connect(descriptor, $0, $1) == 0 } ?? false
    }

    public static func selectResolved(_ candidates: [RelayPeerAddress], isRoutable: (RelayPeerAddress) -> Bool = Self.isRoutable) -> RelayPeerAddress? {
        guard !candidates.isEmpty else { return nil }
        let v4 = candidates.filter { IPv4Address($0.host) != nil }
        let v6 = candidates.filter { IPv4Address($0.host) == nil }
        if let routableV4 = v4.first(where: isRoutable) { return routableV4 }
        if let routableV6 = v6.first(where: isRoutable) { return routableV6 }
        return v4.first ?? candidates.first
    }

    /// Blocking resolution of the configured node; callers run it off their transport queue.
    static func resolve(host: String, port: UInt16) -> [RelayPeerAddress] {
        if let canonical = RelayCandidate.canonicalAddress(host, allowLoopback: true) { return [RelayPeerAddress(host: canonical, port: port)] }
        var hints = addrinfo(); hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_DGRAM; hints.ai_protocol = IPPROTO_UDP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var resolvedList: [RelayPeerAddress] = []
        for entry in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard let address = entry.pointee.ai_addr else { continue }
            var storage = sockaddr_storage()
            withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: UnsafeRawBufferPointer(start: address, count: Int(entry.pointee.ai_addrlen))) }
            if let resolved = RelayPeerAddress(storage: storage),
               let canonical = RelayCandidate.canonicalAddress(resolved.host, allowLoopback: true) {
                let candidate = RelayPeerAddress(host: canonical, port: port)
                if !resolvedList.contains(candidate) { resolvedList.append(candidate) }
            }
        }
        guard let preferred = selectResolved(resolvedList) else { return [] }
        let rest = resolvedList.filter { $0 != preferred }
        let prefersV4 = IPv4Address(preferred.host) != nil
        // Try the other family before additional records in the primary family.
        if let other = rest.first(where: { (IPv4Address($0.host) != nil) != prefersV4 }) {
            return [preferred, other] + rest.filter { $0 != other }
        }
        return [preferred] + rest
    }
}

extension IPv4Address {
    var isPrivateLAN: Bool {
        let bytes = rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    fileprivate var networkWord: UInt32 { rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
}

public enum NATType: Equatable, Sendable {
    case cone
    case linearSymmetric(step: Int)
    case randomSymmetric
    case blockedOrUnknown
}

public enum NATClassifier {
    public static let maxLinearStep = 16

    /// Observations are ordered from the primary relay endpoint to subsequent probes.
    public static func classify(mappedAddresses: [RelayPeerAddress]) -> NATType {
        let mappings = mappedAddresses.compactMap { address -> RelayPeerAddress? in
            guard address.port > 0, let host = RelayCandidate.canonicalAddress(address.host, allowLoopback: true) else { return nil }
            return RelayPeerAddress(host: host, port: address.port)
        }
        guard let first = mappings.first else { return .blockedOrUnknown }
        guard mappings.allSatisfy({ $0.host == first.host }) else { return .randomSymmetric }
        if mappings.allSatisfy({ $0.port == first.port }) { return .cone }

        let deltas = zip(mappings, mappings.dropFirst()).map { Int($0.1.port) - Int($0.0.port) }
        guard let firstDelta = deltas.first, let minimum = deltas.min(), let maximum = deltas.max(),
              minimum > 0, maximum <= maxLinearStep, maximum - minimum <= 2 else { return .randomSymmetric }
        return .linearSymmetric(step: firstDelta)
    }
}

public enum HolePunchingStrategy: Equatable, Sendable {
    case skipToRelay
    case directPunch
    case singleSidePortPrediction(step: Int)
    case dualLinearPortPrediction(localStep: Int, remoteStep: Int)
    case burstPortScan(window: Int)
}

public enum HolePunchingMatrix {
    // Two observations are a hint, not a NAT classification. At most one
    // existing prediction slot may try the signed delta outside the linear model.
    static let maximumObservedDelta = 128
    /// Compatibility API for callers classifying NAT pairs. Live checks use
    /// orderedPredictions and authenticated replies, never this strategy table.
    public static func strategy(local: NATType, remote: NATType) -> HolePunchingStrategy {
        switch (local, remote) {
        case (.blockedOrUnknown, _), (_, .blockedOrUnknown), (.randomSymmetric, .randomSymmetric):
            return .skipToRelay
        case (.cone, .cone):
            return .directPunch
        case (.cone, .linearSymmetric(let step)), (.linearSymmetric(let step), .cone):
            return .singleSidePortPrediction(step: max(1, step))
        case (.linearSymmetric(let localStep), .linearSymmetric(let remoteStep)):
            return .dualLinearPortPrediction(localStep: max(1, localStep), remoteStep: max(1, remoteStep))
        case (.randomSymmetric, _), (_, .randomSymmetric):
            return .burstPortScan(window: 6)
        }
    }

    public static func predictAddresses(base: RelayPeerAddress, remoteNAT: NATType, maxCount: Int = 4) -> [RelayPeerAddress] {
        guard maxCount > 0, base.port > 0,
              let host = RelayCandidate.canonicalAddress(base.host, allowLoopback: true) else { return [] }
        let port = Int(base.port)
        let ports: [Int]
        switch remoteNAT {
        case .linearSymmetric(let rawStep):
            let step = max(1, min(NATClassifier.maxLinearStep, rawStep))
            let firstOffset = max(1, (1024 - port + step - 1) / step)
            let lastOffset = min(maxCount, (Int(UInt16.max) - port) / step)
            guard firstOffset <= lastOffset else { return [] }
            ports = (firstOffset...lastOffset).map { port + step * $0 }
        case .randomSymmetric:
            ports = [1, -1, 2, -2, 3, -3].map { port + $0 }.filter { (1024...65_535).contains($0) }
        case .cone, .blockedOrUnknown:
            return []
        }
        return ports.prefix(maxCount).map { RelayPeerAddress(host: host, port: UInt16($0)) }
    }

    static func orderedPredictions(observed: [RelayPeerAddress], type: NATType) -> (first: RelayPeerAddress?, rest: [RelayPeerAddress]) {
        guard observed.count >= 2, let first = observed.first, let last = observed.last,
              observed.allSatisfy({ $0.host == first.host && $0.port >= 1024 }) else { return (nil, []) }
        var next = predictAddresses(base: last, remoteNAT: type).filter { !observed.contains($0) }
        if case .linearSymmetric = type, !next.isEmpty { return (next.removeFirst(), next) }
        guard observed.count == 2, !next.isEmpty, last.isPublicTarget else { return (nil, next) }
        let delta = Int(last.port) - Int(first.port)
        let predicted = Int(last.port) + delta
        guard delta != 0, abs(delta) <= maximumObservedDelta, (1024...65535).contains(predicted) else { return (nil, next) }
        let hint = RelayPeerAddress(host: last.host, port: UInt16(predicted))
        let remaining = next.count - 1
        return (hint, Array(next.filter { $0 != hint }.prefix(remaining)))
    }
}

public enum RelayPeerLocalCandidates {
    private static let ignoredPrefixes = ["awdl", "llw", "anpi", "ipsec", "gif", "stf", "xhc", "pktap"]

    struct IPv4Subnet {
        let address: UInt32
        let netmask: UInt32

        func contains(_ destination: IPv4Address) -> Bool {
            (destination.networkWord & netmask) == (address & netmask)
        }
    }

    struct InterfaceAddress {
        let name: String
        let address: String
        let tunnel: Bool
        var ipv4Subnet: IPv4Subnet?
    }

    public static func isUsableInterface(name: String, ipv4 bytes: Data) -> Bool {
        guard bytes.count == 4 else { return false }
        // Exclude proxy TUN Fake-IP benchmark range (198.18.0.0/15) and Class E reserved (240.0.0.0/4).
        if bytes[0] == 198 && (bytes[1] & 0xfe) == 18 { return false }
        if bytes[0] >= 240 { return false }
        let lower = name.lowercased()
        if ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        return true
    }

    public static func isUsableIPv6Interface(name: String, ipv6 bytes: Data) -> Bool {
        guard bytes.count == 16, let first = bytes.first, (first & 0xe0) == 0x20 else { return false }
        let lower = name.lowercased()
        return !lower.hasPrefix("utun") && !ignoredPrefixes.contains(where: { lower.hasPrefix($0) })
    }

    public static func interfacePriority(name: String, address: String, preferred: String?, tunnel: Bool) -> Int {
        if !tunnel && address == preferred { return 0 }
        let lower = name.lowercased()
        if !tunnel && lower.hasPrefix("en") { return 1 }
        if !tunnel { return 2 }
        return 3
    }

    /// Interface addresses another Mac on the same LAN or IPv6 internet can try. Loopback,
    /// link-local and multicast addresses are never reported.
    public static func gather(port: UInt16, interfacePorts: [String: UInt16] = [:],
                              limit: Int = RelayCandidate.maximumLocal) -> [RelayCandidate] {
        gather(port: port, interfacePorts: interfacePorts, limit: limit, interfaces: interfaces())
    }

    static func gather(port: UInt16, interfacePorts: [String: UInt16], limit: Int,
                       interfaces: [InterfaceAddress]) -> [RelayCandidate] {
        guard !interfaces.isEmpty else { return [] }
        return gather(port: port, interfacePorts: interfacePorts, limit: limit, interfaces: interfaces,
                      routedIPv4: routedIPv4(), preferredV6: preferredIPv6())
    }

    static func gather(port: UInt16, interfacePorts: [String: UInt16], limit: Int,
                       interfaces: [InterfaceAddress], routedIPv4: String?, preferredV6: String?) -> [RelayCandidate] {
        guard port > 0, limit > 0 else { return [] }
        let preferredV4 = preferredIPv4(routed: routedIPv4, interfaces: interfaces)
        var seen = Set<String>()
        func ordered(_ list: [InterfaceAddress], preferred: String?) -> [InterfaceAddress] {
            list.enumerated().map { entry in
                (entry.offset, entry.element, interfacePriority(name: entry.element.name, address: entry.element.address,
                                                               preferred: preferred, tunnel: entry.element.tunnel))
            }
            .sorted { ($0.2, $0.0) < ($1.2, $1.0) }
            .map { $0.1 }
            .filter { seen.insert($0.address).inserted }
        }
        let physicalIPv4 = ordered(interfaces.filter { !$0.tunnel && IPv4Address($0.address) != nil }, preferred: preferredV4)
        let globalIPv6 = ordered(interfaces.filter { !$0.tunnel && IPv4Address($0.address) == nil }, preferred: preferredV6)
        let tunnelIPv4 = ordered(interfaces.filter { $0.tunnel && IPv4Address($0.address) != nil }, preferred: nil)
        let orderedAddresses = Array(physicalIPv4.prefix(2)) + Array(globalIPv6.prefix(2)) +
            physicalIPv4.dropFirst(2) + globalIPv6.dropFirst(2) + tunnelIPv4
        let primary = orderedAddresses.map { entry in
            let boundPort = entry.tunnel ? 0 : interfacePorts[entry.name] ?? 0
            return RelayCandidate(kind: .host, address: entry.address, port: boundPort > 0 ? boundPort : port)
        }
        if limit <= RelayCandidate.maximumLocal { return Array(primary.prefix(limit)) }
        // Keep the primary candidates at the front, then advertise their unbound fallback ports.
        let first = primary.prefix(RelayCandidate.maximumLocal)
        let fallback = first.compactMap { candidate in
            candidate.port != port ? RelayCandidate(kind: .host, address: candidate.address, port: port) : nil
        }
        return Array((Array(first) + fallback + primary.dropFirst(first.count)).prefix(limit))
    }

    static func interfaces() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { pointer in
            let entry = pointer.pointee, flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let namePointer = entry.ifa_name, let address = entry.ifa_addr else { return nil }
            let name = String(cString: namePointer)
            let tunnel = flags & IFF_POINTOPOINT != 0 || name.lowercased().hasPrefix("utun")
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let ipv4Address = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let bytes = withUnsafeBytes(of: ipv4Address) { Data($0) }
                guard isUsableInterface(name: name, ipv4: bytes),
                      let canonical = RelayCandidate.canonicalAddress(RelayPeerAddress.text(v4: bytes), allowLoopback: false) else { return nil }
                var subnet: IPv4Subnet?
                if let mask = entry.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) {
                    let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    if netmask != 0 { subnet = IPv4Subnet(address: ipv4Address.s_addr, netmask: netmask) }
                }
                return InterfaceAddress(name: name, address: canonical, tunnel: tunnel, ipv4Subnet: subnet)
            case AF_INET6:
                let ipv6Address = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let bytes = withUnsafeBytes(of: ipv6Address.sin6_addr) { Data($0) }
                guard !tunnel, ipv6Address.sin6_scope_id == 0, isUsableIPv6Interface(name: name, ipv6: bytes),
                      let canonical = RelayCandidate.canonicalAddress(RelayPeerAddress.text(v6: bytes), allowLoopback: false) else { return nil }
                return InterfaceAddress(name: name, address: canonical, tunnel: false)
            default: return nil
            }
        }
    }

    private static func preferredIPv4(routed: String?, interfaces: [InterfaceAddress]) -> String? {
        let physical = interfaces.filter { !$0.tunnel }
        if let routed, physical.contains(where: { $0.address == routed }) { return routed }
        let privateLAN = physical.filter { IPv4Address($0.address)?.isPrivateLAN == true }
        return (privateLAN.first { $0.name.lowercased().hasPrefix("en") } ?? privateLAN.first)?.address
    }

    private static func routedIPv4() -> String? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(9).bigEndian
        remote.sin_addr.s_addr = inet_addr("192.0.2.1")
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        var storage = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard connected, withUnsafeMutablePointer(to: &storage, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) == 0 }
        }), let local = RelayPeerAddress(storage: storage) else { return nil }
        return RelayCandidate.canonicalAddress(local.host, allowLoopback: false)
    }

    // connect() on a UDP socket only consults the routing table, so this sends nothing. The chosen
    // source prefers a temporary privacy address over the stable one when the system uses them.
    private static func preferredIPv6() -> String? {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        let connected = RelayPeerAddress(host: "2001:db8::1", port: 9).withSocketAddress { connect(descriptor, $0, $1) == 0 } ?? false
        var storage = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard connected, withUnsafeMutablePointer(to: &storage, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) == 0 }
        }), let local = RelayPeerAddress(storage: storage), let v6 = IPv6Address(local.host), !v6.isIPv4Mapped,
              v6.rawValue.first.map({ $0 & 0xe0 == 0x20 }) == true else { return nil }
        return RelayCandidate.canonicalAddress(local.host, allowLoopback: false)
    }
}
