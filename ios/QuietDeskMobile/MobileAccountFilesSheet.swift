import Foundation
import QuietDeskCore

@MainActor
final class MobileAccountFileRequest {
    private let membership: MobileAccountMembership
    private let deviceID: UUID
    private let revocation: Int64
    private var closed = false

    init?(snapshot: AccountStateSnapshot?, deviceID: UUID) {
        guard let membership = MobileAccountMembership(snapshot) else { return nil }
        self.membership = membership
        self.deviceID = deviceID
        revocation = snapshot?.revocationCutoffs[deviceID] ?? 0
    }

    func validate(_ snapshot: AccountStateSnapshot?) throws {
        guard !closed else { throw CancellationError() }
        try MobileAccountManager.validate(snapshot, membership: membership, deviceID: deviceID)
        guard (snapshot?.revocationCutoffs[deviceID] ?? 0) <= revocation else {
            throw DeskError.invalid("对端设备已从账号中移除")
        }
    }

    func close() { closed = true }
}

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

struct MobileTransferHistory {
    enum Category: String, CaseIterable, Identifiable {
        case active = "传输中", received = "已接收", sent = "已发送", incomplete = "未完成"
        var id: Self { self }
    }
    struct Item: Identifiable {
        let id: UUID
        var name: String
        let sending: Bool
        var category: Category = .active
        var bytes: UInt64 = 0
        var total: UInt64?
        var local: URL?
        var detail: String
    }
    private(set) var items: [Item] = []
    var active: Item? { items.first.flatMap { $0.category == .active ? $0 : nil } }

    mutating func begin(id: UUID, name: String, sending: Bool, total: UInt64? = nil) {
        guard active == nil else { return }
        items.insert(Item(id: id, name: name, sending: sending, total: total, detail: sending ? "准备发送" : "正在接收"), at: 0)
        if items.count > 100 { items.removeLast() }
    }

    mutating func progress(id: UUID, bytes: UInt64, total: UInt64, name: String? = nil) {
        guard active?.id == id else { return }
        items[0].bytes = min(total, max(items[0].bytes, bytes))
        items[0].total = total
        if let name { items[0].name = name }
        items[0].detail = items[0].sending ? "正在发送" : "正在接收"
    }

    mutating func finish(id: UUID, bytes: UInt64, saved: URL? = nil) {
        guard let current = active, current.id == id, current.sending || saved != nil else { return }
        items[0].category = current.sending ? .sent : .received
        items[0].bytes = bytes
        items[0].total = bytes
        items[0].detail = current.sending ? "对端已接收" : "已保存"
        items[0].local = saved
    }

    mutating func stop(id: UUID, reason: String) {
        guard active?.id == id else { return }
        items[0].category = .incomplete
        items[0].detail = reason
    }
}

