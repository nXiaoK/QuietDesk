import Foundation
import Darwin

public enum ClipboardPayload: Sendable {
    case text(Data), png(Data), files([URL])
}

public enum ClipboardAutomaticLimits {
    public static let textBytes: UInt64 = 16 * 1_024 * 1_024
    public static let imageBytes: UInt64 = 64 * 1_024 * 1_024

    public static func validate(type: String, bytes: UInt64) throws {
        if type == "text", bytes > textBytes { throw DeskError.invalid("文字超过 16 MiB，未自动同步，请保存为文件后复制") }
        if type == "png", bytes > imageBytes { throw DeskError.invalid("图片超过 64 MiB，未自动同步，请保存为文件后复制") }
    }
}

public struct ClipboardRevision: Codable, Hashable, Comparable, Sendable {
    public let counter: UInt64
    public let origin: UUID
    public init(counter: UInt64, origin: UUID) {
        self.counter = counter
        self.origin = origin
    }
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.counter == rhs.counter ? lhs.origin.uuidString < rhs.origin.uuidString : lhs.counter < rhs.counter
    }
}

public enum ClipboardManifestKind: String, Codable, Equatable, Sendable {
    case text
    case png
    case files
}

public struct ClipboardTransferPolicy: Sendable {
    public var sendFiles: Bool
    public var receiveFiles: Bool
    public var sendClipboard: Bool
    public var receiveClipboard: Bool

    public init(sendFiles: Bool = true, receiveFiles: Bool = true,
                sendClipboard: Bool = true, receiveClipboard: Bool = true) {
        self.sendFiles = sendFiles
        self.receiveFiles = receiveFiles
        self.sendClipboard = sendClipboard
        self.receiveClipboard = receiveClipboard
    }

    public var hasAllowedContent: Bool { sendFiles || receiveFiles || sendClipboard || receiveClipboard }
}

public struct ClipboardManifest: Codable, Equatable, Sendable {
    public let revision: ClipboardRevision
    public let kind: ClipboardManifestKind
    public let fileRootCount: Int?
    public let fileRootNames: [String]?

    public init(revision: ClipboardRevision, kind: ClipboardManifestKind, fileRootCount: Int? = nil, fileRootNames: [String]? = nil) {
        self.revision = revision
        self.kind = kind
        self.fileRootCount = fileRootCount
        self.fileRootNames = fileRootNames
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        revision = try fields.decode(ClipboardRevision.self, forKey: .revision)
        kind = try fields.decode(ClipboardManifestKind.self, forKey: .kind)
        fileRootCount = try fields.decodeIfPresent(Int.self, forKey: .fileRootCount)
        if fields.contains(.fileRootNames), try !fields.decodeNil(forKey: .fileRootNames) {
            var list = try fields.nestedUnkeyedContainer(forKey: .fileRootNames)
            guard kind == .files, let count = fileRootCount,
                  (1...ClipboardTransfer.maximumPromisedFileRoots).contains(count),
                  list.count == nil || list.count == count else { throw DeskError.invalid("文件粘贴清单名称与项目数不符") }
            var names: [String] = []
            names.reserveCapacity(count)
            while !list.isAtEnd {
                guard names.count < count else { throw DeskError.invalid("文件粘贴清单过长") }
                names.append(try list.decode(String.self))
            }
            fileRootNames = names
        } else {
            fileRootNames = nil
        }
    }

    fileprivate static func decode(_ data: Data, allowsFileRootNames: Bool) throws -> Self {
        if data.count <= 4096 { return try Wire.readJSON(Self.self, data) }
        guard allowsFileRootNames, data.count <= 2 * 1024 * 1024 else { throw DeskError.invalid("剪贴板清单过大") }
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        guard manifest.fileRootNames != nil else { throw DeskError.invalid("剪贴板清单过大") }
        return manifest
    }

    fileprivate func validate(allowsFileRootNames: Bool) throws {
        if let fileRootCount, kind != .files || !(1...ClipboardTransfer.maximumPromisedFileRoots).contains(fileRootCount) {
            throw DeskError.invalid("文件粘贴清单的根项目数量无效")
        }
        guard let fileRootNames else { return }
        guard allowsFileRootNames, fileRootCount == fileRootNames.count else { throw DeskError.invalid("文件粘贴清单名称与项目数不符") }
        var seen = Set<String>()
        for name in fileRootNames {
            let folded = name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
                  !name.contains("/"), !name.contains("\\"), !name.contains(":"),
                  !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || (0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value) }),
                  seen.insert(folded).inserted else { throw DeskError.invalid("文件粘贴清单含有无效或重复的名称") }
        }
    }
}

public struct ClipboardPullRequest: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let revision: ClipboardRevision
    public let kind: ClipboardManifestKind

    public init(requestID: UUID = UUID(), revision: ClipboardRevision, kind: ClipboardManifestKind) {
        self.requestID = requestID
        self.revision = revision
        self.kind = kind
    }
}

public struct ClipboardPreference: Codable {
    public let enabled: Bool
    public let session: UUID?
    public let fileApproval: Bool?
    public let receivesAutomaticUpdates: Bool?
    public let chunkWindow: Bool?
    public let decoupledFileTransfer: Bool?
    public let onDemandClipboard: Bool?
    public let physicalFilePasteV1: Bool?
    public let fileRootNamesV1: Bool?
    public let providesFileRootNamesV1: Bool?
    /// 主控端声明：操作远端期间也要得知被控端发生了新的复制（只通知，不带内容）。
    public let copyNoticeV1: Bool?
    /// 被控端在对方不接收自动更新期间每发生一次本机复制就递增。
    public let localCopySerial: UInt64?
    public init(enabled: Bool, session: UUID? = nil, fileApproval: Bool? = true, receivesAutomaticUpdates: Bool? = nil,
                chunkWindow: Bool? = true, decoupledFileTransfer: Bool? = true, onDemandClipboard: Bool? = true,
                physicalFilePasteV1: Bool? = nil, fileRootNamesV1: Bool? = nil,
                copyNoticeV1: Bool? = nil, localCopySerial: UInt64? = nil) {
        self.enabled = enabled; self.session = session; self.fileApproval = fileApproval
        self.receivesAutomaticUpdates = receivesAutomaticUpdates
        self.chunkWindow = chunkWindow
        self.decoupledFileTransfer = decoupledFileTransfer
        self.onDemandClipboard = onDemandClipboard
        self.physicalFilePasteV1 = physicalFilePasteV1
        self.fileRootNamesV1 = fileRootNamesV1
        self.providesFileRootNamesV1 = nil
        self.copyNoticeV1 = copyNoticeV1
        self.localCopySerial = localCopySerial
    }
}

public struct ClipboardFileOffer: Identifiable {
    public let id: UUID
    public let names: [String]
    public let count: Int
    public let entryCount: Int
    public let bytes: UInt64
    public let createdUptime: TimeInterval
    public let isExplicitDrop: Bool
    public let sourceManifest: ClipboardRevision?

    public init(id: UUID, names: [String], count: Int, bytes: UInt64, entryCount: Int? = nil,
                createdUptime: TimeInterval = SessionClock.now, isExplicitDrop: Bool = false, sourceManifest: ClipboardRevision? = nil) {
        self.id = id; self.names = names; self.count = count; self.bytes = bytes
        self.entryCount = entryCount ?? count
        self.createdUptime = createdUptime
        self.isExplicitDrop = isExplicitDrop
        self.sourceManifest = sourceManifest
    }
}

public enum ClipboardFileOfferEndReason {
    case accepted, declined, superseded, cancelled, failed, timedOut, stopped
}

public final class ClipboardApplyPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    public var isValid: Bool { lock.withLock { valid } }

    public func performIfValid(_ apply: () -> Bool) -> Bool {
        lock.withLock {
            guard valid else { return false }
            valid = false
            return apply()
        }
    }

    fileprivate func invalidate() { lock.withLock { valid = false } }
}

private struct ClipboardBegin: Codable {
    let revision: ClipboardRevision
    let sequence: UInt64
    let type: String
    let count: Int
    let bytes: UInt64
    let names: [String]?
    let rootCount: Int?
    let chunkWindow: Bool?
    let independentFileLane: Bool?
    let explicitDrop: Bool?
    let pullRequestID: UUID?

    init(revision: ClipboardRevision, sequence: UInt64, type: String, count: Int, bytes: UInt64,
         names: [String]?, rootCount: Int?, chunkWindow: Bool?,
         independentFileLane: Bool? = nil, explicitDrop: Bool? = nil, pullRequestID: UUID? = nil) {
        self.revision = revision
        self.sequence = sequence
        self.type = type
        self.count = count
        self.bytes = bytes
        self.names = names
        self.rootCount = rootCount
        self.chunkWindow = chunkWindow
        self.independentFileLane = independentFileLane
        self.explicitDrop = explicitDrop
        self.pullRequestID = pullRequestID
    }
}

private struct ClipboardEntry: Codable {
    let revision: ClipboardRevision
    let sequence: UInt64
    let path: String
    let directory: Bool
    let bytes: UInt64
    let mode: Int
    let modified: Double
}

private struct ClipboardReceipt: Codable {
    let revision: ClipboardRevision
    let sequence: UInt64
    let reason: String?
}

public enum ClipboardPaths {
    public static func destination(root: URL, relative: String) throws -> URL {
        let pieces = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
              pieces.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DeskError.invalid("文件路径无效")
        }
        let url = root.appendingPathComponent(relative).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path + "/") else { throw DeskError.invalid("文件路径超出接收目录") }
        return url
    }
}

// File I/O, protocol ordering and mutable state are confined to queue.
public final class ClipboardTransfer {
    public static let maximumFileEntries = 200_000
    public static let maximumPromisedFileRoots = 4096

    public static func previewName(_ name: String) -> String {
        String(decoding: name.utf8.prefix(120), as: UTF8.self)
    }

