import Foundation

public struct FileBrowserEntry: Codable, Equatable, Sendable, Identifiable {
    public enum EntryKind: String, Codable, Sendable { case volume, directory, file }

    public var id: String { path }
    public let name: String
    public let path: String
    public let kind: EntryKind
    public let size: UInt64
    public let modifiedAt: Double?
    public let typeLabel: String

    public init(name: String, path: String, kind: EntryKind, size: UInt64 = 0, modifiedAt: Double? = nil,
                typeLabel: String) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.typeLabel = typeLabel
    }
}

public struct FileDirectoryListing: Equatable, Sendable {
    public let path: String
    public let displayName: String
    public let parentPath: String?
    public let isVirtualRoot: Bool
    public let entries: [FileBrowserEntry]
    public let truncated: Bool
}

public struct FileTreeManifestEntry: Codable, Equatable, Sendable {
    public let relativePath: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modifiedAt: Double?
}

public struct FileTreeManifest: Equatable, Sendable {
    public let rootName: String
    public let entries: [FileTreeManifestEntry]

    public init(rootName: String, entries: [FileTreeManifestEntry]) throws {
        try FileTransferPath.validateName(rootName)
        guard let root = entries.first, root.relativePath.isEmpty,
              entries.count <= FileTransferControl.maximumTreeEntries else {
            throw DeskError.invalid("文件清单格式无效")
        }
        var directories: Set<String> = []
        var paths: Set<String> = []
        var total: UInt64 = 0
        for entry in entries {
            guard entry.size <= UInt64(Int64.max), entry.modifiedAt?.isFinite != false,
                  !entry.isDirectory || entry.size == 0,
                  paths.insert(entry.relativePath).inserted else {
                throw DeskError.invalid("文件清单项目无效")
            }
            if !entry.relativePath.isEmpty {
                let parts = try FileTransferPath.relativeComponents(entry.relativePath)
                guard directories.contains(parts.dropLast().joined(separator: "/")) else {
                    throw DeskError.invalid("文件清单缺少父目录")
                }
            }
            if entry.isDirectory { directories.insert(entry.relativePath) }
            let (next, overflow) = total.addingReportingOverflow(entry.size)
            guard !overflow else { throw DeskError.invalid("文件清单总大小超出范围") }
            total = next
        }
        self.rootName = rootName
        self.entries = entries
    }
}

public enum FileTransferAccessScope: Sendable {
    case userAndVolumes
    case directoryOnly(URL)

    public var title: String {
        switch self {
        case .userAndVolumes: "本机个人目录与磁盘卷"
        case .directoryOnly: "仅限接收文件目录"
        }
    }
}

public enum FileTransferControl: Codable, Equatable, Sendable {
    case hello(clientVersion: Int, clientName: String, deviceID: UUID?, distribution: Bool? = nil, checksums: Bool? = nil, unattendedV1: Bool? = nil)
    case welcome(serverVersion: Int, hostName: String, platform: String, scopeTitle: String, distribution: Bool? = nil, checksums: Bool? = nil)
    case requestDistribution(requestID: UUID, destination: String?, itemCount: Int)
    case distributionApproved(requestID: UUID, destination: String)
    case distributionRevoked(reason: String)
    case rejected(reason: String)
    // With no opt-in the response is the original single directoryListing.
    // Partial pages precede the final listing, in the same request scope.
    case listDirectory(requestID: UUID, path: String, paged: Bool? = nil)
    case directoryPage(requestID: UUID, offset: Int, entries: [FileBrowserEntry])
    case directoryListing(requestID: UUID, path: String, displayName: String, parentPath: String?, isVirtualRoot: Bool,
                          entries: [FileBrowserEntry], truncated: Bool)
    case createDirectory(requestID: UUID, parentPath: String, name: String)
    case ensureDirectory(requestID: UUID, parentPath: String, name: String)
    case directoryCreated(requestID: UUID, entry: FileBrowserEntry)
    case operationFailed(requestID: UUID, message: String)
    case statTree(requestID: UUID, sourcePath: String)
    case treeManifest(requestID: UUID, rootName: String, entries: [FileTreeManifestEntry])
    case treeManifestPage(requestID: UUID, rootName: String, entries: [FileTreeManifestEntry], final: Bool)
    case uploadBegin(transferID: UUID, destinationDirectory: String, relativePath: String, totalBytes: UInt64,
                     modifiedAt: Double?, resumeIfPartial: Bool, overwrite: Bool)
    case uploadReady(transferID: UUID, resumeOffset: UInt64, windowBytes: UInt32)
    case uploadAck(transferID: UUID, receivedOffset: UInt64)
    case uploadFinish(transferID: UUID, sha256: Data? = nil)
    case downloadBegin(transferID: UUID, sourcePath: String, resumeOffset: UInt64, windowBytes: UInt32)
    case downloadReady(transferID: UUID, totalBytes: UInt64, resumeOffset: UInt64, modifiedAt: Double?)
    case downloadAck(transferID: UUID, receivedOffset: UInt64)
    case downloadEOF(transferID: UUID, sha256: Data? = nil)
    case transferStop(transferID: UUID, deletePartial: Bool)
    case transferStopped(transferID: UUID, failure: String? = nil)
    case discardUpload(transferID: UUID, destinationDirectory: String, relativePath: String)
    case transferCompleted(transferID: UUID, finalPath: String, bytes: UInt64)
    case transferFailed(transferID: UUID, message: String)

