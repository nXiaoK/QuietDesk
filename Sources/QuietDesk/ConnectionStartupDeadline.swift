import Foundation
import QuietDeskCore

/// A separate deadline can end connection setup even while a system API is not returning.
@MainActor
final class ConnectionStartupDeadline {
    private var task: Task<Void, Never>?
    private var generation = UUID()
    var isArmed: Bool { task != nil }

    func arm(after delay: Duration = .seconds(30), onTimeout: @escaping @MainActor () -> Void) {
        cancel()
        let token = generation
        task = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.task = nil
            onTimeout()
        }
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

/// Keep the startup retry budget separate from the reconnect backoff for an established desktop.
struct ViewerStartupRecovery {
    enum Action { case normal, offerCode, requestCode, stop }
    private var generation: UUID?
    private var earlyCloses = 0
    private var trustedHandshakeCloses = 0

    /// Validate the remote stream before accepting Hello or saving a target.
    /// Legacy decoders do not require the live settings restrictions.
    static func initialVideoState(_ hello: Hello) throws -> VideoStreamState {
        let state = VideoStreamState(settings: hello.settings, width: hello.width, height: hello.height)
        if hello.liveSettings == true { try state.validate() }
        return state
    }

    /// A direct connection may continue without verified relay support, but cannot switch to that relay.
    static func verifyRelay(_ hello: Hello, expectedID: UUID?, relayed: Bool) throws -> Bool {
        let verified = hello.relayTransportV1 == true && expectedID != nil && expectedID == hello.relayDeviceID
        guard !relayed || verified else {
            throw DeskError.invalid("中继目标标识不匹配或对端版本不支持，请检查设备标识并升级两端")
        }
        return verified
    }

    mutating func closed(generation: UUID, receivedHello: Bool, evidence: Peer.CloseEvidence,
                         trustedID: Bool, helloTimedOut: Bool = false, willRetry: Bool = true) -> Action {
        if self.generation != generation || receivedHello || (evidence == .other && !helloTimedOut) {
            self = Self()
            self.generation = generation
        }
        guard !receivedHello else { return .normal }
        // A live TLS connection can be silent except for pongs. Count the local
        // deadline together with early closes, never as a rejected credential.
        if helloTimedOut {
            trustedHandshakeCloses = 0
            earlyCloses += 1
            return earlyCloses >= 3 ? .stop : .normal
        }
        switch evidence {
        case .other:
            return .normal
        case .pairingRejected:
            return trustedID ? .requestCode : .normal
        case .closedBeforeReady, .closedAfterReady:
            // Older hosts can drop an unknown trusted prefix without sending a TLS alert.
            // A timeout or EOF after TLS is not evidence that the trusted ID needs replacing.
            earlyCloses += 1
            trustedHandshakeCloses = trustedID && evidence == .closedBeforeReady ? trustedHandshakeCloses + 1 : 0
            if trustedHandshakeCloses >= 3 { return .requestCode }
            // Manual retries start a new generation, so a silent legacy refusal
            // would otherwise leave no way to try a new code from this window.
            if trustedHandshakeCloses > 0 && !willRetry { return .offerCode }
            return earlyCloses >= 3 ? .stop : .normal
        }
    }
}