    public var onSend: ((Message) -> Void)?
    public var onReceive: ((ClipboardPayload) -> Void)?
    public var onExplicitFilesReceived: (([URL]) -> Void)?
    public var onApply: ((ClipboardPayload, @escaping (Bool) -> Void) -> Void)?
    public var onApplyWithPermit: ((ClipboardPayload, ClipboardApplyPermit, @escaping (Bool) -> Void) -> Void)?
    public var onManifest: ((ClipboardManifest) -> Void)?
    public var onManifestInvalidated: ((ClipboardRevision) -> Void)?
    public var onPullRequested: ((ClipboardPullRequest) -> Void)?
    /// True when the request reached the approval prompt. File reception has its own result.
    public var onFilePasteRequestEnded: ((ClipboardRevision, Bool) -> Void)?
    /// Called on the transfer queue when a requested file manifest has complete local roots or its request ends.
    public var onFilePasteResolved: ((ClipboardRevision, [URL]?) -> Void)?
    public var validatePulledPNG: (@Sendable (Data) -> Bool)?
    public var onStatus: ((String) -> Void)?
    public var onFileOffer: ((ClipboardFileOffer?) -> Void)?
    public var onFileOfferEnded: ((UUID, ClipboardFileOfferEndReason) -> Void)?
    public var onFileReceptionChanged: ((UUID?) -> Void)?
    public var onFileTransferStarted: (() -> Void)?
    public var onFileResult: ((ClipboardFileResult) -> Void)?
    private let queue = DispatchQueue(label: "quietdesk.clipboard.files", qos: .utility)
    private let pullValidationQueue = DispatchQueue(label: "quietdesk.clipboard.pull-validate", qos: .userInitiated)
    private let storage: URL
    private let requireFileApproval: Bool
    private let allowsChunkWindow: Bool
    private let policy: ClipboardTransferPolicy
    private let sessionAuthorized: @Sendable () -> Bool
    private let allowsDecoupledFileTransfer: Bool
    private let allowsOnDemandClipboard: Bool
    private let allowsPhysicalFilePaste: Bool
    private let allowsFileRootNames: Bool
    private let singleFileReceiveLimit: UInt64?
    private let availableCapacity: (URL) throws -> UInt64
    private var partialStorage: ClipboardPartialStorage?
    private let origin = UUID()
    private var clock: UInt64 = 0
    private var newest: ClipboardRevision?
    private var newestFile: ClipboardRevision?
    private var announcedManifest: ClipboardManifest?
    private var requestedLocalFiles: (request: ClipboardPullRequest, answered: Bool)?
    private var remoteFileManifest: ClipboardManifest?
    private var pendingFilePull: (request: ClipboardPullRequest, created: TimeInterval)?
    private var activePull: ActivePull?
    private var outgoing: Outgoing?
    private var fileOutgoing: Outgoing?
    private var incoming: Incoming?
    private var fileIncoming: Incoming?
    private var receivingFileID: UUID?
    private var appliedFiles: [Part]?
    private var pendingFileOffer: (id: UUID, begin: ClipboardBegin, created: TimeInterval, sourceManifest: ClipboardRevision?, rootNames: [String]?)?
    private var applying: (revision: ClipboardRevision, permit: ClipboardApplyPermit, files: [URL])?
    private var applyingFile: (revision: ClipboardRevision, permit: ClipboardApplyPermit, files: [URL])?
    private var sendPreparation: UUID?
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private static let chunkSize = 32_768
    private static let windowChunkSize = 262_144
    private static let maximumInFlightMessages: UInt64 = 16
    private static let decoupledFileWindowMessages: UInt64 = 64

