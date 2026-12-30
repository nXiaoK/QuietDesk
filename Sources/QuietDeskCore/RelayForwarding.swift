import Foundation
import Network

// A single service tunnel carries one unmodified desktop TCP connection.
final class RelayTCPForwarder {
    var onLocalReady: ((NWConnection) -> Void)?
    var onForwarding: (() -> Void)?
    var onClose: ((Error) -> Void)?
    private let local: NWConnection
    private let channel: RelayTLSChannel
    private let request: RelayMessage
    private let credential: RelayAccessCredential
    private var localReady = false
    private var remoteReady = false
    private var forwarding = false
    var hasForwarded: Bool { forwarding }
    private var closed = false

    init(local: NWConnection, channel: RelayTLSChannel, request: RelayMessage, credential: RelayAccessCredential) {
        self.local = local; self.channel = channel; self.request = request; self.credential = credential
    }

    func start() {
        local.pathUpdateHandler = { [weak self] _ in
            guard let self, self.localReady, !self.closed else { return }
            self.onLocalReady?(self.local)
        }
        local.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready: self.localReady = true; self.onLocalReady?(self.local); self.forwardIfReady()
            case .failed, .cancelled: self.finish(RelayTransportError.network)
            default: break
            }
        }
        channel.onReady = { [weak self] in
            guard let self, !self.closed else { return }
            self.channel.request(self.request, credential: self.credential, timeout: 12) { [weak self] result in
                guard let self, !self.closed else { return }
                switch result {
                case .success(let message):
                    if message.op == .error { self.finish(message.error ?? .invalid) }
                    else if message.op == .ready { self.remoteReady = true; self.forwardIfReady() }
                    else { self.finish(RelayServiceError.invalid) }
                case .failure(let error): self.finish(error)
                }
            }
        }
        channel.onClose = { [weak self] error in self?.finish(error) }
        local.start(queue: channel.queue); channel.start()
        channel.queue.asyncAfter(deadline: .now() + 25) { [weak self] in
            guard let self, !self.forwarding, !self.closed else { return }
            self.finish(RelayTransportError.timeout)
        }
    }

    private func forwardIfReady() {
        guard localReady, remoteReady, !forwarding, !closed else { return }
        onLocalReady?(local)
        forwarding = true
        onForwarding?()
        channel.forward(to: local)
    }

    func close() { finish(RelayTransportError.cancelled) }

    private func finish(_ error: Error) {
        guard !closed else { return }
        closed = true
        let callback = onClose; onClose = nil; onLocalReady = nil; onForwarding = nil
        callback?(error)
        local.pathUpdateHandler = nil; local.stateUpdateHandler = nil; local.cancel(); channel.close()
    }

    deinit { local.cancel(); channel.close() }
}
