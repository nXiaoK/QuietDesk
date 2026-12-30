import Foundation
import Network
import QuietDeskCore

/// Loopback-only counterpart to the Rust file-center interoperability check.
@main
struct WindowsFileCenterInterop {
    static func main() async throws {
        let args = CommandLine.arguments
        let credentialID = UUID(uuidString: args[2])!
        let key = try PairingKey(code: args[3])
        let credential = ApprovedConnectionCredential(id: credentialID, key: key, scope: .full)
        let folder = URL(fileURLWithPath: args[4], isDirectory: true).standardizedFileURL
        let data = Data((0..<140_000).map { UInt8($0 % 251) })
        if args[1] == "host" {
            try await host(folder: folder, key: key, credential: credential)
        } else {
            try await viewer(folder: folder, key: credential.pairingKey, port: UInt16(args[5])!, data: data)
        }
    }

    static func host(folder: URL, key: PairingKey, credential: ApprovedConnectionCredential) async throws {
        let files = FileTransferHost(scope: .directoryOnly(folder), approveDistribution: { request, reply in
            reply(request.itemCount == 1 ? folder.path : nil)
        })
        let parameters = try ConnectionApproval.serverParameters(legacyKey: key) { id in
            id == credential.id ? credential.pairingKey : nil
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            let peer = Peer(connection: connection, heartbeatInterval: 1)
            peer.onReady = { files.accept(peer) }
            peer.onClose = { [peer] _ in peer.onReady = nil }
            peer.start()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    print(listener.port!.rawValue)
                    fflush(stdout)
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "checks.files.windows"))
        }
        try await Task.sleep(for: .seconds(45))
        listener.cancel()
    }

    static func viewer(folder: URL, key: PairingKey, port: UInt16, data: Data) async throws {
        let file = folder.appendingPathComponent("mac-source.bin")
        try data.write(to: file)
        let scope = FileTransferAccessScope.directoryOnly(folder)
        let viewer = try FileTransferClient(host: "127.0.0.1", port: port, key: key, localScope: scope)
        _ = try await viewer.connect()
        let old = try await viewer.listDirectory("/large", paged: false)
        let full = try await viewer.listDirectory("/large")
        guard old.truncated, old.entries.count < 2100, !full.truncated, full.entries.count == 2100,
              full.entries.last?.name.hasSuffix("-2099") == true else {
            throw DeskError.invalid("Rust directory page negotiation or ordering failed")
        }
        _ = try await viewer.upload(id: UUID(), sourcePath: file.path, destinationDirectory: "/", relativePath: "mac-upload.bin",
                                    expectedSize: UInt64(data.count), expectedModifiedAt: nil)
        _ = try await viewer.download(id: UUID(), sourcePath: "/mac-upload.bin", destinationDirectory: folder.path,
                                      relativePath: "mac-download.bin", expectedSize: UInt64(data.count), expectedModifiedAt: nil)
        guard try Data(contentsOf: folder.appendingPathComponent("mac-download.bin")) == data else {
            throw DeskError.invalid("macOS received different bytes from Rust host")
        }
        await viewer.close()
        let distributor = try FileTransferClient(host: "127.0.0.1", port: port, key: key, localScope: scope, distribution: true)
        _ = try await distributor.connect()
        let destination = try await distributor.requestDistribution(destination: "/mapped", itemCount: 1)
        _ = try await distributor.upload(id: UUID(), sourcePath: file.path, destinationDirectory: destination,
                                         relativePath: "mac-distribution.bin", expectedSize: UInt64(data.count), expectedModifiedAt: nil)
        await distributor.close()
    }
}