    private final class PullResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ClipboardPayload?
        func set(_ next: ClipboardPayload?) { lock.withLock { value = next } }
        func read() -> ClipboardPayload? { lock.withLock { value } }
    }

    private final class ActivePull: @unchecked Sendable {
        let requestID: UUID
        let revision: ClipboardRevision
        let kind: ClipboardManifestKind
        private let lock = NSLock()
        private var progressAt: TimeInterval
        private var finished = false
        private var streamRev: ClipboardRevision?
        private let completion: (ClipboardPayload?) -> Void

        init(requestID: UUID, revision: ClipboardRevision, kind: ClipboardManifestKind,
             now: TimeInterval = SessionClock.now, completion: @escaping (ClipboardPayload?) -> Void) {
            self.requestID = requestID
            self.revision = revision
            self.kind = kind
            self.progressAt = now
            self.completion = completion
        }

        var lastProgressAt: TimeInterval { lock.withLock { progressAt } }
        var isFinished: Bool { lock.withLock { finished } }
        var streamRevision: ClipboardRevision? {
            get { lock.withLock { streamRev } }
            set { lock.withLock { streamRev = newValue } }
        }

        func touch(now: TimeInterval = SessionClock.now) {
            lock.withLock { if !finished { progressAt = now } }
        }

        func settle(_ payload: ClipboardPayload?) {
            let callback: ((ClipboardPayload?) -> Void)? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                return completion
            }
            callback?(payload)
        }
    }

    private struct Part {
        let path: String
        let directory: Bool
        let size: UInt64
        let mode: Int
        let modified: Date
        let url: URL?
        let data: Data?
    }
    private final class Outgoing {
        let revision: ClipboardRevision
        let parts: [Part]
        let completion: (Bool) -> Void
        let windowed: Bool
        let isFile: Bool
        let independentFileLane: Bool
        let explicitDrop: Bool
        let pullRequestID: UUID?
        let maxWindowMessages: UInt64
        var index = -1
        var sequence: UInt64 = 0
        var acknowledged: UInt64?
        var remaining: UInt64 = 0
        var offset = 0
        var handle: FileHandle?
        var ending = false
        var updated = SessionClock.now
        var transferred: UInt64 = 0
        var total: UInt64 = 0
        var progressAt: TimeInterval = 0
        init(revision: ClipboardRevision, parts: [Part], windowed: Bool, isFile: Bool,
             independentFileLane: Bool = false, explicitDrop: Bool = false, pullRequestID: UUID? = nil,
             completion: @escaping (Bool) -> Void) {
            self.revision = revision; self.parts = parts; self.completion = completion
            self.windowed = windowed; self.isFile = isFile
            self.independentFileLane = independentFileLane
            self.explicitDrop = explicitDrop
            self.pullRequestID = pullRequestID
            if windowed {
                self.maxWindowMessages = independentFileLane
                    ? ClipboardTransfer.decoupledFileWindowMessages
                    : ClipboardTransfer.maximumInFlightMessages
            } else {
                self.maxWindowMessages = 1
            }
        }
        deinit { try? handle?.close() }
    }
    private final class Incoming {
        let begin: ClipboardBegin
        let directory: URL
        var sequence: UInt64 = 0
        var entries: [ClipboardEntry] = []
        var roots: [String] = []
        var remaining: UInt64 = 0
        var received: UInt64 = 0
        var handle: FileHandle?
        var updated = SessionClock.now
        var progressAt: TimeInterval = 0
        let sourceManifest: ClipboardRevision?
        let rootNames: [String]?
        init(begin: ClipboardBegin, directory: URL, sourceManifest: ClipboardRevision?, rootNames: [String]?) {
            self.rootNames = rootNames
            self.begin = begin
            self.directory = directory
            self.sourceManifest = sourceManifest
        }
        deinit { try? handle?.close() }
    }

    public init(storage: URL, requireFileApproval: Bool = false, allowsChunkWindow: Bool = false,
                allowsDecoupledFileTransfer: Bool = false, allowsOnDemandClipboard: Bool = false,
                allowsPhysicalFilePaste: Bool = false, allowsFileRootNames: Bool = false,
                singleFileReceiveLimit: UInt64? = nil, availableCapacity: ((URL) throws -> UInt64)? = nil,
                policy: ClipboardTransferPolicy = .init(), sessionAuthorized: @escaping @Sendable () -> Bool = { true }) {
        self.policy = policy
        self.sessionAuthorized = sessionAuthorized
        self.storage = storage; self.requireFileApproval = requireFileApproval
        self.allowsChunkWindow = allowsChunkWindow
        self.allowsDecoupledFileTransfer = allowsDecoupledFileTransfer
        self.allowsOnDemandClipboard = allowsOnDemandClipboard
        self.allowsPhysicalFilePaste = allowsPhysicalFilePaste && allowsOnDemandClipboard && requireFileApproval
        self.allowsFileRootNames = self.allowsPhysicalFilePaste && allowsFileRootNames
        self.singleFileReceiveLimit = singleFileReceiveLimit
        self.availableCapacity = availableCapacity ?? ClipboardPartialStorage.availableCapacity
        queue.async { try? ClipboardPartialStorage.removeAbandoned(storage: storage) }
    }

    public func announceManifest(kind: ClipboardManifestKind, fileRootCount: Int? = nil, completion: @escaping (ClipboardRevision?) -> Void = { _ in }) {
        queue.async { [self] in
            guard !stopped, sessionAuthorized(), allowsOnDemandClipboard, kind == .files ? policy.sendFiles : policy.sendClipboard else {
                completion(nil)
                return
            }
            let reason = "剪贴板已被新的复制内容替换"
            invalidateFilePaste(reason: reason)
            withdrawLocalFiles(reason: reason)
            cancelOutgoing(reason)
            if allowsDecoupledFileTransfer {
                if let incoming {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: reason))
                } else if let applying {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: reason))
                }
                discardClipboardIncoming()
            } else if receivingFileID == nil {
                if let incoming {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: reason))
                } else if let pendingFileOffer {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: pendingFileOffer.begin.revision, sequence: 0, reason: reason))
                } else if let applying {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: reason))
                }
                discardIncoming(reason: .superseded)
            }
            clock &+= 1
            let revision = ClipboardRevision(counter: clock, origin: origin)
            newest = revision
            let count = kind == .files && allowsPhysicalFilePaste
                ? fileRootCount.flatMap { (1...Self.maximumPromisedFileRoots).contains($0) ? $0 : nil } : nil
            let manifest = ClipboardManifest(revision: revision, kind: kind, fileRootCount: count)
            announcedManifest = manifest
            sendJSON(.clipboardManifest, manifest)
            switch kind {
            case .text:
                onStatus?("文字已就绪，粘贴时按需同步")
            case .png:
                onStatus?("图片已就绪，粘贴时按需同步")
            case .files:
                if allowsPhysicalFilePaste, let fileRootCount, fileRootCount > Self.maximumPromisedFileRoots {
                    onStatus?("顶层项目超过 \(Self.maximumPromisedFileRoots) 个，接收完成后可再次粘贴")
                } else {
                    onStatus?(allowsPhysicalFilePaste ? "文件已复制，接收端粘贴时发起传输确认" : "文件已复制，在远端按 ⌘V 时发起传输确认")
                }
            }
            completion(revision)
        }
    }

    public func invalidateRemoteManifest(_ revision: ClipboardRevision) {
        queue.async { [self] in
            guard !stopped, allowsOnDemandClipboard else { return }
            if remoteFileManifest?.revision == revision {
                invalidateFilePaste(reason: "对端剪贴板已更新")
                return
            }
            if let pull = activePull, pull.revision == revision {
                activePull = nil
                if let incoming, incoming.begin.pullRequestID == pull.requestID {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "对端剪贴板已更新"))
                    if allowsDecoupledFileTransfer {
                        discardClipboardIncoming()
                    } else if receivingFileID == nil {
                        discardIncoming(reason: .superseded)
                    }
                } else {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: "对端剪贴板已更新"))
                }
                pull.settle(nil)
                return
            }
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: "对端剪贴板已更新"))
        }
    }

    /// Withdraws a copied file when its source pasteboard changes without publishing a replacement.
    public func invalidateLocalFileManifest(_ revision: ClipboardRevision) {
        queue.async { [self] in
            guard !stopped, allowsPhysicalFilePaste, let manifest = announcedManifest,
                  manifest.revision == revision, manifest.kind == .files else { return }
            let reason = "文件复制内容已失效"
            withdrawLocalFiles(reason: reason)
            announcedManifest = nil
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: reason))
            onManifestInvalidated?(revision)
        }
    }

    public func rejectPull(_ request: ClipboardPullRequest, reason: String) {
        queue.async { [self] in
            guard !stopped else { return }
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: request.revision, sequence: 0, reason: reason))
            onStatus?(reason)
        }
    }

    public func sendPulled(_ payload: ClipboardPayload, requestID: UUID, completion: @escaping (Bool) -> Void = { _ in }) {
        performSend(payload, preparation: nil, explicitDrop: false, pullRequestID: requestID,
                    deferred: nil, completion: completion)
    }

    /// Called on the first content read of the installed file placeholder.
    public func requestFilePaste(revision: ClipboardRevision) {
        queue.async { [self] in
            if pendingFilePull?.request.revision == revision || pendingFileOffer?.sourceManifest == revision
                || incoming?.sourceManifest == revision || fileIncoming?.sourceManifest == revision { return }
            guard !stopped, remoteFileManifest?.revision == revision, pendingFilePull == nil else {
                onFilePasteResolved?(revision, nil)
                return
            }
            let request = ClipboardPullRequest(revision: revision, kind: .files)
            pendingFilePull = (request, SessionClock.now)
            ensureTimer()
            sendJSON(.clipboardPull, request)
        }
    }

    private func invalidateFilePaste(reason: String, notify: Bool = true, ending: ClipboardFileOfferEndReason = .superseded) {
        guard let revision = remoteFileManifest?.revision else { return }
        remoteFileManifest = nil
        onManifestInvalidated?(revision)
        if pendingFilePull != nil {
            pendingFilePull = nil
            onFilePasteResolved?(revision, nil)
            onFilePasteRequestEnded?(revision, false)
        }
        if let offer = pendingFileOffer, offer.sourceManifest == revision {
            if notify { sendJSON(.clipboardCancel, ClipboardReceipt(revision: offer.begin.revision, sequence: 0, reason: reason)) }
            if offer.begin.independentFileLane == true { discardFileIncoming(reason: ending, message: reason) }
            else { discardIncoming(reason: ending, message: reason) }
        } else if notify {
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: reason))
        }
    }

    private func withdrawLocalFiles(reason: String) {
        guard let request = requestedLocalFiles?.request else { return }
        requestedLocalFiles = nil
        if let fileOutgoing, fileOutgoing.pullRequestID == request.requestID, fileOutgoing.acknowledged == nil {
            cancelFileOutgoing(reason)
        } else if let outgoing, outgoing.pullRequestID == request.requestID, outgoing.acknowledged == nil {
            cancelOutgoing(reason)
        }
    }

    public func pullPayload(revision: ClipboardRevision, kind: ClipboardManifestKind,
                            completion: @escaping (ClipboardPayload?) -> Void) {
        _ = startPull(revision: revision, kind: kind, completion: completion)
    }

    public func pullPayloadSynchronously(
        revision: ClipboardRevision,
        kind: ClipboardManifestKind,
        stallTimeout: TimeInterval = 4.0,
        maxTimeout: TimeInterval = 12.0
    ) -> ClipboardPayload? {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let semaphore = DispatchSemaphore(value: 0)
        let box = PullResultBox()
        let pull = startPull(revision: revision, kind: kind) { payload in
            box.set(payload)
            semaphore.signal()
        }
        let startedAt = SessionClock.now
        let pollSlice: TimeInterval = min(0.1, max(0.01, stallTimeout / 4))
        while true {
            if semaphore.wait(timeout: .now() + pollSlice) == .success {
                return box.read()
            }
            let now = SessionClock.now
            if now - pull.lastProgressAt >= stallTimeout || now - startedAt >= maxTimeout {
                pull.settle(nil)
                queue.async { [self] in
                    guard activePull === pull else { return }
                    activePull = nil
                    if let incoming, incoming.begin.pullRequestID == pull.requestID {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "按需粘贴等待超时"))
                        if allowsDecoupledFileTransfer {
                            discardClipboardIncoming()
                        } else if receivingFileID == nil {
                            discardIncoming(reason: .timedOut)
                        }
                    } else {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: "按需粘贴等待超时"))
                    }
                    onStatus?("剪贴板按需拉取超时，请重试粘贴")
                }
                return box.read()
            }
        }
    }

    private func startPull(revision: ClipboardRevision, kind: ClipboardManifestKind,
                           completion: @escaping (ClipboardPayload?) -> Void) -> ActivePull {
        let request = ClipboardPullRequest(revision: revision, kind: kind)
        let pull = ActivePull(requestID: request.requestID, revision: revision, kind: kind, completion: completion)
        queue.async { [self] in
            guard !stopped, allowsOnDemandClipboard, kind == .text || kind == .png else {
                pull.settle(nil)
                return
            }
            if let previous = activePull {
                activePull = nil
                if let incoming, incoming.begin.pullRequestID == previous.requestID {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "已被新的按需粘贴请求替换"))
                    if allowsDecoupledFileTransfer {
                        discardClipboardIncoming()
                    } else if receivingFileID == nil {
                        discardIncoming(reason: .superseded)
                    }
                }
                previous.settle(nil)
            }
            activePull = pull
            onStatus?(kind == .png ? "正在按需拉取剪贴板图片…" : "正在按需拉取剪贴板文字…")
            sendJSON(.clipboardPull, request)
        }
        return pull
    }

    public func respondToFileOffer(id: UUID, accept: Bool) {
        queue.async { [self] in
            guard !stopped, sessionAuthorized(), let pending = pendingFileOffer, pending.id == id else { return }
            let fileLane = pending.begin.independentFileLane == true
            if accept {
                do {
                    try startReceiving(pending.begin, sourceManifest: pending.sourceManifest, rootNames: pending.rootNames)
                    finishFileOffer(.accepted)
                }
                catch {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: pending.begin.revision, sequence: 0, reason: error.localizedDescription))
                    if fileLane {
                        discardFileIncoming(reason: .failed, message: "文件接收未启动：\(error.localizedDescription)")
                    } else {
                        discardIncoming(reason: .failed, message: "文件接收未启动：\(error.localizedDescription)")
                    }
                    onStatus?("文件接收未启动：\(error.localizedDescription)")
                }
            } else {
                finishFileOffer(.declined)
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: pending.begin.revision, sequence: 0, reason: "对端选择不接收文件"))
                onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .cancelled,
                    message: "已取消接收文件，未下载文件内容"))
                onStatus?("已取消接收文件，未下载文件内容")
            }
        }
    }

    public func cancelFileReception(id: UUID) {
        queue.async { [self] in
            guard !stopped, receivingFileID == id else { return }
            if let activeFile = fileIncoming, activeFile.begin.type == "files" {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: activeFile.begin.revision, sequence: activeFile.sequence,
                                                           reason: "接收端已中断文件接收"))
                discardFileIncoming(reason: .cancelled, message: "已中断文件接收，未保留未完成的文件")
                onStatus?("已中断文件接收，未保留未完成的文件")
            } else if let activeIncoming = incoming, activeIncoming.begin.type == "files" {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: activeIncoming.begin.revision, sequence: activeIncoming.sequence,
                                                           reason: "接收端已中断文件接收"))
                discardIncoming(reason: .cancelled, message: "已中断文件接收，未保留未完成的文件")
                onStatus?("已中断文件接收，未保留未完成的文件")
            }
        }
    }

    // Opting in leaves an accepted file reception intact and calls deferred instead of completion.
    // When decoupled file transfer is active, clipboard preparation runs on the independent clipboard lane without touching files.
    public func prepareSend(deferred: (() -> Void)? = nil, completion: @escaping (UUID?) -> Void) {
        queue.async { [self] in
            guard !stopped else { completion(nil); return }
            if allowsDecoupledFileTransfer {
                let reason = "剪贴板已被新的复制内容替换"
                cancelOutgoing(reason)
                if let incoming {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: reason))
                } else if let applying {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: reason))
                }
                discardClipboardIncoming()
                let preparation = UUID()
                sendPreparation = preparation
                completion(preparation)
                return
            }
            if receivingFileID != nil, let deferred { deferred(); return }
            let reason = "剪贴板已被新的复制内容替换"
            cancelOutgoing(reason)
            if let incoming {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: reason))
            } else if let pendingFileOffer {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: pendingFileOffer.begin.revision, sequence: 0, reason: reason))
            } else if let applying {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: reason))
            }
            discardIncoming(reason: .superseded)
            let preparation = UUID()
            sendPreparation = preparation
            completion(preparation)
        }
    }

    /// Sends files explicitly (e.g., dragged onto the remote canvas) without reading or overwriting the system pasteboard.
    public func sendExplicitFiles(_ urls: [URL], completion: @escaping (Bool) -> Void = { _ in }) {
        performSend(.files(urls), preparation: nil, explicitDrop: allowsDecoupledFileTransfer || allowsPhysicalFilePaste,
                    deferred: nil, completion: completion)
    }

    /// Use the same validation, recursion and logical sizes as the wire manifest, including empty directories.
    public static func plannedFileBytes(_ urls: [URL], stagingRoot: URL) throws -> UInt64 {
        try totalBytes(plan(.files(urls), storage: stagingRoot).1)
    }

    /// Recheck the approved size on the transfer queue before changing lanes or disclosing any file names.
    public func sendExplicitFiles(_ urls: [URL], confirmingSize: @escaping @Sendable (UInt64) -> Bool,
                                  completion: @escaping (Bool) -> Void) {
        performSend(.files(urls), preparation: nil, explicitDrop: allowsDecoupledFileTransfer || allowsPhysicalFilePaste,
                    confirmingSize: confirmingSize, deferred: nil, completion: completion)
    }

    // As with prepareSend, deferral replaces completion and neither retains the payload nor schedules a retry.
    public func send(_ payload: ClipboardPayload, preparation: UUID? = nil, deferred: (() -> Void)? = nil,
                     completion: @escaping (Bool) -> Void = { _ in }) {
        performSend(payload, preparation: preparation, explicitDrop: false, pullRequestID: nil,
                    deferred: deferred, completion: completion)
    }

    private func performSend(_ payload: ClipboardPayload, preparation: UUID?, explicitDrop: Bool,
                             pullRequestID: UUID? = nil, confirmingSize: (@Sendable (UInt64) -> Bool)? = nil,
                             deferred: (() -> Void)?, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            guard !stopped, sessionAuthorized() else { completion(false); return }
            let isFile: Bool
            if case .files = payload { isFile = true } else { isFile = false }
            guard isFile ? policy.sendFiles : policy.sendClipboard else { completion(false); return }
            if let pullRequestID {
                guard allowsOnDemandClipboard else { completion(false); return }
                if isFile {
                    guard let pending = requestedLocalFiles, pending.request.requestID == pullRequestID,
                          announcedManifest?.revision == pending.request.revision, !pending.answered else {
                        completion(false)
                        return
                    }
                    requestedLocalFiles?.answered = true
                }
            } else if isFile, allowsPhysicalFilePaste, !explicitDrop {
                completion(false)
                return
            }
            let useFileLane = isFile && allowsDecoupledFileTransfer
            if !allowsDecoupledFileTransfer {
                if receivingFileID != nil, let deferred { deferred(); return }
            } else if isFile, !explicitDrop, receivingFileID != nil, let deferred {
                deferred()
                return
            }
            guard preparation == nil || preparation == sendPreparation else { completion(false); return }
            var installed = false
            do {
                onStatus?(explicitDrop ? "正在准备拖拽文件…" : (pullRequestID != nil ? "正在响应按需粘贴…" : "正在准备剪贴板…"))
                let (type, parts) = try Self.plan(payload, storage: storage)
                let total = try Self.totalBytes(parts)
                guard confirmingSize?(total) != false, sessionAuthorized() else { completion(false); return }
                if type == "files", !explicitDrop, pullRequestID == nil, matchesAppliedFiles(parts) {
                    completion(true)
                    onStatus?("接收的文件未变化，已跳过回传")
                    return
                }
                if !explicitDrop, (!allowsDecoupledFileTransfer || isFile) {
                    appliedFiles = nil
                }
                if useFileLane {
                    let reason = "文件传输已被新的文件发送替换"
                    cancelFileOutgoing(reason)
                    if let fileIncoming {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: fileIncoming.begin.revision, sequence: fileIncoming.sequence, reason: reason))
                    } else if let pendingFileOffer {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: pendingFileOffer.begin.revision, sequence: 0, reason: reason))
                    } else if let applyingFile {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: applyingFile.revision, sequence: 0, reason: reason))
                    }
                    discardFileIncoming(reason: .superseded)
                } else if allowsDecoupledFileTransfer {
                    let reason = "剪贴板已被新的复制内容替换"
                    cancelOutgoing(reason)
                    if let incoming {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: reason))
                    } else if let applying {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: reason))
                    }
                    discardClipboardIncoming()
                } else {
                    cancelOutgoing("剪贴板已被新的复制内容替换")
                    discardIncoming(reason: .superseded)
                }
                if isFile { onFileTransferStarted?() }
                clock &+= 1
                let revision = ClipboardRevision(counter: clock, origin: origin)
                if useFileLane {
                    newestFile = revision
                } else {
                    newest = revision
                    if pullRequestID == nil { announcedManifest = nil }
                }
                let transfer = Outgoing(revision: revision, parts: parts, windowed: allowsChunkWindow, isFile: isFile,
                                        independentFileLane: useFileLane, explicitDrop: explicitDrop, pullRequestID: pullRequestID,
                                        completion: completion)
                if useFileLane { fileOutgoing = transfer } else { outgoing = transfer }
                installed = true
                transfer.total = total
                let names: [String]?
                let rootCount: Int?
                if case .files(let urls) = payload {
                    names = urls.prefix(3).map { Self.previewName($0.lastPathComponent) }
                    rootCount = urls.count
                } else { names = nil; rootCount = nil }
                sendJSON(.clipboardBegin, ClipboardBegin(revision: revision, sequence: 0, type: type, count: parts.count,
                    bytes: total, names: names, rootCount: rootCount, chunkWindow: transfer.windowed ? true : nil,
                    independentFileLane: useFileLane ? true : nil,
                    explicitDrop: explicitDrop ? true : nil,
                    pullRequestID: pullRequestID))
                ensureTimer()
                onStatus?(type == "files"
                    ? "已发送文件信息，等待对端确认接收（90 秒内）"
                    : "正在同步剪贴板：\(parts.count) 项，\(ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .file))")
            } catch {
                onStatus?(error.localizedDescription)
                if useFileLane {
                    cancelFileOutgoing(error.localizedDescription, outcome: .failed)
                } else {
                    cancelOutgoing(error.localizedDescription, outcome: .failed)
                }
                if let request = requestedLocalFiles?.request, request.requestID == pullRequestID {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: request.revision, sequence: 0, reason: error.localizedDescription))
                }
                if !installed {
                    if isFile { onFileResult?(ClipboardFileResult(direction: .sending, outcome: .failed, message: error.localizedDescription)) }
                    completion(false)
                }
            }
        }
    }

    public func receive(_ message: Message) {
        queue.async { [self] in
            guard !stopped, sessionAuthorized() else { return }
            do {
                switch message.kind {
                case .clipboardManifest:
                    let manifest = try ClipboardManifest.decode(message.payload, allowsFileRootNames: allowsFileRootNames)
                    guard allowsOnDemandClipboard else { throw DeskError.invalid("对端未协商按需剪贴板") }
                    do { try manifest.validate(allowsFileRootNames: allowsFileRootNames) }
                    catch {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: manifest.revision, sequence: 0, reason: error.localizedDescription))
                        onStatus?(error.localizedDescription)
                        return
                    }
                    clock = max(clock, manifest.revision.counter)
                    guard manifest.kind == .files ? policy.receiveFiles : policy.receiveClipboard else {
                        rejectByPolicy(revision: manifest.revision)
                        return
                    }
                    guard newest == nil || manifest.revision > newest! else { return }
                    newest = manifest.revision
                    invalidateFilePaste(reason: "对端有更新的剪贴板内容")
                    withdrawLocalFiles(reason: "对端有更新的剪贴板内容")
                    remoteFileManifest = allowsPhysicalFilePaste && manifest.kind == .files ? manifest : nil
                    if let previous = announcedManifest {
                        announcedManifest = nil
                        onManifestInvalidated?(previous.revision)
                    }
                    cancelOutgoing("对端有更新的剪贴板内容")
                    if allowsDecoupledFileTransfer {
                        if let incoming {
                            sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "对端有更新的剪贴板内容"))
                        } else if let applying {
                            sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: "对端有更新的剪贴板内容"))
                        }
                        discardClipboardIncoming()
                    } else if receivingFileID == nil {
                        if let incoming {
                            sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "对端有更新的剪贴板内容"))
                        } else if let pendingFileOffer {
                            sendJSON(.clipboardCancel, ClipboardReceipt(revision: pendingFileOffer.begin.revision, sequence: 0, reason: "对端有更新的剪贴板内容"))
                        } else if let applying {
                            sendJSON(.clipboardCancel, ClipboardReceipt(revision: applying.revision, sequence: 0, reason: "对端有更新的剪贴板内容"))
                        }
                        discardIncoming(reason: .superseded)
                    }
                    switch manifest.kind {
                    case .text:
                        onStatus?("对端已复制文字，粘贴时按需拉取")
                    case .png:
                        onStatus?("对端已复制图片，粘贴时按需拉取")
                    case .files:
                        break
                    }
                    onManifest?(manifest)
                case .clipboardPull:
                    let request = try Wire.readJSON(ClipboardPullRequest.self, message.payload)
                    guard allowsOnDemandClipboard else { throw DeskError.invalid("对端未协商按需剪贴板") }
                    guard request.kind != .files || allowsPhysicalFilePaste else {
                        throw DeskError.invalid("按需剪贴板拉取类型无效")
                    }
                    guard let manifest = announcedManifest, manifest.revision == request.revision, manifest.kind == request.kind,
                          let onPullRequested else {
                        sendJSON(.clipboardCancel, ClipboardReceipt(revision: request.revision, sequence: 0, reason: "剪贴板内容已更新或不可用"))
                        return
                    }
                    if request.kind == .files {
                        guard requestedLocalFiles?.request.revision != request.revision else { return }
                        requestedLocalFiles = (request, false)
                    }
                    onPullRequested(request)
                case .clipboardBegin: try begin(Wire.readJSON(ClipboardBegin.self, message.payload))
                case .clipboardEntry: try entry(Wire.readJSON(ClipboardEntry.self, message.payload))
                case .clipboardChunk: try chunk(message.payload)
                case .clipboardEnd: try end(Wire.readJSON(ClipboardReceipt.self, message.payload))
                case .clipboardReceipt:
                    let receipt = try Wire.readJSON(ClipboardReceipt.self, message.payload)
                    let matchedFile = (fileOutgoing?.revision == receipt.revision)
                    guard let activeOutgoing = matchedFile ? fileOutgoing : (outgoing?.revision == receipt.revision ? outgoing : nil) else { return }
                    guard receipt.sequence <= activeOutgoing.sequence else { throw DeskError.invalid("剪贴板确认序号超出发送范围") }
                    if let acknowledged = activeOutgoing.acknowledged {
                        guard receipt.sequence > acknowledged else { return }
                        guard activeOutgoing.windowed || receipt.sequence == activeOutgoing.sequence else { return }
                    } else {
                        guard receipt.sequence == 0 else { throw DeskError.invalid("剪贴板开始确认无效") }
                    }
                    activeOutgoing.acknowledged = receipt.sequence
                    activeOutgoing.updated = SessionClock.now
                    if activeOutgoing.ending, receipt.sequence == activeOutgoing.sequence {
                        if matchedFile { self.fileOutgoing = nil } else { self.outgoing = nil }
                        activeOutgoing.completion(true)
                        if activeOutgoing.isFile {
                            onFileResult?(ClipboardFileResult(direction: .sending, outcome: .completed,
                                message: activeOutgoing.explicitDrop ? "拖拽文件已发送，对端已保存" : "文件已发送，对端已确认接收"))
                        }
                        onStatus?(activeOutgoing.explicitDrop ? "拖拽文件已发送" : "剪贴板已同步")
                    } else { try fillWindow(activeOutgoing) }
                case .clipboardCancel:
                    let receipt = try Wire.readJSON(ClipboardReceipt.self, message.payload)
                    if remoteFileManifest?.revision == receipt.revision {
                        invalidateFilePaste(reason: receipt.reason ?? "对端取消文件复制", notify: false)
                    }
                    if announcedManifest?.revision == receipt.revision {
                        withdrawLocalFiles(reason: receipt.reason ?? "对端取消文件复制")
                        announcedManifest = nil
                        onManifestInvalidated?(receipt.revision)
                    }
                    if let pull = activePull, pull.revision == receipt.revision || pull.streamRevision == receipt.revision {
                        activePull = nil
                        pull.settle(nil)
                    }
                    let preservedPullID = activePull?.requestID
                    if applyingFile?.revision == receipt.revision {
                        discardFileIncoming(reason: .cancelled, message: receipt.reason ?? "文件接收已取消")
                        onStatus?(receipt.reason ?? "文件接收已取消")
                    }
                    if applying?.revision == receipt.revision {
                        if allowsDecoupledFileTransfer {
                            discardClipboardIncoming(preservePullID: preservedPullID)
                        } else {
                            discardIncoming(reason: .cancelled, message: receipt.reason ?? "剪贴板接收已取消", preservePullID: preservedPullID)
                        }
                        onStatus?(receipt.reason ?? "剪贴板接收已取消")
                    }
                    if fileOutgoing?.revision == receipt.revision {
                        cancelFileOutgoing(receipt.reason ?? "对端取消接收文件", notify: false)
                        onStatus?(receipt.reason ?? "文件发送已取消")
                    }
                    if outgoing?.revision == receipt.revision {
                        cancelOutgoing(receipt.reason ?? "对端取消同步", notify: false)
                        onStatus?(receipt.reason ?? "剪贴板同步已取消")
                    }
                    if fileIncoming?.begin.revision == receipt.revision {
                        discardFileIncoming(reason: .cancelled, message: receipt.reason ?? "文件接收已取消")
                        onStatus?(receipt.reason ?? "文件接收已取消")
                    } else if pendingFileOffer?.begin.revision == receipt.revision {
                        if pendingFileOffer?.begin.independentFileLane == true {
                            discardFileIncoming(reason: .cancelled, message: receipt.reason ?? "文件接收已取消")
                        } else {
                            discardIncoming(reason: .cancelled, message: receipt.reason ?? "剪贴板接收已取消", preservePullID: preservedPullID)
                        }
                        onStatus?(receipt.reason ?? "剪贴板接收已取消")
                    } else if incoming?.begin.revision == receipt.revision {
                        if allowsDecoupledFileTransfer, incoming?.begin.type != "files" {
                            discardClipboardIncoming(preservePullID: preservedPullID)
                        } else {
                            discardIncoming(reason: .cancelled, message: receipt.reason ?? "剪贴板接收已取消", preservePullID: preservedPullID)
                        }
                        onStatus?(receipt.reason ?? "剪贴板接收已取消")
                    }
                default: break
                }
            } catch {
                if singleFileReceiveLimit != nil, fileIncoming == nil, incoming == nil, pendingFileOffer == nil {
                    onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .failed,
                                                       message: error.localizedDescription))
                }
                onStatus?("剪贴板同步失败：\(error.localizedDescription)")
                invalidateFilePaste(reason: error.localizedDescription)
                if let incoming { sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: error.localizedDescription)) }
                if let fileIncoming { sendJSON(.clipboardCancel, ClipboardReceipt(revision: fileIncoming.begin.revision, sequence: fileIncoming.sequence, reason: error.localizedDescription)) }
                if let pendingFileOffer { sendJSON(.clipboardCancel, ClipboardReceipt(revision: pendingFileOffer.begin.revision, sequence: 0, reason: error.localizedDescription)) }
                discardFileIncoming(reason: .failed, message: "文件接收失败：\(error.localizedDescription)")
                discardIncoming(reason: .failed, message: "文件接收失败：\(error.localizedDescription)")
                cancelFileOutgoing(error.localizedDescription, outcome: .failed)
                cancelOutgoing(error.localizedDescription, outcome: .failed)
            }
        }
    }

    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            stopped = true
            timer?.cancel(); timer = nil
            invalidateFilePaste(reason: "连接结束", notify: false, ending: .stopped)
            announcedManifest = nil
            requestedLocalFiles = nil
            cancelFileOutgoing("连接结束", notify: false, outcome: nil)
            cancelOutgoing("连接结束", notify: false, outcome: nil)
            discardFileIncoming(reason: .stopped)
            discardIncoming(reason: .stopped)
            if let pull = activePull {
                activePull = nil
                pull.settle(nil)
            }
            partialStorage = nil
            completion?()
        }
    }

    private func sendJSON<T: Encodable>(_ kind: MessageKind, _ value: T) {
        do { onSend?(try Wire.json(kind, value)) } catch { onStatus?(error.localizedDescription) }
    }

    private static func totalBytes(_ parts: [Part]) throws -> UInt64 {
        try parts.reduce(UInt64(0)) { total, part in
            let sum = total.addingReportingOverflow(part.size)
            guard !sum.overflow else { throw DeskError.invalid("文件总大小溢出") }
            return sum.partialValue
        }
    }

    private static func plan(_ payload: ClipboardPayload, storage: URL) throws -> (String, [Part]) {
        switch payload {
        case .text(let data), .png(let data):
            let type: String
            if case .text = payload { type = "text" } else { type = "png" }
            try ClipboardAutomaticLimits.validate(type: type, bytes: UInt64(data.count))
            return (type, [Part(path: "content", directory: false, size: UInt64(data.count), mode: 0o600,
                                modified: Date(), url: nil, data: data)])
        case .files(let urls):
            guard !urls.isEmpty else { throw DeskError.invalid("没有可同步的文件") }
            guard urls.count <= Self.maximumFileEntries else { throw DeskError.invalid("文件数量超过 200000 项，请先压缩后再复制") }
            var parts: [Part] = []
            var roots = Set<String>()
            var pending: [(URL, String)] = []
            for url in urls.reversed() {
                guard url.isFileURL, roots.insert(url.lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                    throw DeskError.invalid("所选文件有重复名称，请先放入不同文件夹")
                }
                pending.append((url, url.lastPathComponent))
            }
            while let (next, relative) = pending.popLast() {
                try Task.checkCancellation()
                var url = next
                url.removeAllCachedResourceValues()
                _ = try ClipboardPaths.destination(root: storage, relative: relative)
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                    throw DeskError.invalid("暂不支持符号链接或特殊文件，请先压缩再复制：\(url.lastPathComponent)")
                }
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let directory = values.isDirectory == true
                guard let size = directory ? 0 : values.fileSize, size >= 0 else { throw DeskError.invalid("无法确认文件大小") }
                parts.append(Part(path: relative, directory: directory, size: UInt64(size),
                                  mode: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600,
                                  modified: values.contentModificationDate ?? Date(timeIntervalSince1970: 0), url: url, data: nil))
                guard parts.count <= Self.maximumFileEntries else { throw DeskError.invalid("文件数量超过 200000 项，请先压缩后再复制") }
                if directory {
                    let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                    pending.append(contentsOf: children.sorted { $0.lastPathComponent > $1.lastPathComponent }.map { ($0, relative + "/" + $0.lastPathComponent) })
                }
            }
            return ("files", parts)
        }
    }

    private func matchesAppliedFiles(_ parts: [Part]) -> Bool {
        guard let appliedFiles, appliedFiles.count == parts.count else { return false }
        let current = parts.sorted { $0.path < $1.path }
        let applied = appliedFiles.sorted { $0.path < $1.path }
        return zip(current, applied).allSatisfy { left, right in
            left.path == right.path && left.url?.standardizedFileURL == right.url?.standardizedFileURL
                && left.directory == right.directory && left.size == right.size
                && left.mode == right.mode && left.modified == right.modified
        }
    }

    private func rememberAppliedFiles(_ payload: ClipboardPayload) {
        if case .files = payload { appliedFiles = (try? Self.plan(payload, storage: storage))?.1 }
        else if !allowsDecoupledFileTransfer { appliedFiles = nil }
    }

    private func fillWindow(_ transfer: Outgoing) throws {
        guard let acknowledged = transfer.acknowledged else { return }
        let credit = transfer.maxWindowMessages
        while !transfer.ending, transfer.sequence - acknowledged < credit { try advance(transfer) }
    }

    private func advance(_ transfer: Outgoing) throws {
        guard sessionAuthorized() else { throw DeskError.invalid("桌面会话授权已失效") }
        transfer.sequence &+= 1
        if transfer.remaining > 0 {
            let part = transfer.parts[transfer.index]
            let count = Int(min(UInt64(transfer.windowed ? Self.windowChunkSize : Self.chunkSize), transfer.remaining))
            let bytes: Data
            if let data = part.data { bytes = data.subdata(in: transfer.offset..<(transfer.offset + count)) }
            else { bytes = try transfer.handle?.read(upToCount: count) ?? Data() }
            guard !bytes.isEmpty, bytes.count <= count else { throw DeskError.invalid("源文件已变化或无法继续读取") }
            transfer.remaining -= UInt64(bytes.count)
            transfer.offset += bytes.count
            transfer.transferred += UInt64(bytes.count)
            let now = SessionClock.now
            if now - transfer.progressAt > 0.5 {
                transfer.progressAt = now
                onStatus?("正在发送：\(ByteCountFormatter.string(fromByteCount: Int64(clamping: transfer.transferred), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(clamping: transfer.total), countStyle: .file))")
            }
            var payload = Data()
            payload.put(transfer.revision.counter)
            var uuid = transfer.revision.origin.uuid
            withUnsafeBytes(of: &uuid) { payload.append(contentsOf: $0) }
            payload.put(transfer.sequence)
            payload.append(bytes)
            onSend?(Message(.clipboardChunk, payload))
            return
        }
        if transfer.index >= 0 { try validateSource(transfer.parts[transfer.index]) }
        try transfer.handle?.close(); transfer.handle = nil
        transfer.index += 1
        if transfer.index < transfer.parts.count {
            let part = transfer.parts[transfer.index]
            if !part.directory, let url = part.url {
                try validateSource(part)
                let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
                guard descriptor >= 0 else { throw DeskError.system("无法读取源文件", errno) }
                transfer.handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            }
            transfer.remaining = part.size
            transfer.offset = 0
            sendJSON(.clipboardEntry, ClipboardEntry(revision: transfer.revision, sequence: transfer.sequence,
                path: part.path, directory: part.directory, bytes: part.size, mode: part.mode, modified: part.modified.timeIntervalSince1970))
        } else {
            transfer.ending = true
            sendJSON(.clipboardEnd, ClipboardReceipt(revision: transfer.revision, sequence: transfer.sequence, reason: nil))
        }
    }

    private func validateSource(_ part: Part) throws {
        guard let url = part.url, !part.directory else { return }
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard values[.type] as? FileAttributeType == .typeRegular,
              (values[.size] as? NSNumber)?.uint64Value == part.size,
              values[.modificationDate] as? Date == part.modified else {
            throw DeskError.invalid("源文件在等待确认或复制期间发生变化，请重新复制")
        }
    }

    private func rejectByPolicy(revision: ClipboardRevision) {
        let reason = "会话权限不允许此方向或类型的数据传输"
        sendJSON(.clipboardCancel, ClipboardReceipt(revision: revision, sequence: 0, reason: reason))
        onStatus?(reason)
    }

    private func begin(_ value: ClipboardBegin) throws {
        clock = max(clock, value.revision.counter)
        guard value.type == "files" ? policy.receiveFiles : policy.receiveClipboard else {
            rejectByPolicy(revision: value.revision)
            return
        }
        if let limit = singleFileReceiveLimit {
            guard value.type == "files", value.count == 1, value.bytes > 0, value.bytes <= limit,
                  let names = value.names, names.count == 1, let name = names.first else {
                throw DeskError.invalid("接收任务只允许一个符合大小限制的文件")
            }
            try FileTransferPath.validateName(name)
        }
        guard value.independentFileLane != true || (allowsDecoupledFileTransfer && value.type == "files") else {
            throw DeskError.invalid("对端未协商独立文件传输通道")
        }
        guard value.explicitDrop != true || value.independentFileLane == true || (allowsPhysicalFilePaste && value.type == "files") else {
            throw DeskError.invalid("拖拽文件传输标记无效")
        }
        if pendingFileOffer?.begin.revision == value.revision { return }
        var sourceManifest: ClipboardRevision?
        var promisedNames: [String]?
        if let pullID = value.pullRequestID {
            guard allowsOnDemandClipboard else {
                throw DeskError.invalid("对端未协商按需剪贴板")
            }
            if value.type == "files" {
                guard allowsPhysicalFilePaste else { throw DeskError.invalid("按需拉取仅支持文字或图片") }
                guard value.explicitDrop != true else { throw DeskError.invalid("拖拽文件不能标记为粘贴请求") }
                guard let pending = pendingFilePull, pending.request.requestID == pullID,
                      value.revision.origin == pending.request.revision.origin,
                      value.revision > pending.request.revision else {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: "文件粘贴请求已失效"))
                    return
                }
                promisedNames = remoteFileManifest?.fileRootNames
                let mismatch: String?
                if let count = remoteFileManifest?.fileRootCount, value.rootCount != count {
                    mismatch = "文件根项目数量与粘贴清单不一致"
                } else if let promisedNames, let preview = value.names,
                          preview != promisedNames.prefix(preview.count).map(Self.previewName) {
                    mismatch = "文件名称与粘贴清单不一致"
                } else {
                    mismatch = nil
                }
                if let mismatch {
                    invalidateFilePaste(reason: mismatch, notify: false)
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: mismatch))
                    onStatus?(mismatch)
                    return
                }
                sourceManifest = pending.request.revision
            } else {
                guard let pull = activePull, !pull.isFinished, pull.requestID == pullID, pull.kind.rawValue == value.type else {
                    sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: "按需粘贴请求已失效"))
                    return
                }
            }
        } else if value.type == "files", value.explicitDrop != true, allowsPhysicalFilePaste {
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: "尚未请求粘贴文件"))
            return
        }
        let useFileLane = value.independentFileLane == true || (allowsDecoupledFileTransfer && value.type == "files")
        if let current = useFileLane ? newestFile : newest, value.revision <= current {
            let reason = useFileLane ? "已有更新的文件传输" : "已有更新的剪贴板内容"
            if sourceManifest != nil { invalidateFilePaste(reason: reason, notify: false) }
            if let pullID = value.pullRequestID, let pull = activePull, pull.requestID == pullID, !useFileLane {
                activePull = nil
                pull.settle(nil)
            }
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: reason))
            return
        }
        guard ["text", "png", "files"].contains(value.type), value.count > 0, value.sequence == 0,
              value.type == "files" || value.count == 1,
              value.names == nil || (value.names!.count <= 3 && value.names!.allSatisfy { $0.utf8.count <= 256 }),
              value.type != "files" || value.names == nil || value.names!.count <= min(3, value.rootCount ?? value.count),
              value.rootCount == nil || (value.rootCount! > 0 && value.rootCount! <= value.count) else {
            throw DeskError.invalid("剪贴板传输信息无效")
        }
        do {
            if value.type == "files", value.count > Self.maximumFileEntries {
                throw DeskError.invalid("文件数量超过 200000 项，请先压缩后再复制")
            }
            if value.type == "files", value.bytes > UInt64(Int64.max) {
                throw DeskError.invalid("剪贴板传输信息无效")
            }
            try ClipboardAutomaticLimits.validate(type: value.type, bytes: value.bytes)
        }
        catch {
            if sourceManifest != nil { invalidateFilePaste(reason: error.localizedDescription, notify: false) }
            if let pullID = value.pullRequestID, activePull?.requestID == pullID {
                let failedPull = activePull
                activePull = nil
                failedPull?.settle(nil)
            }
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: error.localizedDescription))
            if value.type == "files" {
                onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .failed, message: error.localizedDescription))
            }
            onStatus?(error.localizedDescription)
            return
        }
        guard value.chunkWindow != true || allowsChunkWindow else { throw DeskError.invalid("对端未协商剪贴板传输窗口") }
        if !useFileLane, value.pullRequestID == nil {
            invalidateFilePaste(reason: "对端有更新的剪贴板内容")
            if let previous = announcedManifest {
                withdrawLocalFiles(reason: "对端有更新的剪贴板内容")
                announcedManifest = nil
                onManifestInvalidated?(previous.revision)
            }
        } else if useFileLane, value.type == "files", sourceManifest == nil {
            invalidateFilePaste(reason: "对端有更新的文件传输")
        }
        if useFileLane {
            newestFile = value.revision
            cancelFileOutgoing("对端有更新的文件传输")
            discardFileIncoming(reason: .superseded)
        } else if allowsDecoupledFileTransfer {
            newest = value.revision
            cancelOutgoing("对端有更新的剪贴板内容")
            discardClipboardIncoming(preservePullID: value.pullRequestID)
        } else {
            newest = value.revision
            cancelOutgoing("对端有更新的剪贴板内容")
            discardIncoming(reason: .superseded, preservePullID: value.pullRequestID)
        }
        if let pullID = value.pullRequestID, let pull = activePull, pull.requestID == pullID {
            pull.streamRevision = value.revision
            pull.touch()
        }
        if value.type == "files" { onFileTransferStarted?() }
        if value.type == "files", requireFileApproval {
            let id = UUID()
            let created = SessionClock.now
            pendingFileOffer = (id, value, created, sourceManifest, promisedNames)
            if let sourceManifest {
                pendingFilePull = nil
                onFilePasteRequestEnded?(sourceManifest, true)
            }
            ensureTimer()
            onFileOffer?(ClipboardFileOffer(id: id, names: value.names ?? [], count: value.rootCount ?? value.count,
                bytes: value.bytes, entryCount: value.count, createdUptime: created,
                isExplicitDrop: value.explicitDrop == true, sourceManifest: sourceManifest))
            onStatus?(value.explicitDrop == true ? "收到拖拽文件传输请求，确认接收后才会下载（90 秒内）" : "收到文件复制请求，确认接收后才会下载（90 秒内）")
            return
        }
        do { try startReceiving(value) }
        catch {
            if let pullID = value.pullRequestID, activePull?.requestID == pullID {
                let failedPull = activePull
                activePull = nil
                failedPull?.settle(nil)
            }
            sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: 0, reason: error.localizedDescription))
            if value.type == "files" {
                onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .failed,
                    message: "文件接收未启动：\(error.localizedDescription)"))
            }
            throw error
        }
    }

    private func startReceiving(_ value: ClipboardBegin, sourceManifest: ClipboardRevision? = nil, rootNames: [String]? = nil) throws {
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard value.bytes <= (try availableCapacity(storage)) else {
            throw DeskError.invalid("接收目录可用磁盘空间不足，未下载文件内容")
        }
        if partialStorage == nil { partialStorage = try ClipboardPartialStorage(storage: storage) }
        guard let partialStorage else { throw DeskError.invalid("接收目录未准备好") }
        let folder = partialStorage.directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let useFileLane = value.independentFileLane == true || (allowsDecoupledFileTransfer && value.type == "files")
        let reception = Incoming(begin: value, directory: folder, sourceManifest: sourceManifest, rootNames: rootNames)
        if useFileLane { fileIncoming = reception } else { incoming = reception }
        if value.type == "files" {
            let id = UUID()
            receivingFileID = id
            onFileReceptionChanged?(id)
        }
        ensureTimer()
        acknowledge(value.revision, 0)
        onStatus?(value.explicitDrop == true
            ? "正在接收拖拽文件：\(ByteCountFormatter.string(fromByteCount: Int64(clamping: value.bytes), countStyle: .file))"
            : "正在接收剪贴板：\(ByteCountFormatter.string(fromByteCount: Int64(clamping: value.bytes), countStyle: .file))")
    }

    private func entry(_ value: ClipboardEntry) throws {
        guard pendingFileOffer?.begin.revision != value.revision else { throw DeskError.invalid("尚未确认接收文件") }
        let activeIncoming = (fileIncoming?.begin.revision == value.revision) ? fileIncoming
            : (incoming?.begin.revision == value.revision ? incoming : nil)
        guard let activeIncoming else { return }
        guard value.sequence == activeIncoming.sequence + 1, activeIncoming.remaining == 0,
              activeIncoming.entries.count < activeIncoming.begin.count, value.modified.isFinite,
              value.mode >= 0, value.mode <= 0o7777, activeIncoming.received <= activeIncoming.begin.bytes,
              value.bytes <= activeIncoming.begin.bytes - activeIncoming.received,
              !value.directory || value.bytes == 0 else { throw DeskError.invalid("文件传输顺序或参数无效") }
        if singleFileReceiveLimit != nil,
           value.directory || value.path != activeIncoming.begin.names?.first {
            throw DeskError.invalid("文件名与已确认的接收任务不一致")
        }
        try activeIncoming.handle?.close(); activeIncoming.handle = nil
        let url = try ClipboardPaths.destination(root: activeIncoming.directory, relative: value.path)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw DeskError.invalid("接收的文件路径重复") }
        let root = String(value.path.split(separator: "/")[0])
        if activeIncoming.roots.last != root {
            guard !activeIncoming.roots.contains(root), value.path == root,
                  activeIncoming.begin.rootCount == nil || activeIncoming.roots.count < activeIncoming.begin.rootCount!,
                  activeIncoming.begin.names == nil || activeIncoming.roots.count >= activeIncoming.begin.names!.count
                    || Self.previewName(root) == activeIncoming.begin.names![activeIncoming.roots.count] else {
                throw DeskError.invalid("文件内容与确认信息不一致")
            }
            if let names = activeIncoming.rootNames {
                let index = activeIncoming.roots.count
                guard names.indices.contains(index), names[index] == root else {
                    throw DeskError.invalid("文件内容与粘贴清单的根名称不一致")
                }
            }
            activeIncoming.roots.append(root)
        }
        if value.directory { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        else {
            let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw DeskError.system("无法创建接收文件，请检查可用磁盘空间", errno) }
            activeIncoming.handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        activeIncoming.entries.append(value)
        activeIncoming.remaining = value.bytes
        activeIncoming.sequence = value.sequence
        activeIncoming.updated = SessionClock.now
        if activePull?.streamRevision == value.revision {
            activePull?.touch(now: activeIncoming.updated)
        }
        acknowledge(value.revision, value.sequence)
    }

    private func chunk(_ data: Data) throws {
        var reader = ByteReader(data)
        let counter: UInt64 = try reader.take()
        let uuidBytes = try reader.bytes(16)
        let uuid = uuidBytes.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        let revision = ClipboardRevision(counter: counter, origin: UUID(uuid: uuid))
        let sequence: UInt64 = try reader.take()
        guard pendingFileOffer?.begin.revision != revision else { throw DeskError.invalid("尚未确认接收文件") }
        let activeIncoming = (fileIncoming?.begin.revision == revision) ? fileIncoming
            : (incoming?.begin.revision == revision ? incoming : nil)
        guard let activeIncoming else { return }
        let maximumChunk = activeIncoming.begin.chunkWindow == true ? Self.windowChunkSize : Self.chunkSize
        guard sequence == activeIncoming.sequence + 1, reader.remaining > 0, reader.remaining <= maximumChunk,
              UInt64(reader.remaining) <= activeIncoming.remaining, let handle = activeIncoming.handle else { throw DeskError.invalid("文件分块顺序或长度无效") }
        let bytes = try reader.bytes(reader.remaining)
        try handle.write(contentsOf: bytes)
        activeIncoming.remaining -= UInt64(bytes.count)
        activeIncoming.received += UInt64(bytes.count)
        activeIncoming.sequence = sequence
        activeIncoming.updated = SessionClock.now
        if activePull?.streamRevision == revision {
            activePull?.touch(now: activeIncoming.updated)
        }
        if activeIncoming.updated - activeIncoming.progressAt > 0.5 {
            activeIncoming.progressAt = activeIncoming.updated
            onStatus?("正在接收：\(ByteCountFormatter.string(fromByteCount: Int64(clamping: activeIncoming.received), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(clamping: activeIncoming.begin.bytes), countStyle: .file))")
        }
        acknowledge(revision, sequence)
    }

    private func end(_ value: ClipboardReceipt) throws {
        guard pendingFileOffer?.begin.revision != value.revision else { throw DeskError.invalid("尚未确认接收文件") }
        let matchedFileLane = (fileIncoming?.begin.revision == value.revision)
        guard let activeIncoming = matchedFileLane ? fileIncoming
                : (incoming?.begin.revision == value.revision ? incoming : nil) else { return }
        guard value.sequence == activeIncoming.sequence + 1, activeIncoming.remaining == 0,
              activeIncoming.entries.count == activeIncoming.begin.count,
              activeIncoming.received == activeIncoming.begin.bytes else { throw DeskError.invalid("文件传输尚未完整结束") }
        if activeIncoming.begin.type == "files", let rootCount = activeIncoming.begin.rootCount {
            guard activeIncoming.roots.count == rootCount else { throw DeskError.invalid("文件传输尚未完整结束") }
        }
        try activeIncoming.handle?.close(); activeIncoming.handle = nil
        for entry in activeIncoming.entries.reversed() {
            let url = try ClipboardPaths.destination(root: activeIncoming.directory, relative: entry.path)
            let mode = (entry.mode & 0o777) | (entry.directory ? 0o700 : 0o600)
            try FileManager.default.setAttributes([.posixPermissions: mode, .modificationDate: Date(timeIntervalSince1970: entry.modified)], ofItemAtPath: url.path)
        }
        guard sessionAuthorized() else { throw DeskError.invalid("桌面会话授权已失效") }
        let payload: ClipboardPayload
        if activeIncoming.begin.type == "files" {
            let complete = storage.appendingPathComponent("received", isDirectory: true)
            try FileManager.default.createDirectory(at: complete, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let destination = complete.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.moveItem(at: activeIncoming.directory, to: destination)
            let roots = activeIncoming.roots.map { destination.appendingPathComponent($0) }
            payload = .files(roots)
            if let revision = activeIncoming.sourceManifest { onFilePasteResolved?(revision, roots) }
        } else {
            let data = try Data(contentsOf: activeIncoming.directory.appendingPathComponent("content"), options: .mappedIfSafe)
            if activeIncoming.begin.type == "text" {
                guard String(data: data, encoding: .utf8) != nil else { throw DeskError.invalid("文字编码无效") }
                payload = .text(data)
            } else { payload = .png(data) }
            try? FileManager.default.removeItem(at: activeIncoming.directory)
        }
        if matchedFileLane { self.fileIncoming = nil } else { self.incoming = nil }
        if activeIncoming.begin.type != "files", let pullID = activeIncoming.begin.pullRequestID {
            guard let pull = activePull, !pull.isFinished, pull.requestID == pullID else {
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: value.sequence, reason: "按需粘贴请求已结束"))
                return
            }
            activePull = nil
            switch payload {
            case .text:
                acknowledge(value.revision, value.sequence)
                onStatus?("剪贴板按需同步完成")
                pull.settle(payload)
            case .png(let pngData):
                if let validatePulledPNG {
                    pull.touch()
                    pullValidationQueue.async { [weak self] in
                        let valid = validatePulledPNG(pngData)
                        guard let self else {
                            pull.settle(nil)
                            return
                        }
                        self.queue.async {
                            guard !self.stopped, self.sessionAuthorized(), !pull.isFinished else {
                                pull.settle(nil)
                                return
                            }
                            if valid {
                                self.acknowledge(value.revision, value.sequence)
                                self.onStatus?("剪贴板按需同步完成")
                                pull.settle(.png(pngData))
                            } else {
                                self.sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: value.sequence, reason: "接收的图片无法识别"))
                                self.onStatus?("接收的图片无法识别")
                                pull.settle(nil)
                            }
                        }
                    }
                } else {
                    acknowledge(value.revision, value.sequence)
                    onStatus?("剪贴板按需同步完成")
                    pull.settle(payload)
                }
            case .files:
                sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: value.sequence, reason: "按需拉取不支持文件"))
                pull.settle(nil)
            }
            return
        }
        let files: [URL]
        if case .files(let urls) = payload { files = urls } else { files = [] }
        if activeIncoming.begin.type == "files", activeIncoming.begin.explicitDrop == true {
            if let onExplicitFilesReceived {
                onExplicitFilesReceived(files)
            } else if onApplyWithPermit == nil && onApply == nil {
                onReceive?(payload)
            }
            acknowledge(value.revision, value.sequence)
            onStatus?("拖拽文件接收完成，已保存到接收目录")
            onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .completed,
                message: "拖拽文件接收完成", files: files))
            finishFileReception()
            return
        }
        if onApplyWithPermit != nil || onApply != nil {
            let permit = onApplyWithPermit == nil ? nil : ClipboardApplyPermit()
            if let permit {
                if matchedFileLane { applyingFile = (value.revision, permit, files) }
                else { applying = (value.revision, permit, files) }
            }
            let completion: (Bool) -> Void = { [weak self] accepted in
                guard let self else { return }
                self.queue.async {
                    let expectedRevision = matchedFileLane ? self.newestFile : self.newest
                    guard !self.stopped, expectedRevision == value.revision else { return }
                    if let permit {
                        if matchedFileLane {
                            guard self.applyingFile?.permit === permit else { return }
                            permit.invalidate(); self.applyingFile = nil
                        } else {
                            guard self.applying?.permit === permit else { return }
                            permit.invalidate(); self.applying = nil
                        }
                    }
                    if accepted {
                        self.rememberAppliedFiles(payload)
                        self.acknowledge(value.revision, value.sequence)
                        self.onStatus?("剪贴板接收完成，可以粘贴")
                    } else {
                        self.sendJSON(.clipboardCancel, ClipboardReceipt(revision: value.revision, sequence: value.sequence, reason: "无法写入对端系统剪贴板"))
                        self.onStatus?("无法写入系统剪贴板")
                    }
                    if !files.isEmpty {
                        self.onFileResult?(ClipboardFileResult(direction: .receiving, outcome: accepted ? .completed : .failed,
                            message: accepted ? "文件接收完成" : "文件已保存，但无法写入系统剪贴板", files: files))
                    }
                    if matchedFileLane || !files.isEmpty {
                        self.finishFileReception()
                    }
                }
            }
            if let onApplyWithPermit, let permit { onApplyWithPermit(payload, permit, completion) }
            else { onApply?(payload, completion) }
        } else {
            onReceive?(payload)
            rememberAppliedFiles(payload)
            acknowledge(value.revision, value.sequence)
            onStatus?("剪贴板接收完成，可以粘贴")
            if !files.isEmpty {
                onFileResult?(ClipboardFileResult(direction: .receiving, outcome: .completed,
                    message: "文件接收完成", files: files))
            }
            if matchedFileLane || !files.isEmpty {
                finishFileReception()
            }
        }
    }

    private func acknowledge(_ revision: ClipboardRevision, _ sequence: UInt64) {
        sendJSON(.clipboardReceipt, ClipboardReceipt(revision: revision, sequence: sequence, reason: nil))
    }

    private func cancelOutgoing(_ reason: String, notify: Bool = true, outcome: ClipboardFileResult.Outcome? = .cancelled) {
        guard let outgoing else { return }
        self.outgoing = nil
        if notify { sendJSON(.clipboardCancel, ClipboardReceipt(revision: outgoing.revision, sequence: outgoing.sequence, reason: reason)) }
        outgoing.completion(false)
        if outgoing.isFile, let outcome {
            onFileResult?(ClipboardFileResult(direction: .sending, outcome: outcome, message: reason))
        }
    }

    private func cancelFileOutgoing(_ reason: String, notify: Bool = true, outcome: ClipboardFileResult.Outcome? = .cancelled) {
        guard let fileOutgoing else { return }
        self.fileOutgoing = nil
        if notify { sendJSON(.clipboardCancel, ClipboardReceipt(revision: fileOutgoing.revision, sequence: fileOutgoing.sequence, reason: reason)) }
        fileOutgoing.completion(false)
        if let outcome {
            onFileResult?(ClipboardFileResult(direction: .sending, outcome: outcome, message: reason))
        }
    }

    private func finishFileOffer(_ reason: ClipboardFileOfferEndReason) {
        guard let pending = pendingFileOffer else { return }
        pendingFileOffer = nil
        if let source = pending.sourceManifest {
            if remoteFileManifest?.revision == source {
                remoteFileManifest = nil
                if reason != .accepted { onManifestInvalidated?(source) }
            }
            if reason != .accepted { onFilePasteResolved?(source, nil) }
        }
        onFileOfferEnded?(pending.id, reason)
        onFileOffer?(nil)
    }

    private func discardClipboardIncoming(preservePullID: UUID? = nil) {
        sendPreparation = nil
        applying?.permit.invalidate(); applying = nil
        if let pull = activePull, pull.requestID != preservePullID {
            activePull = nil
            pull.settle(nil)
        }
        if let incoming {
            if let source = incoming.sourceManifest { onFilePasteResolved?(source, nil) }
            try? incoming.handle?.close(); incoming.handle = nil
            try? FileManager.default.removeItem(at: incoming.directory)
            self.incoming = nil
        }
    }

    private func discardFileIncoming(reason: ClipboardFileOfferEndReason, message: String? = nil) {
        let wasFile = fileIncoming != nil || pendingFileOffer != nil || receivingFileID != nil || applyingFile != nil
        let files = applyingFile?.files ?? []
        applyingFile?.permit.invalidate(); applyingFile = nil
        finishFileOffer(reason)
        finishFileReception()
        if let fileIncoming {
            if let source = fileIncoming.sourceManifest { onFilePasteResolved?(source, nil) }
            try? fileIncoming.handle?.close(); fileIncoming.handle = nil
            try? FileManager.default.removeItem(at: fileIncoming.directory)
            self.fileIncoming = nil
        }
        guard wasFile, reason != .stopped else { return }
        let outcome: ClipboardFileResult.Outcome = reason == .failed || reason == .timedOut ? .failed : .cancelled
        onFileResult?(ClipboardFileResult(direction: .receiving, outcome: outcome,
            message: message ?? (reason == .superseded ? "文件接收已被新的文件替换" : "文件接收已取消"), files: files))
    }

    private func discardIncoming(reason: ClipboardFileOfferEndReason, message: String? = nil, preservePullID: UUID? = nil) {
        let wasFile = incoming?.begin.type == "files" || pendingFileOffer != nil || receivingFileID != nil
        let files = applying?.files ?? []
        sendPreparation = nil
        applying?.permit.invalidate(); applying = nil
        if let pull = activePull, pull.requestID != preservePullID {
            activePull = nil
            pull.settle(nil)
        }
        finishFileOffer(reason)
        finishFileReception()
        if let incoming {
            if let source = incoming.sourceManifest { onFilePasteResolved?(source, nil) }
            try? incoming.handle?.close(); incoming.handle = nil
            try? FileManager.default.removeItem(at: incoming.directory)
            self.incoming = nil
        }
        guard wasFile, reason != .stopped else { return }
        let outcome: ClipboardFileResult.Outcome = reason == .failed || reason == .timedOut ? .failed : .cancelled
        onFileResult?(ClipboardFileResult(direction: .receiving, outcome: outcome,
            message: message ?? (reason == .superseded ? "文件接收已被新的复制内容替换" : "文件接收已取消"), files: files))
    }

    private func finishFileReception() {
        guard receivingFileID != nil else { return }
        receivingFileID = nil
        onFileReceptionChanged?(nil)
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = SessionClock.now
            if let pending = self.pendingFilePull, now - pending.created > 90 {
                self.invalidateFilePaste(reason: "等待文件粘贴信息超时，请重新复制")
                self.onStatus?("等待文件粘贴信息超时，请重新复制")
            }
            if let outgoing = self.outgoing, now - outgoing.updated > 90 {
                self.cancelOutgoing("剪贴板传输确认超时", outcome: .failed)
                self.onStatus?("剪贴板同步超时，请重新复制")
            }
            if let fileOutgoing = self.fileOutgoing, now - fileOutgoing.updated > 90 {
                self.cancelFileOutgoing("文件传输确认超时", outcome: .failed)
                self.onStatus?("文件传输超时，请重试")
            }
            if let incoming = self.incoming, now - incoming.updated > 90 {
                self.sendJSON(.clipboardCancel, ClipboardReceipt(revision: incoming.begin.revision, sequence: incoming.sequence, reason: "接收超时"))
                if self.allowsDecoupledFileTransfer, incoming.begin.type != "files" {
                    self.discardClipboardIncoming()
                } else {
                    self.discardIncoming(reason: .timedOut, message: "文件接收超时，请在发送端重新复制")
                }
                self.onStatus?("剪贴板接收超时")
            }
            if let fileIncoming = self.fileIncoming, now - fileIncoming.updated > 90 {
                self.sendJSON(.clipboardCancel, ClipboardReceipt(revision: fileIncoming.begin.revision, sequence: fileIncoming.sequence, reason: "接收超时"))
                self.discardFileIncoming(reason: .timedOut, message: "文件接收超时，请在发送端重试")
                self.onStatus?("文件接收超时")
            }
            if let pending = self.pendingFileOffer, now - pending.created > 90 {
                self.sendJSON(.clipboardCancel, ClipboardReceipt(revision: pending.begin.revision, sequence: 0, reason: "文件接收请求已过期，请重新复制"))
                if pending.begin.independentFileLane == true {
                    self.discardFileIncoming(reason: .timedOut, message: "文件接收请求已过期，未下载文件内容")
                } else {
                    self.discardIncoming(reason: .timedOut, message: "文件接收请求已过期，未下载文件内容")
                }
                self.onStatus?("文件接收请求已过期，未下载文件内容")
            }
        }
        self.timer = timer; timer.resume()
    }
    deinit { timer?.cancel() }
}
