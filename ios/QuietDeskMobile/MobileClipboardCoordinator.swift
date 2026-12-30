import Foundation
import QuietDeskCore

final class MobileOutgoingFiles: Sendable {
    private let directory: URL
    let urls: [URL]
    let bytes: UInt64

    init(copying sources: [URL], temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws {
        guard !sources.isEmpty else { throw DeskError.invalid("未选择要发送的文件") }
        let folder = temporaryDirectory.appendingPathComponent("quietdesk-outgoing-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            urls = try sources.map { source in
                try Task.checkCancellation()
                guard source.isFileURL, !["", ".", "..", "/"].contains(source.lastPathComponent) else {
                    throw DeskError.invalid("所选文件名无效")
                }
                let accessed = source.startAccessingSecurityScopedResource()
                defer { if accessed { source.stopAccessingSecurityScopedResource() } }
                let destination = folder.appendingPathComponent(source.lastPathComponent)
                try manager.copyItem(at: source, to: destination)
                return destination
            }
            bytes = try ClipboardTransfer.plannedFileBytes(urls, stagingRoot: folder)
            directory = folder
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// Coordinates on-demand text/PNG clipboard exchange and explicit-approval file transfers for mobile viewers
/// without ever polling the system pasteboard in the background.
public final class MobileClipboardCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let stagingDirectory: URL
    public let receivedFilesDirectory: URL
    private let sendMessage: @Sendable (Message) -> Void

    private var fileGeneration: UInt64 = 0
    private var transfer: ClipboardTransfer
    private var negotiatedFlags: (chunkWindow: Bool, decoupledFiles: Bool, onDemand: Bool) = (true, true, true)
    private var sessionID: UUID?
    private var remoteOnDemandSupported = false
    private var remoteClipboardEnabled = false
    private var latestRemoteManifest: ClipboardManifest?
    private var stagedLocalPayload: ClipboardPayload?
    private weak var mediaSession: MediaSession?

    public var onStatus: (@Sendable (String) -> Void)?
    public var onRemoteManifest: (@Sendable (ClipboardManifest?) -> Void)?
    public var onReceivedText: (@Sendable (String) -> Void)?
    public var onReceivedPNG: (@Sendable (Data) -> Void)?
    public var onFileOffer: (@Sendable (ClipboardFileOffer?) -> Void)?
    public var onFilesSaved: (@Sendable ([URL]) -> Void)?

    public init(
        baseDirectory: URL? = nil,
        sendMessage: @escaping @Sendable (Message) -> Void
    ) {
        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            root = docs.appendingPathComponent("QuietDeskTransfers", isDirectory: true)
        }
        let stagingDir = root.appendingPathComponent("Staging", isDirectory: true)
        let savedDir = root.appendingPathComponent("ReceivedFiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)

        self.stagingDirectory = stagingDir
        self.receivedFilesDirectory = savedDir
        self.sendMessage = sendMessage
        self.transfer = ClipboardTransfer(
            storage: stagingDir,
            requireFileApproval: true,
            allowsChunkWindow: true,
            allowsDecoupledFileTransfer: true,
            allowsOnDemandClipboard: true,
            allowsPhysicalFilePaste: false
        )

        wireCallbacks(on: self.transfer)
    }

    public func greetPeer() {
        let sid = lock.withLock { () -> UUID in
            if let existing = sessionID { return existing }
            let created = UUID()
            sessionID = created
            return created
        }
        let pref = ClipboardPreference(
            enabled: true,
            session: sid,
            fileApproval: true,
            receivesAutomaticUpdates: true,
            chunkWindow: true,
            decoupledFileTransfer: true,
            onDemandClipboard: true,
            physicalFilePasteV1: false
        )
        if let msg = try? Wire.json(.clipboardSettings, pref) {
            sendMessage(msg)
        }
    }

    public func receive(_ message: Message) -> Bool {
        switch message.kind {
        case .clipboardSettings:
            if let pref = try? Wire.readJSON(ClipboardPreference.self, message.payload) {
                var oldTransferToStop: ClipboardTransfer?
                var newTransferToWire: ClipboardTransfer?
                lock.withLock {
                    if let existing = sessionID, let incoming = pref.session, existing != incoming {
                        return
                    }
                    if sessionID == nil, let incoming = pref.session {
                        sessionID = incoming
                    }
                    remoteClipboardEnabled = pref.enabled
                    remoteOnDemandSupported = pref.enabled && pref.onDemandClipboard == true
                    let desired = (
                        chunkWindow: pref.chunkWindow == true,
                        decoupledFiles: pref.decoupledFileTransfer == true,
                        onDemand: pref.onDemandClipboard == true
                    )
                    if desired != negotiatedFlags {
                        negotiatedFlags = desired
                        fileGeneration &+= 1
                        oldTransferToStop = transfer
                        let replacement = ClipboardTransfer(
                            storage: stagingDirectory,
                            requireFileApproval: true,
                            allowsChunkWindow: desired.chunkWindow,
                            allowsDecoupledFileTransfer: desired.decoupledFiles,
                            allowsOnDemandClipboard: desired.onDemand,
                            allowsPhysicalFilePaste: false
                        )
                        transfer = replacement
                        newTransferToWire = replacement
                    }
                }
                if let replacement = newTransferToWire {
                    wireCallbacks(on: replacement)
                }
                oldTransferToStop?.stop()
            }
            return true
        case .clipboardManifest, .clipboardPull, .clipboardBegin, .clipboardEntry,
             .clipboardChunk, .clipboardEnd, .clipboardReceipt, .clipboardCancel:
            let active = lock.withLock { transfer }
            active.receive(message)
            return true
        case .clipboard:
            if message.payload.count <= Wire.maximumClipboardBytes,
               let text = String(data: message.payload, encoding: .utf8) {
                onReceivedText?(text)
            }
            return true
        default:
            return false
        }
    }

    public func pushText(_ text: String) {
        let data = Data(text.utf8)
        let (active, useOnDemand, enabled) = lock.withLock { () -> (ClipboardTransfer, Bool, Bool) in
            stagedLocalPayload = .text(data)
            return (transfer, remoteOnDemandSupported, remoteClipboardEnabled)
        }
        if useOnDemand {
            active.announceManifest(kind: .text)
        } else if enabled {
            active.prepareSend { prep in
                guard let prep else { return }
                active.send(.text(data), preparation: prep)
            }
        } else if data.count <= Wire.maximumClipboardBytes {
            sendMessage(Message(.clipboard, data))
        }
    }

    public func pushPNG(_ pngData: Data) {
        let (active, useOnDemand) = lock.withLock { () -> (ClipboardTransfer, Bool) in
            stagedLocalPayload = .png(pngData)
            return (transfer, remoteOnDemandSupported)
        }
        if useOnDemand {
            active.announceManifest(kind: .png)
        } else {
            active.prepareSend { prep in
                guard let prep else { return }
                active.send(.png(pngData), preparation: prep)
            }
        }
    }

    public func pullRemoteClipboard() {
        let (active, manifest) = lock.withLock { (transfer, latestRemoteManifest) }
        if let manifest, manifest.kind == .text || manifest.kind == .png {
            active.pullPayload(revision: manifest.revision, kind: manifest.kind) { [weak self] payload in
                guard let self, let payload else { return }
                self.deliverPayload(payload)
            }
        } else {
            sendMessage(Message(.requestClipboard))
        }
    }

    public func sendFiles(_ urls: [URL], completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard !urls.isEmpty else { completion(false); return }
        let active = lock.withLock { transfer }
        active.sendExplicitFiles(urls, completion: completion)
    }

    func sendFiles(_ files: MobileOutgoingFiles, permits: (SessionPermission) -> Bool,
                   completion: @escaping @Sendable (Bool) -> Void) {
        guard permits(.filesToHost) else { completion(false); return }
        let (active, generation) = lock.withLock { (transfer, fileGeneration) }
        active.sendExplicitFiles(files.urls, confirmingSize: { [weak self] size in
            guard size == files.bytes, let self else { return false }
            return self.lock.withLock { self.fileGeneration == generation }
        }, completion: { [files] success in
            withExtendedLifetime(files) { completion(success) }
        })
    }

    func invalidateFileApproval() {
        lock.withLock { fileGeneration &+= 1 }
    }

    public func respondToFileOffer(id: UUID, accept: Bool) {
        let active = lock.withLock { transfer }
        active.respondToFileOffer(id: id, accept: accept)
    }

    public func bindMediaSession(_ media: MediaSession?) {
        lock.withLock { self.mediaSession = media }
    }

    public func stop() {
        let active = lock.withLock { () -> ClipboardTransfer in
            self.mediaSession = nil
            fileGeneration &+= 1
            return self.transfer
        }
        active.stop()
    }

    private func wireCallbacks(on instance: ClipboardTransfer) {
        instance.onSend = { [weak self, sendMessage] msg in
            if msg.kind != .clipboardSettings && msg.kind != .clipboardManifest,
               let media = self?.lock.withLock({ self?.mediaSession }) {
                media.sendReliableData(msg)
            } else {
                sendMessage(msg)
            }
        }
        instance.onStatus = { [weak self] status in
            self?.onStatus?(status)
        }
        instance.onManifest = { [weak self] manifest in
            guard let self else { return }
            self.lock.withLock { self.latestRemoteManifest = manifest }
            self.onRemoteManifest?(manifest)
        }
        instance.onManifestInvalidated = { [weak self] rev in
            guard let self else { return }
            let cleared: Bool = self.lock.withLock {
                if self.latestRemoteManifest?.revision == rev {
                    self.latestRemoteManifest = nil
                    return true
                }
                return false
            }
            if cleared { self.onRemoteManifest?(nil) }
        }
        instance.onPullRequested = { [weak self, weak instance] req in
            guard let self, let instance else { return }
            let payload = self.lock.withLock { self.stagedLocalPayload }
            switch (req.kind, payload) {
            case (.text, .some(.text(let d))):
                instance.sendPulled(.text(d), requestID: req.requestID)
            case (.png, .some(.png(let d))):
                instance.sendPulled(.png(d), requestID: req.requestID)
            default:
                instance.rejectPull(req, reason: "本机待发送剪贴板内容已变更")
            }
        }
        instance.onFileOffer = { [weak self] offer in
            self?.onFileOffer?(offer)
        }
        instance.onExplicitFilesReceived = { [weak self] urls in
            guard let self else { return }
            let saved = self.persistReceivedFiles(urls)
            if !saved.isEmpty {
                self.onFilesSaved?(saved)
            }
        }
        instance.onApplyWithPermit = { [weak self] payload, permit, done in
            guard let self else { done(false); return }
            let ok = permit.performIfValid {
                self.deliverPayload(payload)
                return true
            }
            done(ok)
        }
    }

    private func deliverPayload(_ payload: ClipboardPayload) {
        switch payload {
        case .text(let data):
            if let str = String(data: data, encoding: .utf8) {
                onReceivedText?(str)
            }
        case .png(let data):
            onReceivedPNG?(data)
        case .files(let urls):
            let saved = persistReceivedFiles(urls)
            if !saved.isEmpty {
                onFilesSaved?(saved)
            }
        }
    }

    private func persistReceivedFiles(_ tempURLs: [URL]) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        try? fm.createDirectory(at: receivedFilesDirectory, withIntermediateDirectories: true)
        for src in tempURLs {
            let baseName = src.lastPathComponent
            var dst = receivedFilesDirectory.appendingPathComponent(baseName)
            if fm.fileExists(atPath: dst.path) {
                let stem = dst.deletingPathExtension().lastPathComponent
                let ext = dst.pathExtension
                let stamped = "\(stem)-\(Int(Date().timeIntervalSince1970))"
                dst = receivedFilesDirectory.appendingPathComponent(ext.isEmpty ? stamped : "\(stamped).\(ext)")
            }
            if (try? fm.copyItem(at: src, to: dst)) != nil {
                out.append(dst)
            }
        }
        return out
    }
}
