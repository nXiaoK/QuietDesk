import CryptoKit
import Darwin
import Foundation
import Network
import QuietDeskCore
import Security

func runFileTransferProtocolChecks() {
    run("File transfer frames preserve message IDs and reject oversized or unsafe inputs") {
        let id = UUID()
        let bytes = Data([0x02, 0xc8, 0x01])
        let frame = FileTransferDataFrame(transferID: id, offset: 0x0102030405060708, bytes: bytes)
        let message = try frame.message()
        try check(message.kind.rawValue == 50 && MessageKind.fileControl.rawValue == 49 && MessageKind.hostUpdateRestart.rawValue == 48,
                  "Dedicated message IDs changed existing IDs")
        try check(Array(message.payload.dropFirst(16).prefix(8)) == [1, 2, 3, 4, 5, 6, 7, 8], "Offset is not big endian")
        try check(try FileTransferDataFrame.read(message) == frame, "Binary frame did not round trip")
        let control = FileTransferControl.listDirectory(requestID: id, path: "")
        try check(try FileTransferControl.read(control.message(), fromClient: true) == control, "Control frame did not round trip")
        try rejects("Decoded oversized request") {
            _ = try FileTransferControl.read(.init(.fileControl, Data(repeating: 32, count: 4097)), fromClient: true)
        }
        try rejects("Decoded oversized response") {
            _ = try FileTransferControl.read(.init(.fileControl, Data(count: 384 * 1024 + 1)), fromClient: false)
        }
        try rejects("Decoded oversized data frame") {
            _ = try FileTransferDataFrame.read(.init(.fileData, Data(count: 24 + 256 * 1024 + 1)))
        }
        try rejects("Decoded empty data chunk") {
            _ = try FileTransferDataFrame.read(.init(.fileData, Data(count: 24)))
        }
        for name in ["", ".", "..", "A/B", "A\\B", "A:B", "A\0B", "A\u{202E}B", "A\nB",
                     String(repeating: "文", count: 86), "hidden.qdpart"] {
            try rejects("Accepted an invalid file name") { try FileTransferPath.validateName(name) }
        }
        try rejects("Accepted a traversal path") { _ = try FileTransferPath.appending("/Users/test", relativePath: "a/../b") }
        try rejects("Accepted the virtual root as a write destination") { _ = try FileTransferPath.appending("", relativePath: "file") }
    }

    run("File transfer ALPN negotiates with the derived PSK and preserves desktop and mapping handshakes") {
        let key = try PairingKey.generate()
        let guest = ApprovedConnectionCredential(id: UUID(), key: try PairingKey.generate())
        try rejects("An approved desktop key requested standalone files") {
            _ = try MediaSecureTransport.tlsParameters(key: guest.pairingKey, roles: [.control, .fileTransfer])
        }
        let files = try MediaSecureTransport.tlsParameters(key: key, roles: [.fileTransfer])
        try check(files.serviceClass == .background && MediaChannelRole.fileTransfer.applicationProtocol == "quietdesk-files/1",
                  "File transfer lost its background ALPN")
        let identities = Box<[MediaChannelRole: Bool]>([:])
        let notified = DispatchSemaphore(value: 0)
        let listener = try FileCheckListener(parameters: ConnectionApproval.serverParameters(legacyKey: key, lookup: {
            $0 == guest.id ? guest.key : nil
        })) { connection, peer in
            if let role = MediaSecureTransport.negotiatedRole(on: connection) {
                identities.update { $0[role] = ConnectionApproval.authenticatedKey(on: connection) != nil }
                notified.signal()
            }
            peer.onReady = nil
        }
        defer { listener.stop() }
        for role in [MediaChannelRole.control, .portMapping, .fileTransfer] {
            let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [role])
            try check(try testFileHandshake(parameters, port: listener.port) == role, "Wrong ALPN for \(role)")
            try wait(notified, seconds: 3, "Host did not observe the TLS role")
        }
        try check(identities.read() == [.control: true, .portMapping: false, .fileTransfer: false],
                  "Standalone PSK was confused with the desktop identity")

        let identity = Data("quietdesk-files-v1".utf8)
        let derived = Data(HMAC<SHA256>.authenticationCode(for: identity, using: SymmetricKey(data: key.data)))
        let isolated = try FileCheckListener(parameters: rawFileTLS(derived, identity: identity)) { _, _ in }
        defer { isolated.stop() }
        try check(try testFileHandshake(files, port: isolated.port) == .fileTransfer, "File client used an unexpected PSK or identity")
        let wrong = try MediaSecureTransport.tlsParameters(key: PairingKey.generate(), roles: [.fileTransfer])
        try check(try testFileHandshake(wrong, port: listener.port) == nil, "Wrong pairing key negotiated file transfer")
        try check(try testFileHandshake(rawFileTLS(key.data, identity: identity), port: listener.port) == nil,
                  "Raw pairing code was accepted with the standalone identity")
        let mappingIdentity = Data("quietdesk-mapping-v1".utf8)
        let mapping = Data(HMAC<SHA256>.authenticationCode(for: mappingIdentity, using: SymmetricKey(data: key.data)))
        try check(try testFileHandshake(rawFileTLS(mapping, identity: mappingIdentity), port: listener.port) == nil,
                  "Port mapping PSK was accepted on the file ALPN")
        try check(try testFileHandshake(rawFileTLS(derived, identity: identity, role: .control), port: listener.port) == nil,
                  "File PSK was accepted on the desktop ALPN")
        let approved = SecureTransport.parameters(key: guest.pairingKey)
        guard let tls = approved.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options else {
            throw CheckFailure("Approved route did not include TLS")
        }
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, MediaChannelRole.fileTransfer.applicationProtocol)
        try check(try testFileHandshake(approved, port: listener.port) != .fileTransfer,
                  "The trusted ingress negotiated a standalone ALPN")
    }

    run("File transfer loopback browses and creates folders, transfers trees and preserves collision targets") {
        try fileAsyncCheck { fixture in
            let local = fixture.local
            let remote = fixture.remote
            let client = fixture.client
            let welcome = try await client.connect()
            try check(welcome.hostName == "File fixture" && welcome.scopeTitle == "仅限接收文件目录", "Welcome metadata mismatch")
            let root = try await client.listDirectory("")
            try check(root.isVirtualRoot && root.displayName == "此电脑" && root.entries.map(\.path) == [remote.path],
                      "Virtual root escaped the selected directory")
            let rootListing = try await client.listDirectory(remote.path)
            try check(rootListing.entries.isEmpty && rootListing.parentPath == "", "Invalid root listing")
            let folder = try await client.createDirectory(parentPath: remote.path, name: "测试资料")
            try check(folder.kind == .directory && FileManager.default.fileExists(atPath: folder.path), "Directory was not created")

            let contents = Data([1, 8, 22, 3])
            let original = local.appendingPathComponent("report.txt")
            try contents.write(to: original)
            let destination = URL(fileURLWithPath: folder.path)
            let existing = destination.appendingPathComponent("report.txt")
            try Data("keep".utf8).write(to: existing)
            let uploaded = try await client.upload(id: UUID(), sourcePath: original.path, destinationDirectory: folder.path,
                                                    relativePath: "report.txt", expectedSize: 4, expectedModifiedAt: nil)
            try check(uploaded.finalPath.hasSuffix("report (2).txt") && uploaded.bytes == 4, "Collision did not get a unique name")
            try check(try Data(contentsOf: existing) == Data("keep".utf8), "Existing file was overwritten")
            let fetched = try await client.download(id: UUID(), sourcePath: uploaded.finalPath, destinationDirectory: local.path,
                                                     relativePath: "fetched.txt", expectedSize: 4, expectedModifiedAt: nil)
            try check(try Data(contentsOf: URL(fileURLWithPath: fetched.finalPath)) == contents, "Single file bytes differ")

            try await client.ensureDirectory(parentPath: folder.path, name: "nested")
            let paths = ["nested/empty", "nested/deeper"]
            for path in paths {
                let absolute = try FileTransferPath.appending(folder.path, relativePath: path)
                try await client.ensureDirectory(parentPath: (absolute as NSString).deletingLastPathComponent,
                                                 name: (absolute as NSString).lastPathComponent)
            }
            let zero = local.appendingPathComponent("zero")
            try Data().write(to: zero)
            _ = try await client.upload(id: UUID(), sourcePath: zero.path, destinationDirectory: folder.path,
                                        relativePath: "nested/deeper/zero", expectedSize: 0, expectedModifiedAt: nil)
            _ = try await client.upload(id: UUID(), sourcePath: original.path, destinationDirectory: folder.path,
                                        relativePath: "nested/deeper/data", expectedSize: 4, expectedModifiedAt: nil)
            let fullPath = destination.appendingPathComponent("nested").path
            let manifest = try await client.statTree(fullPath)
            try check(manifest.entries.map(\.relativePath) == ["", "deeper", "deeper/data", "deeper/zero", "empty"],
                      "Recursive manifest omitted structural entries")
            let files = FileTransferFileSystem(scope: .directoryOnly(local))
            for entry in manifest.entries {
                let relative = entry.relativePath.isEmpty ? "received" : "received/" + entry.relativePath
                let path = local.appendingPathComponent(relative).path
                if entry.isDirectory {
                    try files.ensureDirectory(parentPath: (path as NSString).deletingLastPathComponent,
                                              name: (path as NSString).lastPathComponent)
                } else {
                    _ = try await client.download(id: UUID(), sourcePath: fullPath + "/" + entry.relativePath,
                        destinationDirectory: local.path, relativePath: relative, expectedSize: entry.size,
                        expectedModifiedAt: entry.modifiedAt)
                }
            }
            try check(try Data(contentsOf: local.appendingPathComponent("received/deeper/data")) == contents,
                      "Downloaded nested bytes differ")
            try check(FileManager.default.fileExists(atPath: local.appendingPathComponent("received/empty").path),
                      "Empty directories did not survive")
        }
    }

    run("File transfer scope rejects symlink and traversal for every operation and enforces capacity") {
        try fileAsyncCheck(capacity: { _ in 16 * 1024 * 1024 }) { fixture in
            let client = fixture.client
            _ = try await client.connect()
            let source = fixture.local.appendingPathComponent("outside")
            let link = fixture.remote.appendingPathComponent("link")
            try Data([27]).write(to: source)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.local)
            let outsideFile = link.appendingPathComponent("outside").path
            let fifo = fixture.remote.appendingPathComponent("special").path
            try check(mkfifo(fifo, 0o600) == 0, "Could not create FIFO fixture")
            let listing = try await client.listDirectory(fixture.remote.path)
            try check(listing.entries.isEmpty, "Listed a symlink or FIFO as transferable")
            let tree = try await client.statTree(fixture.remote.path)
            try check(tree.entries.count == 1, "Tree followed a symlink or included a FIFO")
            let symlinkScope = FileTransferFileSystem(scope: .directoryOnly(link))
            try rejects("A symlink selected as a scope root exposed its destination") {
                _ = try symlinkScope.listDirectory(link.path)
            }
            try await fileRejects("Listed a symlink") { _ = try await client.listDirectory(link.path) }
            try await fileRejects("Traversed out of scope") { _ = try await client.listDirectory(fixture.remote.path + "/../local") }
            try await fileRejects("Listed another absolute directory") { _ = try await client.listDirectory(fixture.local.path) }
            try await fileRejects("Stat followed a symlink") { _ = try await client.statTree(outsideFile) }
            try await fileRejects("Stat accepted a FIFO") { _ = try await client.statTree(fifo) }
            try await fileRejects("Mkdir followed a symlink") {
                _ = try await client.createDirectory(parentPath: link.path, name: "created")
            }
            try await fileRejects("Mkdir accepted virtual root") { _ = try await client.createDirectory(parentPath: "", name: "created") }
            try await fileRejects("Upload followed a symlink") {
                _ = try await client.upload(id: UUID(), sourcePath: source.path, destinationDirectory: fixture.remote.path,
                                             relativePath: "link/upload", expectedSize: 1, expectedModifiedAt: nil)
            }
            try await fileRejects("Download followed a symlink") {
                _ = try await client.download(id: UUID(), sourcePath: outsideFile, destinationDirectory: fixture.local.path,
                                               relativePath: "received", expectedSize: 1, expectedModifiedAt: nil)
            }
            do {
                _ = try await client.upload(id: UUID(), sourcePath: source.path, destinationDirectory: fixture.remote.path,
                                             relativePath: "too-big", expectedSize: 1, expectedModifiedAt: nil)
                throw CheckFailure("Insufficient space was accepted")
            } catch let error as DeskError {
                try check(error.localizedDescription.contains("磁盘空间不足"), "Wrong rejection for insufficient space")
            }
        }
    }

    run("File transfer assembles large directories, preserves bounded legacy frames and streams tree pages") {
        try fileAsyncCheck { fixture in
            let client = fixture.client
            _ = try await client.connect()
            let prefix = String(repeating: "item-", count: 20)
            let expected = 2_500
            for number in (0..<expected).reversed() {
                let name = prefix + String(format: "%04d", number)
                try Data().write(to: fixture.remote.appendingPathComponent(name))
            }
            let first = try await client.listDirectory(fixture.remote.path, paged: false)
            let second = try await client.listDirectory(fixture.remote.path, paged: false)
            try check(first.truncated && first == second && first.entries.count < expected,
                      "Legacy listing was not deterministically bounded")
            let all = try await client.listDirectory(fixture.remote.path)
            try check(!all.truncated && all.entries.count == expected && all.entries.last?.name == prefix + "2499",
                      "Paged directory lost rows")
            try check(Array(all.entries.prefix(first.entries.count)) == first.entries, "Paging changed directory order")
            let manifest = try await client.statTree(fixture.remote.path)
            try check(manifest.entries.count == expected + 1 && manifest.entries.first?.relativePath == "",
                      "Manifest continuations lost or reordered entries")
            try check(manifest.entries.last?.relativePath == prefix + "2499", "Manifest was not deterministically ordered")
        }
    }

    run("File transfer pauses and resumes both directions at byte offsets and removes cancelled partials") {
        try fileAsyncCheck { fixture in
            let client = fixture.client
            _ = try await client.connect()
            let source = fixture.local.appendingPathComponent("large.bin")
            let contents = Data((0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 9)) })
            try contents.write(to: source)
            let digest = SHA256.hash(data: contents)
            for downloading in [false, true] {
                let id = UUID()
                let target = downloading ? fixture.local : fixture.remote
                let name = downloading ? "download.bin" : "upload.bin"
                fixture.traffic.setDesktopActive(true)
                let firstBytes = DispatchSemaphore(value: 0)
                let first = Task {
                    try await runCheckedFile(fixture, id: id, downloading: downloading, size: contents.count, name: name) {
                        if $0.receivedBytes > 0 { firstBytes.signal() }
                    }
                }
                try wait(firstBytes, seconds: 12, "No bytes before pause")
                try await client.stopTransfer(id: id, deletePartial: false)
                try await fileRejects("Paused file reported completion") { _ = try await first.value }
                let part = target.appendingPathComponent(".\(name).\(id.uuidString.lowercased()).qdpart")
                let partial = try Data(contentsOf: part)
                try check(!partial.isEmpty && partial.count < contents.count && contents.starts(with: partial), "Pause lost partial data")
                let resume = Box<UInt64?>(nil)
                fixture.traffic.setDesktopActive(false)
                let result = try await runCheckedFile(fixture, id: id, downloading: downloading, size: contents.count, name: name) {
                    progress in resume.update { if $0 == nil { $0 = progress.resumeOffset } }
                }
                try check(resume.read() == UInt64(partial.count), "Resume resent bytes already on disk")
                try check(try SHA256.hash(data: Data(contentsOf: URL(fileURLWithPath: result.finalPath))) == digest, "Resumed SHA-256 differs")
                try check(!FileManager.default.fileExists(atPath: part.path), "Finalization left a .qdpart")

                fixture.traffic.setDesktopActive(true)
                let cancelledID = UUID()
                let progress = DispatchSemaphore(value: 0)
                let cancelling = Task {
                    try await runCheckedFile(fixture, id: cancelledID, downloading: downloading, size: contents.count, name: name) {
                        if $0.receivedBytes > 0 { progress.signal() }
                    }
                }
                try wait(progress, seconds: 12, "No bytes before cancel")
                try await client.stopTransfer(id: cancelledID, deletePartial: true)
                try await fileRejects("Cancelled file reported completion") { _ = try await cancelling.value }
                let cancelled = target.appendingPathComponent(".\(name).\(cancelledID.uuidString.lowercased()).qdpart")
                try check(!FileManager.default.fileExists(atPath: cancelled.path), "Cancel left its .qdpart")
            }
        }
    }
    run("File transfer rejects a corrupt resume prefix before publishing either direction") {
        try fileAsyncCheck { fixture in
            let client = fixture.client
            _ = try await client.connect()
            let contents = Data(repeating: 0x34, count: 3 * 1024 * 1024)
            try contents.write(to: fixture.local.appendingPathComponent("large.bin"))
            try contents.write(to: fixture.remote.appendingPathComponent("upload.bin"))
            for downloading in [false, true] {
                let id = UUID()
                let target = downloading ? fixture.local : fixture.remote
                let name = "verify.bin"
                fixture.traffic.setDesktopActive(true)
                let firstBytes = DispatchSemaphore(value: 0)
                let first = Task {
                    try await runCheckedFile(fixture, id: id, downloading: downloading, size: contents.count, name: name) {
                        if $0.receivedBytes > 0 { firstBytes.signal() }
                    }
                }
                try wait(firstBytes, seconds: 12, "No bytes before corrupt prefix fixture pause")
                try await client.stopTransfer(id: id, deletePartial: false)
                try await fileRejects("Paused file reported completion") { _ = try await first.value }
                let part = target.appendingPathComponent(".\(name).\(id.uuidString.lowercased()).qdpart")
                let handle = try FileHandle(forWritingTo: part)
                try handle.write(contentsOf: Data([0xff]))
                try handle.close()

                fixture.traffic.setDesktopActive(false)
                do {
                    _ = try await runCheckedFile(fixture, id: id, downloading: downloading, size: contents.count, name: name) { _ in }
                    throw CheckFailure("Corrupt prefix was published")
                } catch let error as DeskError {
                    try check(error.localizedDescription.contains("文件校验失败"), "Wrong corrupt prefix rejection")
                }
                try check(!FileManager.default.fileExists(atPath: part.path) &&
                          !FileManager.default.fileExists(atPath: target.appendingPathComponent(name).path),
                          "Checksum failure left staged or published output")
                let retry = try await runCheckedFile(fixture, id: id, downloading: downloading, size: contents.count, name: name) { _ in }
                try check(try Data(contentsOf: URL(fileURLWithPath: retry.finalPath)) == contents, "Clean retry changed bytes")
            }
        }
    }
}