    public static let version = 1
    public static let maximumRequestBytes = 4096
    public static let maximumResponseBytes = 384 * 1024
    public static let maximumDirectoryEntries = 10_000
    public static let maximumTreeEntries = 50_000
    public static let windowBytes: UInt32 = 2 * 1024 * 1024

    private var permitsLargeResponse: Bool {
        switch self {
        case .directoryListing, .directoryPage, .treeManifest, .treeManifestPage: true
        default: false
        }
    }

    public func message() throws -> Message {
        let data = try JSONEncoder().encode(self)
        guard data.count <= (permitsLargeResponse ? Self.maximumResponseBytes : Self.maximumRequestBytes) else {
            throw DeskError.invalid("文件传输控制消息过大")
        }
        return Message(.fileControl, data)
    }

    public static func read(_ message: Message, fromClient: Bool) throws -> Self {
        guard message.kind == .fileControl,
              message.payload.count <= (fromClient ? maximumRequestBytes : maximumResponseBytes) else {
            throw DeskError.invalid("文件传输控制消息长度无效")
        }
        let control = try JSONDecoder().decode(Self.self, from: message.payload)
        guard message.payload.count <= (control.permitsLargeResponse ? maximumResponseBytes : maximumRequestBytes) else {
            throw DeskError.invalid("文件传输控制消息过大")
        }
        return control
    }
}

public struct FileTransferDataFrame: Equatable, Sendable {
    public static let maximumChunkBytes = 256 * 1024
    public static let headerBytes = 24
    public let transferID: UUID
    public let offset: UInt64
    public let bytes: Data

    public init(transferID: UUID, offset: UInt64, bytes: Data) {
        self.transferID = transferID
        self.offset = offset
        self.bytes = bytes
    }

    public func message() throws -> Message {
        guard !bytes.isEmpty, bytes.count <= Self.maximumChunkBytes else {
            throw DeskError.invalid("文件数据块长度无效")
        }
        var data = withUnsafeBytes(of: transferID.uuid) { Data($0) }
        data.put(offset)
        data.append(bytes)
        return Message(.fileData, data)
    }

    public static func read(_ message: Message) throws -> Self {
        guard message.kind == .fileData, message.payload.count > headerBytes,
              message.payload.count <= headerBytes + maximumChunkBytes else {
            throw DeskError.invalid("文件数据块长度无效")
        }
        var reader = ByteReader(message.payload)
        let id = try reader.bytes(16).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        let offset: UInt64 = try reader.take()
        return try Self(transferID: id, offset: offset, bytes: reader.bytes(reader.remaining))
    }
}

public enum FileTransferPath {
    static let maximumBytes = 3072

    private static func validCharacters(_ value: String) -> Bool {
        !value.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }
    }

    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 255, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.lowercased().hasSuffix(".qdpart"), validCharacters(name) else {
            throw DeskError.invalid("文件或文件夹名称无效")
        }
    }

    static func absoluteComponents(_ path: String) throws -> [String] {
        guard path.first == "/", path.utf8.count <= maximumBytes, validCharacters(path) else {
            throw DeskError.invalid("文件路径无效")
        }
        let parts = path.split(separator: "/").map(String.init)
        try parts.forEach(validateName)
        return parts
    }

    static func relativeComponents(_ path: String) throws -> [String] {
        guard !path.isEmpty, path.utf8.count <= maximumBytes else { throw DeskError.invalid("相对路径无效") }
        let parts = path.components(separatedBy: "/")
        try parts.forEach(validateName)
        return parts
    }

    public static func appending(_ path: String, relativePath: String) throws -> String {
        let base = try absoluteComponents(path)
        let child = try relativeComponents(relativePath)
        let result = "/" + (base + child).joined(separator: "/")
        guard result.utf8.count <= maximumBytes else { throw DeskError.invalid("文件路径过长") }
        return result
    }
}
