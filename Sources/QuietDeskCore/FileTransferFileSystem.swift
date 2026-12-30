import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Every descendant is opened relative to an already opened directory. A path component replaced
/// by a symbolic link between inspection and use is rejected by the kernel.
public struct FileTransferFileSystem: Sendable {
    private let scope: FileTransferAccessScope
    private let capacity: (@Sendable (URL) -> UInt64?)?

    public init(scope: FileTransferAccessScope, availableCapacity: (@Sendable (URL) -> UInt64?)? = nil) {
        switch scope {
        case .directoryOnly(let root): self.scope = .directoryOnly(root.standardizedFileURL)
        case .userAndVolumes: self.scope = .userAndVolumes
        }
        capacity = availableCapacity
    }

    private var roots: [FileBrowserEntry] {
        switch scope {
        case .directoryOnly(let root):
            let url = root
            return [.init(name: root.lastPathComponent, path: url.path, kind: .directory, typeLabel: "文件夹")]
        case .userAndVolumes:
            let manager = FileManager.default
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL
            let quick = [("", "个人主目录"), ("Desktop", "桌面"), ("Documents", "文稿"), ("Downloads", "下载"),
                         ("Pictures", "图片"), ("Movies", "影片"), ("Music", "音乐")]
            let folders = quick.compactMap { relative, title -> FileBrowserEntry? in
                let url = relative.isEmpty ? home : home.appendingPathComponent(relative, isDirectory: true)
                guard let info = try? Self.info(at: AT_FDCWD, name: url.path), Self.kind(info) == .directory else { return nil }
                return .init(name: title, path: url.path, kind: .directory, typeLabel: "文件夹")
            }
            let volumes = (manager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeLocalizedNameKey],
                                                      options: [.skipHiddenVolumes]) ?? []).compactMap { url -> FileBrowserEntry? in
                let mount = url.resolvingSymlinksInPath()
                guard let info = try? Self.info(at: AT_FDCWD, name: mount.path), Self.kind(info) == .directory else { return nil }
                let label = try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
                return .init(name: label ?? mount.lastPathComponent, path: mount.path, kind: .volume, typeLabel: "磁盘")
            }
            var seen: Set<String> = []
            return (folders + volumes.sorted(by: Self.entryOrder)).filter { seen.insert($0.path).inserted }
        }
    }

    private func checkedPath(_ path: String) throws -> (path: String, parts: [String]) {
        let parts = try FileTransferPath.absoluteComponents(path)
        let normalized = "/" + parts.joined(separator: "/")
        let permitted: [String]
        switch scope {
        case .directoryOnly(let root): permitted = [root.path]
        case .userAndVolumes:
            permitted = roots.filter { $0.kind == .volume }.map(\.path) + [NSHomeDirectory()]
        }
        guard permitted.contains(where: {
            normalized == $0 || normalized.hasPrefix($0 == "/" ? "/" : $0 + "/")
        }) else { throw DeskError.invalid("文件路径超出允许的访问范围") }
        return (normalized, parts)
    }

    private func openDirectory(_ path: String) throws -> (String, TransferDescriptor) {
        let (normalized, parts) = try checkedPath(path)
        var dir = try TransferDescriptor(Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        for part in parts { dir = try Self.childDirectory(dir, name: part, creating: false) }
        return (normalized, dir)
    }

    private static func childDirectory(_ parent: TransferDescriptor, name: String, creating: Bool) throws -> TransferDescriptor {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(parent.fd, name, flags)
        if fd < 0, errno == ENOENT, creating {
            guard mkdirat(parent.fd, name, 0o755) == 0 || errno == EEXIST else { throw transferSystemError("无法创建文件夹") }
            fd = openat(parent.fd, name, flags)
        }
        return try TransferDescriptor(fd)
    }

    func checkedDirectoryPath(_ path: String) throws -> String { try openDirectory(path).0 }

    public func listDirectory(_ path: String, paged: Bool = false) throws -> FileDirectoryListing {
        let locations = roots
        if path.isEmpty {
            return .init(path: "", displayName: "此电脑", parentPath: nil, isVirtualRoot: true,
                         entries: locations, truncated: false)
        }
        let (normalized, dir) = try openDirectory(path)
        let limit = FileTransferControl.maximumDirectoryEntries
        var result: [FileBrowserEntry] = []
        var truncated = false
        try Self.forEachName(in: dir) { name in
            guard let info = try? Self.info(at: dir.fd, name: name), let kind = Self.kind(info),
                  let fullPath = try? FileTransferPath.appending(normalized, relativePath: name) else { return }
            result.append(Self.entry(name: name, path: fullPath, info: info, kind: kind))
            if result.count >= limit * 2 {
                result.sort(by: Self.entryOrder)
                result.removeLast(result.count - limit)
                truncated = true
            }
        }
        result.sort(by: Self.entryOrder)
        if result.count > limit {
            result.removeLast(result.count - limit)
            truncated = true
        }
        if !paged {
            // Preserve the one-frame contract for peers without paging.
            let encoder = JSONEncoder()
            var remaining = FileTransferControl.maximumResponseBytes - 2048 - normalized.utf8.count * 4
            let count = try result.prefix { entry in
                remaining -= try encoder.encode(entry).count + 1
                return remaining >= 0
            }.count
            if count < result.count {
                result.removeLast(result.count - count)
                truncated = true
            }
        }
        let location = locations.first { $0.path == normalized }
        let parent = (normalized as NSString).deletingLastPathComponent
        let parentPath = location == nil && normalized != "/" && (try? checkedPath(parent)) != nil ? parent : ""
        return .init(path: normalized, displayName: location?.name ?? (normalized as NSString).lastPathComponent,
                     parentPath: parentPath, isVirtualRoot: false, entries: result, truncated: truncated)
    }

    public func createDirectory(parentPath: String, name: String) throws -> FileBrowserEntry {
        try FileTransferPath.validateName(name)
        let (parent, dir) = try openDirectory(parentPath)
        let fullPath = try FileTransferPath.appending(parent, relativePath: name)
        guard mkdirat(dir.fd, name, 0o755) == 0 else { throw transferSystemError("无法创建文件夹") }
        let info = try Self.info(at: dir.fd, name: name)
        guard Self.kind(info) == .directory else { throw DeskError.invalid("文件夹已被替换") }
        return Self.entry(name: name, path: fullPath, info: info, kind: .directory)
    }

    public func ensureDirectory(parentPath: String, name: String) throws {
        try FileTransferPath.validateName(name)
        let (parent, dir) = try openDirectory(parentPath)
        _ = try FileTransferPath.appending(parent, relativePath: name)
        _ = try Self.childDirectory(dir, name: name, creating: true)
    }

    public func verifyWritableDirectory(_ path: String) throws {
        let (_, directory) = try openDirectory(path)
        guard faccessat(directory.fd, ".", W_OK, 0) == 0 else { throw transferSystemError("无法写入接收文件夹") }
    }

    public func browserEntry(at path: String) throws -> FileBrowserEntry {
        let (parent, name, normalized) = try openParent(path)
        let info = try Self.info(at: parent.fd, name: name)
        guard let kind = Self.kind(info) else { throw DeskError.invalid("只支持普通文件和文件夹") }
        return Self.entry(name: name, path: normalized, info: info, kind: kind)
    }

    public func copyFromFinder(_ sourcePath: String, to directory: String) throws {
        let sourceFiles = FileTransferFileSystem(scope: .userAndVolumes)
        let source = try sourceFiles.browserEntry(at: sourcePath)
        let destination = try openDirectory(directory).0
        let manifest = try sourceFiles.statTree(source.path)
        let root: String
        if source.kind == .directory {
            guard destination != source.path, !destination.hasPrefix(source.path + "/") else {
                throw DeskError.invalid("不能将文件夹复制到自身或子文件夹")
            }
            root = try createDirectory(parentPath: destination, name: source.name).path
        } else {
            root = destination
        }
        for entry in manifest.entries {
            if entry.isDirectory {
                if !entry.relativePath.isEmpty {
                    let path = try FileTransferPath.appending(root, relativePath: entry.relativePath)
                    _ = try createDirectory(parentPath: (path as NSString).deletingLastPathComponent,
                                            name: (path as NSString).lastPathComponent)
                }
                continue
            }
            let path = entry.relativePath.isEmpty ? source.path
                : try FileTransferPath.appending(source.path, relativePath: entry.relativePath)
            let file = try sourceFiles.openRead(path)
            let id = UUID()
            let partial = try openPartial(id: id, directory: root,
                relativePath: entry.relativePath.isEmpty ? source.name : entry.relativePath,
                bytes: file.size, modifiedAt: file.modifiedAt, resume: false, overwrite: false)
            do {
                var offset: UInt64 = 0
                while offset < file.size {
                    let data = try file.read(offset: offset, count: Int(min(file.size - offset, UInt64(FileTransferDataFrame.maximumChunkBytes))))
                    try partial.write(.init(transferID: id, offset: offset, bytes: data))
                    offset += UInt64(data.count)
                }
                try file.verifyUnchanged()
                _ = try partial.finish()
            } catch {
                try? partial.stop(delete: true)
                throw error
            }
        }
    }

    public func recoveryFingerprint(_ path: String) throws -> (FileTreeManifest, [String: Data]) {
        let manifest = try statTree(path)
        var hashes: [String: Data] = [:]
        for entry in manifest.entries where !entry.isDirectory {
            let child = entry.relativePath.isEmpty ? path : try FileTransferPath.appending(path, relativePath: entry.relativePath)
            let source = try openRead(child)
            guard source.size == entry.size, source.modifiedAt == entry.modifiedAt else {
                throw DeskError.invalid("源文件元数据已变化")
            }
            hashes[entry.relativePath] = Data(try source.hashPrefix(source.size).finalize())
            try source.verifyUnchanged()
        }
        return (manifest, hashes)
    }

    public func statTree(_ path: String) throws -> FileTreeManifest {
        let (parent, name, normalized) = try openParent(path)
        let root = try Self.info(at: parent.fd, name: name)
        var entries: [FileTreeManifestEntry] = []
        var discovered = 1
        try Self.walk(parent: parent, name: name, relative: "", fullPath: normalized, info: root,
                      discovered: &discovered, entries: &entries)
        return try FileTreeManifest(rootName: name, entries: entries)
    }

    private static func walk(parent: TransferDescriptor, name: String, relative: String, fullPath: String, info: stat,
                             discovered: inout Int, entries: inout [FileTreeManifestEntry]) throws {
        guard let kind = kind(info) else {
            if relative.isEmpty { throw DeskError.invalid("只支持普通文件和文件夹") }
            return
        }
        let directory = kind == .directory
        entries.append(.init(relativePath: relative, isDirectory: directory, size: directory ? 0 : Self.size(info),
                             modifiedAt: modified(info)))
        guard directory else { return }
        let dir = try childDirectory(parent, name: name, creating: false)
        var children: [(name: String, info: stat)] = []
        try forEachName(in: dir) { child in
            let info = try Self.info(at: dir.fd, name: child)
            guard Self.kind(info) != nil else { return }
            guard discovered < FileTransferControl.maximumTreeEntries else { throw DeskError.invalid("文件清单超过 50000 项") }
            discovered += 1
            children.append((child, info))
        }
        for child in children.sorted(by: { $0.name < $1.name }) {
            let nextPath = try FileTransferPath.appending(fullPath, relativePath: child.name)
            let suffix = relative.isEmpty ? child.name : relative + "/" + child.name
            try walk(parent: dir, name: child.name, relative: suffix, fullPath: nextPath, info: child.info,
                     discovered: &discovered, entries: &entries)
        }
    }

    func openRead(_ path: String) throws -> TransferSource {
        let (parent, name, _) = try openParent(path)
        guard Self.kind(try Self.info(at: parent.fd, name: name)) == .file else {
            throw DeskError.invalid("只支持读取普通文件")
        }
        let file = try TransferDescriptor(openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let info = try file.info()
        guard Self.kind(info) == .file else { throw DeskError.invalid("只支持读取普通文件") }
        return TransferSource(file: file, size: Self.size(info), modifiedAt: Self.modified(info))
    }

    func openPartial(id: UUID, directory: String, relativePath: String, bytes: UInt64, modifiedAt: Double?,
                     resume: Bool, overwrite: Bool) throws -> TransferPartial {
        guard bytes <= UInt64(Int64.max), modifiedAt?.isFinite != false else { throw DeskError.invalid("文件属性无效") }
        let (dir, path, leaf, partial) = try destination(id: id, directory: directory, relativePath: relativePath, creating: true)
        let existing = try Self.openPartialExisting(dir, name: partial)
        if let existing, !resume { try Self.unlinkPartial(dir, name: partial, file: existing) }
        let reused = resume ? existing : nil
        let offset = try reused.map { Self.size(try $0.info()) } ?? 0
        guard offset <= bytes else { throw DeskError.invalid("未完成文件大于源文件，请取消任务后重试") }
        let available = capacity.map { $0(URL(fileURLWithPath: path, isDirectory: true)) } ?? Self.availableBytes(dir)
        guard let available, available >= (bytes - offset) + 16 * 1024 * 1024 else { throw DeskError.invalid("目标磁盘空间不足") }
        let file = try reused ?? TransferDescriptor(openat(dir.fd, partial,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600))
        if reused == nil { try Self.lockPartial(file) }
        return TransferPartial(parent: dir, parentPath: path, file: file, leaf: leaf, partial: partial, bytes: bytes,
                               offset: offset, modifiedAt: modifiedAt, overwrite: overwrite)
    }

    public func discardPartial(id: UUID, directory: String, relativePath: String) throws {
        let target: (TransferDescriptor, String, String, String)
        do { target = try destination(id: id, directory: directory, relativePath: relativePath, creating: false) }
        catch DeskError.system(_, ENOENT) { return }
        if let file = try Self.openPartialExisting(target.0, name: target.3) {
            try Self.unlinkPartial(target.0, name: target.3, file: file)
        }
    }

    private func destination(id: UUID, directory: String, relativePath: String, creating: Bool)
        throws -> (TransferDescriptor, String, String, String) {
        let parts = try FileTransferPath.relativeComponents(relativePath)
        _ = try FileTransferPath.appending(directory, relativePath: relativePath)
        var (path, dir) = try openDirectory(directory)
        for part in parts.dropLast() {
            dir = try Self.childDirectory(dir, name: part, creating: creating)
            path = try FileTransferPath.appending(path, relativePath: part)
        }
        let leaf = parts[parts.count - 1]
        let suffix = ".\(id.uuidString.lowercased()).qdpart"
        var prefix = "."
        for character in leaf {
            guard prefix.utf8.count + String(character).utf8.count + suffix.utf8.count <= 255 else { break }
            prefix.append(character)
        }
        return (dir, path, leaf, prefix + suffix)
    }

    private func openParent(_ path: String) throws -> (TransferDescriptor, String, String) {
        let (normalized, parts) = try checkedPath(path)
        guard let name = parts.last else { throw DeskError.invalid("请选择磁盘中的文件或文件夹") }
        let parentPath = "/" + parts.dropLast().joined(separator: "/")
        // The target can be the scoped root itself. Open its parents without broadening that scope.
        var dir = try TransferDescriptor(Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        for part in try FileTransferPath.absoluteComponents(parentPath) {
            dir = try Self.childDirectory(dir, name: part, creating: false)
        }
        return (dir, name, normalized)
    }

    private static func forEachName(in dir: TransferDescriptor, _ visit: (String) throws -> Void) throws {
        let fd = openat(dir.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw transferSystemError("无法读取文件夹") }
        guard let stream = fdopendir(fd) else {
            let error = transferSystemError("无法读取文件夹")
            Darwin.close(fd)
            throw error
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw transferSystemError("无法读取文件夹") }
                return
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(bytes: raw.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name, (try? FileTransferPath.validateName(name)) != nil else { continue }
            try visit(name)
        }
    }

    fileprivate static func info(at dir: Int32, name: String) throws -> stat {
        var result = stat()
        guard fstatat(dir, name, &result, AT_SYMLINK_NOFOLLOW) == 0 else { throw transferSystemError("无法访问文件") }
        return result
    }

    private static func kind(_ info: stat) -> FileBrowserEntry.EntryKind? {
        switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .directory
        default: nil
        }
    }

    fileprivate static func size(_ info: stat) -> UInt64 { UInt64(max(0, info.st_size)) }

    fileprivate static func modified(_ info: stat) -> Double {
        Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
    }

    private static func entry(name: String, path: String, info: stat, kind: FileBrowserEntry.EntryKind) -> FileBrowserEntry {
        let ext = (name as NSString).pathExtension
        let type = kind == .directory ? "文件夹" : (UTType(filenameExtension: ext)?.localizedDescription ?? (ext.isEmpty ? "文件" : ext.uppercased()))
        return .init(name: name, path: path, kind: kind, size: kind == .file ? size(info) : 0,
                     modifiedAt: modified(info), typeLabel: type)
    }

    private static func entryOrder(_ a: FileBrowserEntry, _ b: FileBrowserEntry) -> Bool {
        if (a.kind == .file) != (b.kind == .file) { return a.kind != .file }
        return a.name == b.name ? a.path < b.path : a.name < b.name
    }

    private static func availableBytes(_ dir: TransferDescriptor) -> UInt64? {
        var volume = statfs()
        guard fstatfs(dir.fd, &volume) == 0 else { return nil }
        let (bytes, overflow) = UInt64(volume.f_bavail).multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        return overflow ? UInt64.max : bytes
    }

    private static func openPartialExisting(_ dir: TransferDescriptor, name: String) throws -> TransferDescriptor? {
        let info: stat
        do { info = try Self.info(at: dir.fd, name: name) }
        catch DeskError.system(_, ENOENT) { return nil }
        try validatePartial(info)
        let file = try TransferDescriptor(openat(dir.fd, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        try lockPartial(file)
        try verifyPartial(dir, name: name, file: file)
        return file
    }

    private static func lockPartial(_ file: TransferDescriptor) throws {
        try validatePartial(file.info())
        guard flock(file.fd, LOCK_EX | LOCK_NB) == 0 else { throw DeskError.invalid("未完成文件正在使用") }
    }

    private static func validatePartial(_ info: stat) throws {
        guard kind(info) == .file, info.st_nlink == 1, info.st_uid == geteuid() else {
            throw DeskError.invalid("未完成文件类型无效")
        }
    }

    fileprivate static func verifyPartial(_ dir: TransferDescriptor, name: String, file: TransferDescriptor) throws {
        let byName = try info(at: dir.fd, name: name)
        let opened = try file.info()
        try validatePartial(byName)
        guard byName.st_dev == opened.st_dev, byName.st_ino == opened.st_ino else {
            throw DeskError.invalid("未完成文件已被替换")
        }
    }

    fileprivate static func unlinkPartial(_ dir: TransferDescriptor, name: String, file: TransferDescriptor) throws {
        try verifyPartial(dir, name: name, file: file)
        guard unlinkat(dir.fd, name, 0) == 0 else { throw transferSystemError("无法删除未完成文件") }
    }
}

private func transferSystemError(_ message: String) -> DeskError { .system(message, errno) }

final class TransferDescriptor {
    let fd: Int32

    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw transferSystemError("无法打开文件或文件夹") }
        self.fd = fd
    }

    func info() throws -> stat {
        var result = stat()
        guard fstat(fd, &result) == 0 else { throw transferSystemError("无法读取文件属性") }
        return result
    }

    deinit { Darwin.close(fd) }
}

struct TransferSource {
    let file: TransferDescriptor
    let size: UInt64
    let modifiedAt: Double

    func verifyUnchanged() throws {
        let info = try file.info()
        guard FileTransferFileSystem.size(info) == size, FileTransferFileSystem.modified(info) == modifiedAt else {
            throw DeskError.invalid("传输期间源文件发生变化")
        }
    }

    func hashPrefix(_ bytes: UInt64) throws -> SHA256 {
        var hash = SHA256()
        var offset: UInt64 = 0
        while offset < bytes {
            let data = try read(offset: offset, count: Int(min(bytes - offset, 1024 * 1024)))
            hash.update(data: data)
            offset += UInt64(data.count)
        }
        return hash
    }

    func read(offset: UInt64, count: Int) throws -> Data {
        var bytes = Data(count: count)
        let actual = bytes.withUnsafeMutableBytes { raw in
            var result: Int
            repeat { result = pread(file.fd, raw.baseAddress, raw.count, off_t(offset)) }
            while result < 0 && errno == EINTR
            return result
        }
        guard actual >= 0 else { throw transferSystemError("无法读取源文件") }
        guard actual > 0 else { throw DeskError.invalid("传输期间源文件发生变化") }
        bytes.count = actual
        return bytes
    }
}

final class TransferPartial {
    let parent: TransferDescriptor
    let parentPath: String
    let file: TransferDescriptor
    let leaf: String
    let partial: String
    let total: UInt64
    let modifiedAt: Double?
    let overwrite: Bool
    private(set) var offset: UInt64

    init(parent: TransferDescriptor, parentPath: String, file: TransferDescriptor, leaf: String, partial: String,
         bytes: UInt64, offset: UInt64, modifiedAt: Double?, overwrite: Bool) {
        self.parent = parent
        self.parentPath = parentPath
        self.file = file
        self.leaf = leaf
        self.partial = partial
        total = bytes
        self.offset = offset
        self.modifiedAt = modifiedAt
        self.overwrite = overwrite
    }

    func write(_ frame: FileTransferDataFrame) throws {
        guard frame.offset == offset, offset <= total, UInt64(frame.bytes.count) <= total - offset else {
            throw DeskError.invalid("文件数据偏移无效")
        }
        try frame.bytes.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let count = pwrite(file.fd, raw.baseAddress?.advanced(by: written), raw.count - written,
                                   off_t(offset) + off_t(written))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw transferSystemError("无法写入未完成文件") }
                written += count
            }
        }
        offset += UInt64(frame.bytes.count)
    }

    func stop(delete: Bool) throws {
        if delete { try FileTransferFileSystem.unlinkPartial(parent, name: partial, file: file) }
        else { try sync() }
    }

    func finish(checksum: Data? = nil) throws -> String {
        guard offset == total, FileTransferFileSystem.size(try file.info()) == total else {
            throw DeskError.invalid("接收的文件大小与源文件不符")
        }
        try FileTransferFileSystem.verifyPartial(parent, name: partial, file: file)
        if let checksum {
            let staged = TransferSource(file: file, size: total, modifiedAt: 0)
            guard checksum.count == 32, Data(try staged.hashPrefix(total).finalize()) == checksum else {
                try stop(delete: true)
                throw DeskError.invalid("文件校验失败，重试将从头传输")
            }
        }
        if let modifiedAt {
            guard abs(modifiedAt) <= 253_402_300_799 else { throw DeskError.invalid("文件修改时间无效") }
            let seconds = floor(modifiedAt)
            let date = timespec(tv_sec: Int(seconds), tv_nsec: min(999_999_999, Int((modifiedAt - seconds) * 1_000_000_000)))
            var times = [date, date]
            guard futimens(file.fd, &times) == 0 else { throw transferSystemError("无法设置文件修改时间") }
        }
        guard fchmod(file.fd, 0o644) == 0 else { throw transferSystemError("无法设置文件权限") }
        var committed = false
        defer { if !committed { _ = fchmod(file.fd, 0o600) } }
        try sync()
        if overwrite {
            if let target = try? FileTransferFileSystem.info(at: parent.fd, name: leaf),
               (target.st_mode & S_IFMT) != S_IFREG { throw DeskError.invalid("目标不是普通文件") }
            guard renameat(parent.fd, partial, parent.fd, leaf) == 0 else { throw transferSystemError("无法保存接收文件") }
            committed = true
            return try FileTransferPath.appending(parentPath, relativePath: leaf)
        }
        for number in 1...10_000 {
            let name = number == 1 ? leaf : collisionName(number)
            let finalPath = try FileTransferPath.appending(parentPath, relativePath: name)
            if renameatx_np(parent.fd, partial, parent.fd, name, UInt32(RENAME_EXCL)) == 0 {
                committed = true
                return finalPath
            }
            if errno != EEXIST { throw transferSystemError("无法保存接收文件") }
        }
        throw DeskError.invalid("无法为接收文件分配唯一名称")
    }

    private func sync() throws {
        guard fsync(file.fd) == 0 else { throw transferSystemError("无法同步未完成文件") }
    }

    private func collisionName(_ number: Int) -> String {
        let name = leaf as NSString
        var stem = name.deletingPathExtension
        let ext = name.pathExtension
        var suffix = " (\(number))" + (ext.isEmpty ? "" : "." + ext)
        if suffix.utf8.count >= 255 { suffix = " (\(number))"; stem = leaf }
        while stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
        return stem + suffix
    }
}