private final class FileCheckListener: @unchecked Sendable {
    let listener: NWListener
    let peers = Box<[Peer]>([])
    var port: UInt16 { listener.port!.rawValue }

    init(parameters: NWParameters, accept: @escaping @Sendable (NWConnection, Peer) -> Void) throws {
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let peer = Peer(connection: connection, handshakeTimeout: 4, heartbeatInterval: 1)
            peers.update { $0.append(peer) }
            peer.onReady = { [weak peer] in if let peer { accept(connection, peer) } }
            peer.start()
        }
        listener.start(queue: DispatchQueue(label: "checks.files.listener"))
        try wait(ready, seconds: 5, "File service did not listen")
    }

    func stop() {
        listener.cancel()
        for peer in peers.read() { peer.close() }
        peers.set([])
    }
}

private func testFileHandshake(_ parameters: NWParameters, port: UInt16) throws -> MediaChannelRole? {
    let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
    let peer = Peer(connection: socket, handshakeTimeout: 4, heartbeatInterval: 1)
    let result = Box<MediaChannelRole?>(nil)
    let finished = DispatchSemaphore(value: 0)
    peer.onReady = { [weak peer] in
        result.set(MediaSecureTransport.negotiatedRole(on: socket))
        peer?.close()
    }
    peer.onClose = { _ in finished.signal() }
    peer.start()
    try wait(finished, seconds: 8, "TLS handshake did not finish")
    return result.read()
}

