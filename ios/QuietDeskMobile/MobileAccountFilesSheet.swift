import Foundation
import QuietDeskCore

extension FileTransferClient {
    func downloadForMobileAccount(id: UUID, entry: FileBrowserEntry, directory: String,
                                  progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws -> FileTransferResult {
        try FileTransferPath.validateName(entry.name)
        do {
            return try await download(id: id, sourcePath: entry.path, destinationDirectory: directory,
                                      relativePath: entry.name, expectedSize: entry.size, expectedModifiedAt: nil,
                                      resumeIfPartial: false, progress: progress)
        } catch {
            try? discardDownload(id: id, directory: directory, relativePath: entry.name)
            throw error
        }
    }
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct MobileAccountFilesSheet: View {
    @ObservedObject var account: MobileAccountManager
    let device: AccountPeerState
    @Environment(\.dismiss) private var dismiss
    @State private var route: MobileAccountRoute?
    @State private var revocations: [UUID: Int64] = [:]
    @State private var client: FileTransferClient?
    @State private var listing: FileDirectoryListing?
    @State private var folder: URL?
    @State private var importing = false
    @State private var work: Task<Void, Never>?
    @State private var active: UUID?
    @State private var progress: Double?
    @State private var message: String?
    @State private var downloaded: URL?

    var body: some View {
        NavigationStack {
            List {
                if let listing {
                    Section {
                        if let parent = listing.parentPath {
                            Button { browse(parent) } label: { Label("上一级", systemImage: "arrow.up") }
                        }
                        ForEach(listing.entries) { entry in
                            Button {
                                if entry.kind == .file { download(entry) } else { browse(entry.path) }
                            } label: {
                                Label(entry.name, systemImage: entry.kind == .file ? "doc" : "folder")
                            }
                        }
                    } header: {
                        Text(listing.displayName)
                    } footer: {
                        if listing.truncated { Text("远端仅返回了部分项目。") }
                    }
                    .disabled(work != nil || client == nil)
                } else if message == nil {
                    ProgressView("正在连接文件传输服务")
                }
                if let progress {
                    ProgressView(value: progress)
                }
                if let message { Text(message).foregroundStyle(MobilePalette.muted) }
                if let downloaded {
                    ShareLink(item: downloaded) { Label("打开或分享已下载文件", systemImage: "square.and.arrow.up") }
                }
                if let active, let client {
                    Button("取消传输", role: .cancel) {
                        Task { try? await client.stopTransfer(id: active, deletePartial: true) }
                    }
                }
            }
            .navigationTitle(device.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("上传") { importing = true }
                        .disabled(listing?.isVirtualRoot != false || work != nil || client == nil)
                }
            }
        }
        .task { await open() }
        .task(id: route?.credential.id) {
            guard let route else { return }
            let remaining = max(0, Double(route.credential.exp) - Date().timeIntervalSince1970)
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard self.route === route else { return }
            close()
            message = "账号线路已失效。"
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let source): upload(source)
            case .failure(let error): message = error.localizedDescription
            }
        }
        .onReceive(account.$snapshot) { _ in
            if let route {
                do { try validate(route) }
                catch { close(); message = "账号线路已失效。" }
            }
        }
        .onDisappear { close() }
    }

    private func open() async {
        do {
            let base = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true).resolvingSymlinksInPath()
            let directory = base.appendingPathComponent("QuietDesk Files", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            revocations = account.snapshot?.revocationCutoffs ?? [:]
            let route = try await account.openRoute(to: device.uuid, reuse: false)
            self.route = route
            let client = try FileTransferClient(host: route.endpoint.host, port: route.endpoint.port,
                                                key: route.credential.pairingKey, localScope: .directoryOnly(directory))
            self.client = client
            _ = try await client.connect()
            try validate(route)
            folder = directory
            listing = try await client.listDirectory("")
        } catch {
            close()
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func validate(_ route: MobileAccountRoute) throws {
        try account.validate(route)
        guard account.snapshot?.revocations(newerThan: revocations).contains(device.uuid) != true else {
            throw DeskError.invalid("对端设备已从账号中移除")
        }
    }

    private func browse(_ path: String) {
        run { client in listing = try await client.listDirectory(path) }
    }

    private func upload(_ source: URL) {
        guard let destination = listing?.path, !destination.isEmpty, let folder else { return }
        run { client in
            let staging = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let name = source.lastPathComponent
            try FileTransferPath.validateName(name)
            let file = staging.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: staging) }
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            let (regular, fileSize) = try await Task.detached(priority: .utility) {
                let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true else { return (false, nil as Int?) }
                try FileManager.default.copyItem(at: source, to: file)
                return (true, try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            }.value
            guard regular, let size = fileSize, size >= 0 else {
                throw DeskError.invalid("请选择普通文件")
            }
            try Task.checkCancellation()
            let id = UUID()
            active = id
            let result = try await client.upload(id: id, sourcePath: file.path, destinationDirectory: destination,
                                                 relativePath: name, expectedSize: UInt64(size), expectedModifiedAt: nil,
                                                 resumeIfPartial: false, progress: { @Sendable update in
                Task { @MainActor in showProgress(update, total: UInt64(size), id: id) }
            })
            listing = try await client.listDirectory(destination)
            message = "已上传 \(result.bytes) 字节。"
        }
    }

    private func download(_ entry: FileBrowserEntry) {
        guard let folder else { return }
        run { client in
            let id = UUID()
            active = id
            let result = try await client.downloadForMobileAccount(id: id, entry: entry, directory: folder.path) { @Sendable update in
                Task { @MainActor in showProgress(update, total: entry.size, id: id) }
            }
            downloaded = URL(fileURLWithPath: result.finalPath)
            message = "已下载 \(result.bytes) 字节。"
        }
    }

    private func showProgress(_ update: FileTransferProgress, total: UInt64, id: UUID) {
        if active == id { progress = total == 0 ? 0 : min(1, Double(update.receivedBytes) / Double(total)) }
    }

    private func run(_ action: @escaping @MainActor (FileTransferClient) async throws -> Void) {
        guard let client, work == nil else { return }
        message = nil
        work = Task { @MainActor in
            defer { work = nil; active = nil; progress = nil }
            do { try await action(client) }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func close() {
        work?.cancel()
        if let client { Task { await client.close() } }
        client = nil
        route?.close()
        route = nil
    }
}
#endif
