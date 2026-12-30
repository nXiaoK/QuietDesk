import Foundation
import QuietDeskCore

extension FileTransferBrowserState {
    /// Positions apply only to this generation. Paths stay in the model.
    func block(_ query: RPC.FileRead) throws -> RPC.FileBlock {
        guard query.directory == generation, !busy, entries.indices.contains(query.offset),
              entries.count <= FileTransferControl.maximumDirectoryEntries else { throw RPC.Failure.stale }
        var rows = [RPC.FileRow]()
        var remaining = 512 * 1024
        for value in entries[query.offset...].prefix(512) {
            remaining -= value.name.utf8.count + value.typeLabel.utf8.count + 20
            if remaining < 0 { break }
            let kind: RPC.FileItemType = switch value.kind {
            case .file: .file
            case .directory: .directory
            case .volume: .volume
            }
            rows.append(.init(name: value.name, type: kind, label: value.typeLabel, size: String(value.size),
                              modified: value.modifiedAt, transferable: value.kind != .volume))
        }
        guard !rows.isEmpty else { throw RPC.Failure(code: "invalid") }
        return .init(directory: generation, offset: query.offset, rows: rows)
    }

    func selectedPaths(_ mask: String, directory: String) throws -> Set<String> {
        guard generation == directory, !busy, error == nil, entries.count <= FileTransferControl.maximumDirectoryEntries,
              mask.utf8.count == (entries.count + 3) / 4 else { throw RPC.Failure.stale }
        var paths = Set<String>()
        for (position, digit) in mask.utf8.enumerated() {
            let value: UInt8
            switch digit {
            case 48...57: value = digit - 48
            case 97...102: value = digit - 87
            default: throw RPC.Failure.stale
            }
            for bit in 0..<4 where value & (1 << bit) != 0 {
                let index = position * 4 + bit
                guard entries.indices.contains(index), entries[index].kind != .volume,
                      paths.insert(entries[index].path).inserted else { throw RPC.Failure.stale }
            }
        }
        guard !paths.isEmpty else { throw RPC.Failure.stale }
        return paths
    }
}

extension WorkspacePanels {
    func fileBlock(_ query: RPC.FileRead, _ models: DeskModels) throws -> RPC.FileBlock {
        guard page == "files", let session = models.fileTransfers.session(fileSession), !session.isDistribution,
              session.target.recoveryOwner == nil || session.target.recoveryOwner == models.services.account.fileTransferHistoryOwner else {
            throw RPC.Failure.stale
        }
        return try session.browser(query.side == .local ? .local : .remote).block(query)
    }
}