#if os(iOS)
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MobileAccountFilesSheet: View {
    @ObservedObject var account: MobileAccountManager
    let device: AccountPeerState
    @Environment(\.dismiss) private var dismiss
    @State private var route: MobileAccountRoute?
    @State private var request: MobileAccountFileRequest?
    @State private var client: FileTransferClient?
    @State private var listing: FileDirectoryListing?
    @State private var folder: URL?
    @State private var importing = false
    @State private var mediaPicker = false
    @State private var selectedMedia: PhotosPickerItem?
    @State private var work: Task<Void, Never>?
    @State private var operationID: UUID?
    @State private var history = MobileTransferHistory()
    @State private var message: String?
    @State private var connectedBanner = false
    @State private var disconnection: String?
    @State private var membership: MobileAccountMembership?
    @State private var pendingDestination: Source?
    @State private var browsing = false
    @State private var cancelling = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private enum Source { case media, file }
    private var ready: Bool { listing != nil && client != nil && work == nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if listing == nil && message == nil {
                    ProgressView("正在连接文件服务").padding()
                } else if connectedBanner {
                    Label("连接成功", systemImage: "checkmark.circle.fill")
                        .font(.subheadline).foregroundStyle(MobilePalette.success)
                        .padding(10).frame(maxWidth: .infinity).background(MobilePalette.tint)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                List {
                    transferTools
                    if let message {
                        Section {
                            Text(message).font(.subheadline)
                            if client == nil {
                                Button("重新连接") { Task { await open() } }
                            }
                        }
                    }
                    if browsing { remoteDirectory }
                    taskSections
                    if !browsing { remoteDirectory }
                }
            }
            .navigationTitle(device.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { close(); dismiss() } }
            }
        }
        .task { await open() }
        .task(id: connectedBanner) {
            guard connectedBanner else { return }
            do { try await Task.sleep(for: .seconds(1.1)) } catch { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { connectedBanner = false }
        }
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
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { message = error.localizedDescription }
            }
        }
        .photosPicker(isPresented: $mediaPicker, selection: $selectedMedia,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: selectedMedia) { _, item in
            guard let item else { return }
            selectedMedia = nil
            uploadMedia(item)
        }
        .onReceive(account.$snapshot) { snapshot in
            if let membership, membership != MobileAccountMembership(snapshot) {
                close()
                history = MobileTransferHistory()
                dismiss()
                return
            }
            if let request {
                do { try request.validate(snapshot) }
                catch { close(); history = MobileTransferHistory(); message = "账号线路已失效。" }
            }
        }
        .onDisappear { close() }
    }

    private var transferTools: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 8))
        return Section {
            layout {
                transferButton("照片与视频", "photo.on.rectangle", .green) { select(.media) }
                transferButton("发送文件", "folder.fill", .orange) { select(.file) }
                transferButton("从电脑下载", "arrow.down.to.line", MobilePalette.brand) {
                    pendingDestination = nil
                    browsing = true
                    message = "选择远端目录中的文件下载。"
                }
            }
            .disabled(!ready)
        }
    }

    private func transferButton(_ title: String, _ symbol: String, _ color: Color,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol).font(.title2).foregroundStyle(color)
                    .frame(width: 48, height: 48).background(color.opacity(0.12), in: Circle())
                Text(title).font(.footnote).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var remoteDirectory: some View {
        if let listing {
            Section {
                if let pendingDestination {
                    if !listing.isVirtualRoot {
                        Button("发送到此目录") { select(pendingDestination) }
                    }
                    Button("取消选择目录") { self.pendingDestination = nil; message = nil; browsing = false }
                }
                if let parent = listing.parentPath {
                    Button { browse(parent) } label: { Label("上一级", systemImage: "arrow.up") }
                }
                ForEach(listing.entries) { entry in
                    Button {
                        if entry.kind == .file { download(entry) } else { browse(entry.path) }
                    } label: {
                        HStack {
                            Label(entry.name, systemImage: entry.kind == .file ? "doc" : "folder")
                            Spacer()
                            if entry.kind == .file {
                                Text(byteLabel(entry.size)).font(.caption).foregroundStyle(MobilePalette.muted)
                            } else { Image(systemName: "chevron.right").font(.caption) }
                        }
                    }
                    .disabled(pendingDestination != nil && entry.kind == .file)
                }
                if listing.entries.isEmpty { Text("此目录为空").foregroundStyle(MobilePalette.muted) }
            } header: {
                Text(listing.displayName)
            } footer: {
                if listing.truncated { Text("远端仅返回了部分项目。") }
            }
            .disabled(!ready)
        }
    }

    private var taskSections: some View {
        Section {
            ForEach(MobileTransferHistory.Category.allCases) { category in
                let items = history.items.filter { $0.category == category }
                if !items.isEmpty || category != .incomplete {
                    if category == .active {
                        Text("\(category.rawValue)（\(items.count)）")
                        ForEach(items) { taskRow($0) }
                    } else {
                        DisclosureGroup("\(category.rawValue)（\(items.count)）") {
                            ForEach(items) { taskRow($0) }
                        }
                        .disabled(items.isEmpty)
                    }
                }
            }
        } footer: {
            Text("仅显示本次打开文件页期间的最近 100 项。")
        }
    }

    private func taskRow(_ item: MobileTransferHistory.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(item.name, systemImage: item.sending ? "arrow.up.circle" : "arrow.down.circle")
                .lineLimit(2)
            HStack {
                Text(item.detail)
                Spacer()
                if let total = item.total, item.category == .active {
                    Text("\(byteLabel(item.bytes)) / \(byteLabel(total))")
                } else if item.total != nil { Text(byteLabel(item.bytes)) }
            }
            .font(.caption).foregroundStyle(MobilePalette.muted)
            if item.category == .active {
                if let total = item.total, total > 0 {
                    ProgressView(value: Double(item.bytes), total: Double(total))
                } else { ProgressView() }
                Button(cancelling ? "正在取消…" : "取消传输", role: .cancel) { stop(item.id) }
                    .buttonStyle(.borderless).disabled(cancelling)
            }
            if let url = item.local {
                ShareLink(item: url) { Label("打开或分享", systemImage: "square.and.arrow.up") }
            }
        }
    }

    private func byteLabel(_ bytes: UInt64) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .file))
    }

    private func select(_ source: Source) {
        guard ready else { return }
        guard listing?.isVirtualRoot == false else {
            pendingDestination = source
            browsing = true
            message = "请先选择电脑上的接收目录。"
            return
        }
        pendingDestination = nil
        message = nil
        browsing = false
        if source == .media { mediaPicker = true } else { importing = true }
    }

    private func open() async {
        guard !Task.isCancelled, request == nil else { return }
        guard let request = MobileAccountFileRequest(snapshot: account.snapshot, deviceID: device.uuid) else {
            message = "账号线路已失效。"
            return
        }
        self.request = request
        membership = MobileAccountMembership(account.snapshot)
        disconnection = nil
        message = nil
        do {
            try request.validate(account.snapshot)
            let base = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true).resolvingSymlinksInPath()
            let directory = base.appendingPathComponent("QuietDesk Files", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let route = try await account.openRoute(to: device.uuid, reuse: false, tool: .init(.files, bytes: 0))
            guard self.request === request else { route.close(); return }
            self.route = route
            try request.validate(account.snapshot)
            let client = try FileTransferClient(host: route.endpoint.host, port: route.endpoint.port,
                                                key: route.credential.pairingKey, localScope: .directoryOnly(directory)) { [weak request] error in
                Task { @MainActor in
                    guard let request, self.request === request else { return }
                    // A completed upload can be followed immediately by a failed listing.
                    // Allow its result to reach the ledger before invalidating the operation.
                    if operationID != nil {
                        disconnection = error.localizedDescription
                    } else {
                        close()
                        message = error.localizedDescription
                    }
                }
            }
            self.client = client
            _ = try await client.connect()
            try request.validate(account.snapshot)
            let listing = try await client.listDirectory("")
            try request.validate(account.snapshot)
            folder = directory
            self.listing = listing
            connectedBanner = true
        } catch {
            guard self.request === request else { return }
            close()
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func browse(_ path: String) {
        run { client, _ in
            let result = try await client.listDirectory(path)
            try Task.checkCancellation()
            listing = result
            if pendingDestination != nil { message = "请选择电脑上的接收目录。" }
        }
    }

    private func uploadMedia(_ item: PhotosPickerItem) {
        run(name: "照片或视频", sending: true) { client, id in
            guard let files = try await item.loadTransferable(type: MobileOutgoingFiles.self),
                  let source = files.urls.first else { throw DeskError.invalid("无法读取所选照片或视频") }
            defer { withExtendedLifetime(files) {} }
            try Task.checkCancellation()
            try await send(source, id: id, client: client)
        }
    }

    private func upload(_ source: URL) {
        run(name: source.lastPathComponent, sending: true) { client, id in
            try await send(source, id: id, client: client)
        }
    }

    private func send(_ source: URL, id: UUID, client: FileTransferClient) async throws {
        guard let destination = listing?.path, !destination.isEmpty, let folder else {
            throw DeskError.invalid("请先选择上传目录")
        }
        let staging = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = source.lastPathComponent
        try FileTransferPath.validateName(name)
        let file = staging.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let size = try await Task.detached(priority: .utility) { () throws -> UInt64 in
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw DeskError.invalid("请选择普通文件")
            }
            try FileManager.default.copyItem(at: source, to: file)
            guard let count = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, count >= 0 else {
                throw DeskError.invalid("无法读取文件大小")
            }
            return UInt64(count)
        }.value
        try Task.checkCancellation()
        try await confirmTraffic(size: size, id: id)
        history.progress(id: id, bytes: 0, total: size, name: name)
        let result = try await client.upload(id: id, sourcePath: file.path, destinationDirectory: destination,
                                             relativePath: name, expectedSize: size, expectedModifiedAt: nil,
                                             resumeIfPartial: false, progress: { @Sendable update in
            Task { @MainActor in history.progress(id: id, bytes: update.receivedBytes, total: size) }
        })
        guard operationID == id else { return }
        history.finish(id: id, bytes: result.bytes)
        message = "已发送「\(name)」"
        do {
            let refreshed = try await client.listDirectory(destination)
            if operationID == id { listing = refreshed }
        } catch {
            if operationID == id { message = "已发送「\(name)」，目录刷新失败。" }
        }
    }

    private func confirmTraffic(size: UInt64, id: UUID) async throws {
        guard let route, operationID == id else { throw CancellationError() }
        if let quote = route.trafficQuote {
            let current = try await quote.refreshed(through: account)
            _ = try await MobileTrafficConfirmation.approve(current, bytes: size)
            try Task.checkCancellation()
            guard route === self.route, operationID == id else { throw CancellationError() }
            try account.validate(route)
        }
    }

    private func download(_ entry: FileBrowserEntry) {
        guard let folder else { return }
        run(name: entry.name, sending: false, total: entry.size) { client, id in
            try await confirmTraffic(size: entry.size, id: id)
            let result = try await client.downloadForMobileAccount(id: id, entry: entry, directory: folder.path) { @Sendable update in
                Task { @MainActor in history.progress(id: id, bytes: update.receivedBytes, total: entry.size) }
            }
            guard operationID == id else { return }
            let saved = URL(fileURLWithPath: result.finalPath)
            history.finish(id: id, bytes: result.bytes, saved: saved)
            message = "已保存「\(saved.lastPathComponent)」"
        }
    }

    private func run(name: String? = nil, sending: Bool = false, total: UInt64? = nil,
                     _ action: @escaping @MainActor (FileTransferClient, UUID) async throws -> Void) {
        guard let client, let request, work == nil else { return }
        let id = UUID()
        operationID = id
        message = nil
        cancelling = false
        if let name {
            browsing = false
            history.begin(id: id, name: name, sending: sending, total: total)
        }
        work = Task { @MainActor in
            defer {
                if operationID == id {
                    operationID = nil
                    work = nil
                    cancelling = false
                    if let disconnection {
                        close()
                        if message == nil { message = disconnection }
                    }
                }
            }
            do {
                try request.validate(account.snapshot)
                try Task.checkCancellation()
                try await action(client, id)
            } catch {
                guard operationID == id else { return }
                let feedback: String
                switch error {
                case FileTransferClientError.stopped, is CancellationError: feedback = "已取消传输"
                default: feedback = error.localizedDescription
                }
                history.stop(id: id, reason: feedback)
                if case FileTransferClientError.disconnected = error { close() }
                message = feedback
            }
        }
    }

    private func stop(_ id: UUID) {
        guard let client, history.active?.id == id, !cancelling else { return }
        cancelling = true
        work?.cancel()
        Task {
            do { try await client.stopTransfer(id: id, deletePartial: true) }
            catch { if operationID == id { message = error.localizedDescription } }
        }
    }

    private func close() {
        if let current = history.active { history.stop(id: current.id, reason: "文件连接已关闭") }
        connectedBanner = false
        disconnection = nil
        pendingDestination = nil
        request?.close()
        request = nil
        operationID = nil
        work?.cancel()
        work = nil
        if let client { Task { await client.close() } }
        client = nil
        listing = nil
        route?.close()
        route = nil
    }
}
#endif
