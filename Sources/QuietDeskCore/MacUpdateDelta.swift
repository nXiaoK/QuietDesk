#if os(macOS)
import Compression
import CryptoKit
import Darwin
import Foundation

/// A delta describes a fresh bundle tree. Copy instructions only address bytes of the
/// same regular file in the verified base. Removed files therefore require no deletion.
public enum MacUpdateDelta {
    private static let magic = Data("QuietDesk-macOS-delta-v1\n".utf8)
    private static let maxPatch = 64 * 1024 * 1024
    private static let maxTree = 512 * 1024 * 1024
    private static let maxEntries = 16_384
    private static let maxLiteral = 4 * 1024 * 1024
    private static let maxOperations = 262_144

    private enum Failure: Error, LocalizedError {
        case invalid, baseMismatch, targetMismatch, unsupported, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "增量更新数据无效。"
            case .baseMismatch: return "当前应用与增量更新所需的版本内容不匹配。"
            case .targetMismatch: return "还原的应用与目标版本不匹配。"
            case .unsupported: return "应用包含增量更新不支持的文件或属性。"
            case .tooLarge: return "增量更新超过大小限制。"
            }
        }
    }

    private struct Entry {
        let path: String
        let mode: mode_t
        let size: Int
        let digest: Data
        var directory: Bool { mode & S_IFMT == S_IFDIR }

        func header() -> Data {
            let name = Data(path.utf8)
            var bytes = Data()
            bytes.appendUInt32(name.count)
            bytes.append(name)
            bytes.appendUInt32(Int(mode))
            bytes.appendUInt32(size)
            return bytes
        }
    }

    // The header for each path is length-framed, includes its type and permissions,
    // and is followed by the SHA-256 of the data (empty for directories).
    private static func fingerprint(_ entries: [Entry]) -> Data {
        var hash = SHA256()
        for entry in entries {
            hash.update(data: entry.header())
            hash.update(data: entry.digest)
        }
        return Data(hash.finalize())
    }

    private static func url(_ root: URL, _ path: String) -> URL {
        path.isEmpty ? root : root.appendingPathComponent(path)
    }

    private static func checkPath(_ path: String) throws {
        guard path.utf8.count < 1024,
              !path.contains("\\"), !path.contains(":"), !path.utf8.contains(0) else { throw Failure.invalid }
        if path.isEmpty { return } // bundle root
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 64,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else {
            throw Failure.invalid
        }
    }

    private static func checkMode(_ mode: mode_t) throws {
        guard mode & S_IFMT == S_IFDIR || mode & S_IFMT == S_IFREG,
              mode & 0o7000 == 0 else { throw Failure.unsupported }
    }

    private static func readFile(_ file: URL, size: Int) throws -> Data {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size == size else { throw Failure.invalid }
        let bytes = try handle.read(upToCount: size + 1) ?? Data()
        guard bytes.count == size else { throw Failure.invalid }
        return bytes
    }

    private static func inventory(_ root: URL) throws -> [Entry] {
        var entries: [Entry] = []
        var paths = Set<String>()
        var total = 0
        func visit(_ path: String) throws {
            try Task.checkCancellation()
            try checkPath(path)
            guard entries.count < maxEntries, paths.insert(path.lowercased()).inserted else { throw Failure.invalid }
            let location = url(root, path)
            var info = stat()
            guard lstat(location.path, &info) == 0 else { throw Failure.invalid }
            try checkMode(info.st_mode)
            let directory = info.st_mode & S_IFMT == S_IFDIR
            guard !path.isEmpty || directory else { throw Failure.invalid }
            // Quarantine and Finder attributes are local metadata. Bundles using a resource
            // fork or detached signature need their full archive to preserve those attributes.
            let xattrCount = listxattr(location.path, nil, 0, XATTR_NOFOLLOW)
            guard xattrCount >= 0, xattrCount <= 65_536 else { throw Failure.unsupported }
            if xattrCount > 0 {
                var names = [CChar](repeating: 0, count: xattrCount)
                guard listxattr(location.path, &names, names.count, XATTR_NOFOLLOW) == xattrCount else { throw Failure.unsupported }
                for name in names.split(separator: 0) {
                    let key = String(decoding: name.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    guard key != "com.apple.ResourceFork", !key.hasPrefix("com.apple.cs.") else { throw Failure.unsupported }
                }
            }
            var size = 0
            var digest = Data()
            if !directory {
                guard info.st_nlink == 1, info.st_size >= 0, info.st_size <= maxTree - total else { throw Failure.unsupported }
                size = Int(info.st_size)
                total += size
                digest = Data(SHA256.hash(data: try readFile(location, size: size)))
            }
            entries.append(Entry(path: path, mode: info.st_mode, size: size, digest: digest))
            if directory {
                let children = try FileManager.default.contentsOfDirectory(atPath: location.path)
                guard children.count <= maxEntries - entries.count else { throw Failure.tooLarge }
                for child in children { try visit(path.isEmpty ? child : path + "/" + child) }
            }
        }
        try visit("")
        return entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    private static func requireSeparateOutput(_ destination: URL, from bundle: URL) throws {
        let root = bundle.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let path = parent.appendingPathComponent(destination.lastPathComponent).path.lowercased()
        guard path != root, !path.hasPrefix(root + "/") else { throw Failure.invalid }
    }

    public static func create(from baseApp: URL, to targetApp: URL, patch: URL) throws {
        try requireSeparateOutput(patch, from: baseApp)
        try requireSeparateOutput(patch, from: targetApp)
        let base = try inventory(baseApp)
        let target = try inventory(targetApp)
        let baseFiles = Dictionary(uniqueKeysWithValues: base.map { ($0.path, $0) })
        var out = magic
        out.append(fingerprint(base))
        out.append(fingerprint(target))
        out.appendUInt32(target.count)
        for entry in target {
            try Task.checkCancellation()
            out.append(entry.header())
            guard out.count <= maxPatch else { throw Failure.tooLarge }
            if entry.directory || entry.size == 0 { continue }
            let prior = baseFiles[entry.path]
            if prior?.digest == entry.digest {
                appendCopy(0, entry.size, to: &out)
            } else {
                let next = try readFile(url(targetApp, entry.path), size: entry.size)
                if let prior, !prior.directory {
                    let old = try readFile(url(baseApp, prior.path), size: prior.size)
                    try encodeChanges(from: old, to: next, into: &out)
                } else {
                    try appendLiterals(next, range: 0..<next.count, to: &out)
                }
            }
        }
        guard out.count <= maxPatch else { throw Failure.tooLarge }
        try out.write(to: patch, options: .atomic)
    }

    // Content-defined boundaries survive insertions and linker layout changes. Only the
    // encoder needs this algorithm; the on-disk format carries concrete source ranges.
    private static let gear: [UInt32] = (0..<256).map { n in
        var x = UInt32(n) &+ 1
        x = (x ^ (x >> 16)) &* 0x7feb352d
        x = (x ^ (x >> 15)) &* 0x846ca68b
        return x ^ (x >> 16)
    }

    private static func chunks(_ data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var ranges: [Range<Int>] = []
            var start = 0
            while start < bytes.count {
                let limit = min(start + 32_768, bytes.count)
                var end = min(start + 4096, limit)
                var hash: UInt32 = 0
                while end < limit {
                    hash = (hash << 1) &+ gear[Int(bytes[end])]
                    end += 1
                    if hash & 0x1fff == 0 { break }
                }
                ranges.append(start..<end)
                start = end
            }
            return ranges
        }
    }

    private static func encodeChanges(from old: Data, to next: Data, into out: inout Data) throws {
        var offsets: [SHA256.Digest: Int] = [:]
        for range in chunks(old) {
            offsets[SHA256.hash(data: old[range])] = range.lowerBound
        }
        // Coalesce adjacent literals for compression and contiguous copies for compactness.
        var start = 0
        var source: Int?
        func flush(upTo end: Int) throws {
            guard start < end else { return }
            if let source { appendCopy(source, end - start, to: &out) }
            else { try appendLiterals(next, range: start..<end, to: &out) }
        }
        for range in chunks(next) {
            let match = offsets[SHA256.hash(data: next[range])]
            if match != source.map({ $0 + range.lowerBound - start }) {
                try flush(upTo: range.lowerBound)
                start = range.lowerBound
                source = match
            }
        }
        try flush(upTo: next.count)
    }

    private static func appendCopy(_ offset: Int, _ count: Int, to bytes: inout Data) {
        bytes.append(0)
        bytes.appendUInt32(offset)
        bytes.appendUInt32(count)
    }

    private static func appendLiterals(_ data: Data, range: Range<Int>, to bytes: inout Data) throws {
        var offset = range.lowerBound
        while offset < range.upperBound {
            try Task.checkCancellation()
            let count = min(maxLiteral, range.upperBound - offset)
            var compressed = Data(count: count)
            let written = compressed.withUnsafeMutableBytes { destination in
                data.withUnsafeBytes { source in
                    compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, count,
                                              source.bindMemory(to: UInt8.self).baseAddress! + offset,
                                              count, nil, COMPRESSION_LZFSE)
                }
            }
            let compressedLiteral = written > 0 && written < count
            let stored = compressedLiteral ? written : count
            guard bytes.count + 9 + stored <= maxPatch else { throw Failure.tooLarge }
            bytes.append(compressedLiteral ? 2 : 1)
            bytes.appendUInt32(count)
            if compressedLiteral {
                bytes.appendUInt32(stored)
                bytes.append(compressed.prefix(written))
            } else {
                bytes.append(data[offset..<offset + count])
            }
            offset += count
        }
    }

    private struct Reader {
        let bytes: Data
        var position = 0
        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= bytes.count - position else { throw Failure.invalid }
            defer { position += count }
            return bytes[position..<position + count]
        }
        mutating func integer() throws -> Int {
            try take(4).reduce(0) { ($0 << 8) | Int($1) }
        }
    }

    public static func apply(patch: URL, baseApp: URL, targetApp: URL) throws {
        try requireSeparateOutput(targetApp, from: baseApp)
        var info = stat()
        guard lstat(patch.path, &info) == 0, info.st_size > 0, info.st_size <= maxPatch else { throw Failure.invalid }
        var reader = Reader(bytes: try readFile(patch, size: Int(info.st_size)))
        guard try reader.take(magic.count) == magic else { throw Failure.invalid }
        let expectedBase = try reader.take(32)
        let expectedTarget = try reader.take(32)
        let count = try reader.integer()
        guard (1...maxEntries).contains(count) else { throw Failure.invalid }
        let base = try inventory(baseApp)
        guard fingerprint(base) == expectedBase else { throw Failure.baseMismatch }
        let baseFiles = Dictionary(uniqueKeysWithValues: base.map { ($0.path, $0) })
        guard mkdir(targetApp.path, 0o700) == 0 else { throw Failure.invalid }
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: targetApp) } }
        var seen = Set<String>(), directories = Set<String>()
        var directoryModes: [(URL, mode_t)] = []
        var targetHash = SHA256()
        var expanded = 0, operations = 0
        for index in 0..<count {
            try Task.checkCancellation()
            let length = try reader.integer()
            guard length < 1024, let path = String(data: try reader.take(length), encoding: .utf8),
                  let mode = mode_t(exactly: try reader.integer()) else { throw Failure.invalid }
            let size = try reader.integer()
            try checkPath(path)
            try checkMode(mode)
            let entry = Entry(path: path, mode: mode, size: size, digest: Data())
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            guard seen.insert(path.lowercased()).inserted, expanded + size <= maxTree,
                  (index == 0 ? path.isEmpty && entry.directory : !path.isEmpty && directories.contains(parent)) else {
                throw Failure.invalid
            }
            targetHash.update(data: entry.header())
            let location = url(targetApp, path)
            if entry.directory {
                guard size == 0, path.isEmpty || mkdir(location.path, 0o700) == 0 else { throw Failure.invalid }
                directories.insert(path)
                directoryModes.append((location, mode))
            } else {
                expanded += size
                let prior = baseFiles[path]
                let result = try reconstruct(size: size, from: url(baseApp, path), prior: prior, reader: &reader,
                                             operations: &operations)
                targetHash.update(data: Data(SHA256.hash(data: result)))
                try result.write(to: location, options: .withoutOverwriting)
                guard chmod(location.path, mode & 0o777) == 0 else { throw Failure.invalid }
            }
        }
        guard reader.position == reader.bytes.count, Data(targetHash.finalize()) == expectedTarget else { throw Failure.targetMismatch }
        for (directory, mode) in directoryModes.reversed() {
            guard chmod(directory.path, mode & 0o777) == 0 else { throw Failure.invalid }
        }
        completed = true
    }

    private static func reconstruct(size: Int, from file: URL, prior: Entry?, reader: inout Reader,
                                    operations: inout Int) throws -> Data {
        var result = Data()
        var old: Data?
        while result.count < size {
            try Task.checkCancellation()
            operations += 1
            guard operations <= maxOperations, let operation = try reader.take(1).first else { throw Failure.invalid }
            switch operation {
            case 0:
                let offset = try reader.integer(), count = try reader.integer()
                guard let prior, !prior.directory, count > 0, count <= size - result.count,
                      offset <= prior.size, count <= prior.size - offset else { throw Failure.invalid }
                if old == nil { old = try readFile(file, size: prior.size) }
                result.append(old![offset..<offset + count])
            case 1, 2:
                let count = try reader.integer()
                guard count > 0, count <= min(maxLiteral, size - result.count) else { throw Failure.invalid }
                if operation == 1 {
                    result.append(try reader.take(count))
                } else {
                    let stored = try reader.integer()
                    guard stored > 0, stored < count else { throw Failure.invalid }
                    let compressed = try reader.take(stored)
                    // One extra byte distinguishes an exact result from a truncated oversized stream.
                    var block = Data(count: count + 1)
                    let written = block.withUnsafeMutableBytes { destination in
                        compressed.withUnsafeBytes { source in
                            compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, count + 1,
                                                      source.bindMemory(to: UInt8.self).baseAddress!, stored, nil, COMPRESSION_LZFSE)
                        }
                    }
                    guard written == count else { throw Failure.invalid }
                    result.append(block.prefix(written))
                }
            default: throw Failure.invalid
            }
        }
        return result
    }
}

private extension Data {
    mutating func appendUInt32(_ value: Int) {
        var big = UInt32(value).bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
#endif
