import Foundation
import Network
import QuietDeskCore

@MainActor
enum MacCollaborationTLS {
    @MainActor
    private final class State {
        let output = MacCollaborationChecks.SynthesizedOutput()
        lazy var collaboration = MacCollaboration(voice: MacCollaborationChecks.makeVoice(output))
        let tools = MacHostSessionTools(binding: .init(actorID: "synthetic Rust viewer", targetID: "synthetic Mac host"))
        let extensions = AppleSessionExtensions()
        var peer: Peer?
        var failed: Error?
        var beganTalk = false
        var endedTalk = false
        var drew = false

        func accept(_ connection: NWConnection) {
            let peer = Peer(connection: connection)
            self.peer = peer
            tools.register(in: extensions) { [weak peer] in peer?.send($0) }
            tools.onSnapshot = { [weak collaboration] in collaboration?.updateSnapshot($0) }
            collaboration.register(in: extensions) { [weak peer] message, completion in
                guard let peer else { completion?(false); return }
                peer.send(message, completion: completion)
            }
            extensions.beginHost(advertised: true)
            peer.onMessage = { [weak self] message in
                DispatchQueue.main.async { self?.receive(message) }
            }
            peer.start()
        }

        private func receive(_ message: Message) {
            do {
                let _ = try extensions.receive(message) { peer?.send($0) }
                switch message.kind {
                case .capabilityOffer:
                    collaboration.negotiated()
                    try tools.negotiated()
                    collaboration.annotationConsent = true
                    collaboration.listenConsent = true
                    tools.setPermissions([.view, .annotate, .talkToHost])
                    _ = collaboration.bindHost(.init(settings: .init(), width: 1920, height: 1080),
                                               stream: .init(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1))
                case .annotationUpdate:
                    if collaboration.remoteLayer.first?.first?.x == 2500, !drew {
                        drew = true
                        collaboration.draw([.init(id: 0, x: 4321, y: 8765)])
                    }
                case .talkControl:
                    if collaboration.voice.receiving { beganTalk = true }
                    if beganTalk, !collaboration.voice.receiving { endedTalk = true }
                default: break
                }
            } catch { failed = error }
        }
    }

    static func run(portFile: String) async throws {
        let model = State()
        let key = try PairingKey(code: String(repeating: "23", count: 32))
        let parameters = SecureTransport.parameters(key: key)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { model.accept(connection) }
        }
        listener.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready:
                    do {
                        guard let port = listener.port else { throw DeskError.invalid("Missing fixture port") }
                        try String(port.rawValue).write(toFile: portFile, atomically: true, encoding: .utf8)
                    } catch { model.failed = error }
                case .failed(let error): model.failed = error
                default: break
                }
            }
        }
        listener.start(queue: .main)
        defer {
            listener.cancel()
            model.extensions.end()
            model.peer?.close()
        }
        for _ in 0..<500 {
            if let failed = model.failed { throw failed }
            if model.drew, model.beganTalk, model.endedTalk, model.output.played > 0, model.output.stopped, model.collaboration.remoteLayer.isEmpty {
                print("Mac and Rust exchanged collaboration over loopback PSK TLS, including independent draw, clear, decoded Opus and stop")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw DeskError.invalid("Timed out waiting for Rust collaboration viewer")
    }
}
