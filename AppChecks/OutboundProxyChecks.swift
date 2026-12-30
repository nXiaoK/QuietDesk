import CryptoKit
import Foundation
import Network
import Security

@main struct NativeProxyCheck {
    struct Fixture: Decodable {
        let proxy: String
        let port: UInt16
        let username: String
        let password: String
        let target: String
        let targetPort: UInt16
        let digest: Data?
    }

    static func main() throws {
        if CommandLine.arguments.contains("--fallback-policy") {
            try verifyFallbackPolicy()
            return
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: FileHandle.standardInput.readDataToEndOfFile())
        let proxy = try OutboundProxy(kind: OutboundProxy.Kind(rawValue: fixture.proxy)!, host: "127.0.0.1",
                                      port: fixture.port, username: fixture.username, password: fixture.password)
        let tls = fixture.digest.map { digest in
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, fixture.target)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, chain, finish in
                let trust = sec_trust_copy_ref(chain).takeRetainedValue()
                let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
                finish(leaf.map { Data(SHA256.hash(data: SecCertificateCopyData($0) as Data)) == digest } ?? false)
            }, .main)
            return tls
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let endpoint: NWEndpoint
        do { endpoint = try proxy.endpoint(for: fixture.target, port: NWEndpoint.Port(rawValue: fixture.targetPort)!, using: parameters) }
        catch { print("rejected-target"); return }
        let connection = NWConnection(to: endpoint, using: parameters)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: print("ready"); exit(0)
            case .failed(let error), .waiting(let error):
                if case .tls = error { print("tls-failure"); exit(0) }
                switch OutboundProxy.Failure(transportError: error) {
                case .authentication407: print("auth407"); exit(0)
                case .authentication: print("socks-auth"); exit(0)
                default: break
                }
                if case .failed = state { print("failed"); exit(0) }
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { print("unavailable"); exit(0) }
        dispatchMain()
    }

    private static func verifyFallbackPolicy() throws {
        let proxy = try OutboundProxy(kind: .connect, host: "127.0.0.1", port: 8080)
        OutboundProxyRouting.configure { scope in
            if scope == .relay { return proxy }
            throw OutboundProxy.Failure.configuration
        }
        precondition(!OutboundProxyRouting.allowsFallback(from: .relay, to: nil))
        precondition(OutboundProxyRouting.allowsFallback(from: .relay, to: .direct))
        OutboundProxyRouting.configure { $0 == .relay ? proxy : nil }
        precondition(!OutboundProxyRouting.allowsFallback(from: .relay, to: .direct))
        precondition(OutboundProxyRouting.allowsFallback(from: .direct, to: nil))
        print("mandatory proxy fallback preserves the configured scope and rejects unproxied alternatives")
    }
}
