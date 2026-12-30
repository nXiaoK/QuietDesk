// Test-only QDP1 adapter. The clock, NAT bindings, loss and packet queue all
// belong to check-relay-peer-interop.py. Never open sockets or touch user state.
import Foundation
import QuietDeskCore

let side = UInt8(CommandLine.arguments[1])!
let enabled = CommandLine.arguments[2] == "on"
let generation = UInt8(CommandLine.arguments[3])!
let secret = MediaSession.peerAssistSecret(datagramKey: Data(repeating: 0x5a, count: 32),
                                           sessionID: UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000")!)
let peer = try RelayPeerAgent(side: side, leaseID: Data(repeating: generation, count: 16), secret: secret,
                              mode: enabled ? .automatic : .off, allowLoopback: true)
let frame = Data("frame".utf8)
while let line = readLine() {
    var fields = line.split(separator: " ").makeIterator()
    let now = Double(fields.next()!)! / 1000
    let candidate = UInt16(fields.next()!)!
    var actions = [RelayPeerAgent.Action]()
    if fields.next()! == "1" { actions += peer.networkChanged(now: now) }
    if candidate > 0 {
        actions += peer.updateCandidates([.init(kind: .srflx, address: "127.0.0.1", port: candidate)], now: now)
    }
    var received = 0
    for packet in fields {
        let parts = packet.split(separator: ":")
        let port = UInt16(parts[0])!
        let source = port == 0 ? nil : RelayPeerAddress(host: "127.0.0.1", port: port)
        let (payload, output) = peer.receive(Data(base64Encoded: String(parts[1]))!, from: source, now: now)
        if let payload {
            precondition(payload == frame)
            received += 1
        }
        actions += output
    }
    actions += peer.tick(now: now)
    if side == 1, let (packet, target) = peer.sealData(frame) { actions.append(.send(packet, target)) }
    var response = [String(peer.selected?.port ?? 0), String(received)]
    for action in actions {
        switch action {
        case .send(let packet, let target):
            response.append("\(target.port):\(packet.base64EncodedString())")
        case .sendViaRelay(let packet):
            response.append("0:\(packet.base64EncodedString())")
        case .state: break
        }
    }
    print(response.joined(separator: " "))
    fflush(stdout)
}
