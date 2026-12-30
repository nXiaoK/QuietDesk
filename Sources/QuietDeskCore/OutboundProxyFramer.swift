import Foundation
import Network

// This is the lowest application protocol. TCP only dials the proxy, and TLS starts
// after CONNECT succeeds. Network.framework's built-in proxy can bypass host-local addresses.
final class OutboundProxyFramer: NWProtocolFramerImplementation {
    static let label = "quietdesk-outbound-proxy"
    static let definition = NWProtocolFramer.Definition(implementation: OutboundProxyFramer.self)
    private static let maxHTTPHeader = 8_192

    private struct Handshake {
        let kind: OutboundProxy.Kind
        let opening: Data
        let authentication: Data?
        let connect: Data
    }

    private enum Phase {
        case http, socksMethod, socksAuthentication, socksReply
        case socksReplyTail(Int)
    }
    private let handshake: Handshake?
    private var phase: Phase = .http
    private var input = Data()

    static func options(proxy: OutboundProxy, host: NWEndpoint.Host, name: String, port: UInt16) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        let auth = !proxy.username.isEmpty
        switch proxy.kind {
        case .connect:
            let authority: String
            if case .ipv6 = host { authority = "[\(name)]:\(port)" }
            else { authority = "\(name):\(port)" }
            var request = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
            if auth {
                let token = Data("\(proxy.username):\(proxy.password)".utf8).base64EncodedString()
                request += "Proxy-Authorization: Basic \(token)\r\n"
            }
            options["handshake"] = Handshake(kind: .connect, opening: Data((request + "\r\n").utf8), authentication: nil, connect: Data())
        case .socks5:
            let credentials = auth ? Data([1, UInt8(proxy.username.utf8.count)] + Array(proxy.username.utf8)
                + [UInt8(proxy.password.utf8.count)] + Array(proxy.password.utf8)) : nil
            var request = Data([5, 1, 0])
            switch host {
            case .ipv4(let address): request.append(1); request.append(address.rawValue)
            case .ipv6(let address): request.append(4); request.append(address.rawValue)
            default: request.append(contentsOf: [3, UInt8(name.utf8.count)]); request.append(contentsOf: name.utf8)
            }
            request.append(UInt8(port >> 8))
            request.append(UInt8(truncatingIfNeeded: port))
            options["handshake"] = Handshake(kind: .socks5, opening: Data([5, 1, auth ? 2 : 0]), authentication: credentials, connect: request)
        }
        return options
    }

    init(framer: NWProtocolFramer.Instance) {
        handshake = framer.options["handshake"] as? Handshake
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        guard let handshake else { framer.markFailed(error: .posix(.EINVAL)); return .willMarkReady }
        phase = handshake.kind == .connect ? .http : .socksMethod
        framer.writeOutput(data: handshake.opening)
        return .willMarkReady
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ code: POSIXErrorCode = .EPROTO) -> Int {
        framer.markFailed(error: .posix(code))
        return 0
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard let handshake else { return fail(framer) }
        switch phase {
        case .http:
            var complete = false
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: Self.maxHTTPHeader) { buffer, _ in
                guard let buffer else { return 0 }
                for (index, byte) in buffer.enumerated() {
                    input.append(byte)
                    if input.suffix(4).elementsEqual([13, 10, 13, 10]) {
                        complete = true
                        return index + 1
                    }
                    if input.count == Self.maxHTTPHeader { return index + 1 }
                }
                return buffer.count
            }
            guard complete else { return input.count == Self.maxHTTPHeader ? fail(framer) : 1 }
            guard let firstLine = input.range(of: Data([13, 10])) else { return fail(framer) }
            let statusLine = String(decoding: input[..<firstLine.lowerBound], as: UTF8.self).split(separator: " ", maxSplits: 2)
            guard statusLine.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(statusLine[0]),
                  statusLine[1].count == 3, let status = Int(statusLine[1]) else { return fail(framer) }
            input.removeAll()
            if status == 407 { return fail(framer, .ENEEDAUTH) }
            guard (200..<300).contains(status) else { return fail(framer) }
        case .socksMethod:
            guard let reply = read(framer, length: 2) else { return 1 }
            guard reply[0] == 5, reply[1] == (handshake.authentication == nil ? 0 : 2) else { return fail(framer, .EAUTH) }
            if let authentication = handshake.authentication {
                phase = .socksAuthentication
                framer.writeOutput(data: authentication)
            } else {
                phase = .socksReply
                framer.writeOutput(data: handshake.connect)
            }
            return 1
        case .socksAuthentication:
            guard let reply = read(framer, length: 2) else { return 1 }
            guard reply == [1, 0] else { return fail(framer, .EAUTH) }
            phase = .socksReply
            framer.writeOutput(data: handshake.connect)
            return 1
        case .socksReply:
            guard let header = read(framer, length: 5) else { return 1 }
            guard header[0] == 5, header[1] == 0, header[2] == 0 else { return fail(framer) }
            let remaining: Int
            switch header[3] {
            case 1: remaining = 5
            case 3: remaining = Int(header[4]) + 2
            case 4: remaining = 17
            default: return fail(framer)
            }
            phase = .socksReplyTail(remaining)
            guard read(framer, length: remaining) != nil else { return 1 }
        case .socksReplyTail(let remaining):
            guard read(framer, length: remaining) != nil else { return 1 }
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
        return 0
    }

    private func read(_ framer: NWProtocolFramer.Instance, length: Int) -> [UInt8]? {
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: length - input.count) { buffer, _ in
            guard let buffer else { return 0 }
            input.append(contentsOf: buffer)
            return buffer.count
        }
        guard input.count == length else { return nil }
        defer { input.removeAll(keepingCapacity: true) }
        return Array(input)
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        framer.markFailed(error: .posix(.EPROTO))
    }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