private func rawFileTLS(_ key: Data, identity: Data, role: MediaChannelRole = .fileTransfer) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let security = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
    sec_protocol_options_append_tls_ciphersuite(security, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    sec_protocol_options_set_peer_authentication_required(security, false)
    sec_protocol_options_set_tls_tickets_enabled(security, false)
    sec_protocol_options_set_tls_resumption_enabled(security, false)
    key.withUnsafeBytes { secret in
        identity.withUnsafeBytes { name in
            sec_protocol_options_add_pre_shared_key(security, DispatchData(bytes: secret) as __DispatchData,
                                                   DispatchData(bytes: name) as __DispatchData)
        }
    }
    sec_protocol_options_add_tls_application_protocol(security, role.applicationProtocol)
    return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
}

private struct FileLoopbackFixture: Sendable {
    let local: URL
    let remote: URL
    let client: FileTransferClient
    let traffic: PortMappingTraffic
}

private func fileAsyncCheck(capacity: (@Sendable (URL) -> UInt64?)? = nil,
                            _ body: @escaping @Sendable (FileLoopbackFixture) async throws -> Void) throws {
    let work = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("work")
    let root = work.appendingPathComponent("files-core-" + UUID().uuidString).resolvingSymlinksInPath()
    let local = root.appendingPathComponent("local"), remote = root.appendingPathComponent("remote")
    defer { try? FileManager.default.removeItem(at: root) }
    for path in [local, remote] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    let traffic = PortMappingTraffic()
    let key = try PairingKey.generate()
    let host = FileTransferHost(scope: .directoryOnly(remote), hostName: "File fixture", traffic: traffic, availableCapacity: capacity)
    let listener = try FileCheckListener(parameters: ConnectionApproval.serverParameters(legacyKey: key, lookup: { _ in nil })) {
        _, peer in host.accept(peer)
    }
    defer { host.stop(); listener.stop() }
    let client = try FileTransferClient(host: "127.0.0.1", port: listener.port, key: key,
                                        localScope: .directoryOnly(local), traffic: traffic)
    let fixture = FileLoopbackFixture(local: local, remote: remote, client: client, traffic: traffic)
    let result = Box<Result<Void, Error>?>(nil)
    let finished = DispatchSemaphore(value: 0)
    let task = Task.detached {
        do { try await body(fixture); result.set(.success(())) }
        catch { result.set(.failure(error)) }
        await client.close()
        finished.signal()
    }
    defer { task.cancel() }
    try wait(finished, seconds: 45, "Loopback file transport timed out")
    try result.read()?.get()
}

private func fileRejects(_ message: String, _ body: () async throws -> Void) async throws {
    do { try await body() } catch { return }
    throw CheckFailure(message)
}

private func runCheckedFile(_ fixture: FileLoopbackFixture, id: UUID, downloading: Bool, size: Int, name: String,
                            progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws -> FileTransferResult {
    if downloading {
        return try await fixture.client.download(id: id, sourcePath: fixture.remote.appendingPathComponent("upload.bin").path,
            destinationDirectory: fixture.local.path, relativePath: name, expectedSize: UInt64(size),
            expectedModifiedAt: nil, progress: progress)
    }
    return try await fixture.client.upload(id: id, sourcePath: fixture.local.appendingPathComponent("large.bin").path,
        destinationDirectory: fixture.remote.path, relativePath: name, expectedSize: UInt64(size),
        expectedModifiedAt: nil, progress: progress)
}
