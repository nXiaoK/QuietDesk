#if os(iOS)
import CoreTransferable
import PhotosUI
import QuietDeskCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension MobileOutgoingFiles: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try MobileOutgoingFiles(copying: [received.file])
        }
        FileRepresentation(importedContentType: .image) { received in
            try MobileOutgoingFiles(copying: [received.file])
        }
    }
}

struct MobileSessionClipboardPage: View {
    @ObservedObject var session: MobileViewerSession
    @State private var outgoingText = ""
    @State private var showingFileImporter = false
    @State private var showingPhotos = false
    @State private var selectionChannel: MobileFileChannel?
    @State private var exportingFiles = false
    @State private var exportStatus: String?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var loadingFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(QuietDeskText.text("按需剪贴板与文件传输（零后台读取）"))
                .font(.subheadline).foregroundStyle(MobilePalette.Session.secondary)
            SessionCard {
                TextField(QuietDeskText.text("输入要发送到远端的文字"), text: $outgoingText)
                    .padding(.horizontal, 20).frame(minHeight: 56)
                SessionDivider()
                SessionRow(title: "发送上方文字") {
                    guard !outgoingText.isEmpty else { return }
                    session.pushClipboardText(outgoingText)
                    outgoingText = ""
                }.disabled(outgoingText.isEmpty || !session.permitsSessionOperation(.clipboardToHost))
                SessionDivider()
                SessionRow(title: "发送本机剪贴板") {
                    if let image = UIPasteboard.general.image, let png = image.pngData() {
                        session.pushClipboardPNG(png)
                    } else if let text = UIPasteboard.general.string, !text.isEmpty {
                        session.pushClipboardText(text)
                    }
                }.disabled(!session.permitsSessionOperation(.clipboardToHost))
                SessionDivider()
                SessionRow(title: "拉取远端剪贴板",
                           value: session.remoteClipboardManifest.map { $0.kind == .png ? "远端已复制图片" : "远端已复制文字" }) {
                    session.pullRemoteClipboard()
                }.disabled(!session.permitsSessionOperation(.clipboardToViewer))
                if let text = session.lastReceivedClipboardText {
                    SessionDivider()
                    Text(text).font(.caption).lineLimit(4).padding()
                    SessionRow(title: "写入本机剪贴板") { UIPasteboard.general.string = text }
                }
                if let png = session.lastReceivedClipboardPNG, let image = UIImage(data: png) {
                    SessionDivider()
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 120)
                    SessionRow(title: "保存图片到本机剪贴板") { UIPasteboard.general.image = image }
                }
            }
            SessionCard {
                SessionRow(title: "选择文件发送到远端…", symbol: "paperplane") {
                    selectionChannel = session.fileChannel
                    showingFileImporter = selectionChannel != nil
                }
                SessionDivider()
                SessionRow(title: "从相册选择图片作为文件发送…", symbol: "photo") {
                    selectionChannel = session.fileChannel
                    showingPhotos = selectionChannel != nil
                }
            }
            .disabled(loadingFiles || session.fileReview != nil || session.fileChannel == nil || !session.permitsSessionOperation(.filesToHost))
            if let status = exportStatus ?? session.clipboardStatusMessage {
                Text(QuietDeskText.text(status)).font(.caption).foregroundStyle(MobilePalette.Session.secondary)
            }
            if !session.savedFileURLs.isEmpty {
                SessionCard {
                    SessionRow(title: "导出已接收文件…", symbol: "square.and.arrow.up",
                               value: QuietDeskText.count(session.savedFileURLs.count, key: "%lld 项")) { exportingFiles = true }
                }
            }
        }
        .sheet(isPresented: $exportingFiles) {
            MobileSessionDocumentExport(urls: session.savedFileURLs) { saved in
                exportingFiles = false
                exportStatus = saved ? "已导出文件" : "已取消导出"
            }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $selectedPhotoItem, matching: .images, preferredItemEncoding: .current)
        .onDisappear { selectionChannel = nil }
        .task(id: selectedPhotoItem) {
            guard let item = selectedPhotoItem else { return }
            defer { if selectedPhotoItem == item { selectedPhotoItem = nil } }
            await prepareFiles {
                guard let files = try await item.loadTransferable(type: MobileOutgoingFiles.self) else {
                    throw DeskError.invalid("无法读取所选图片")
                }
                return files
            }
        }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else {
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    exportStatus = "无法选择文件：\(error.localizedDescription)"
                }
                return
            }
            guard !urls.isEmpty else { return }
            Task {
                await prepareFiles { try await Task.detached { try MobileOutgoingFiles(copying: urls) }.value }
            }
        }
    }

    private func prepareFiles(_ load: () async throws -> MobileOutgoingFiles) async {
        guard let channel = selectionChannel, channel == session.fileChannel else {
            exportStatus = "连接或文件授权已变化，请重新选择。"
            return
        }
        loadingFiles = true
        exportStatus = "正在读取所选文件…"
        defer { loadingFiles = false }
        do {
            let files = try await load()
            try Task.checkCancellation()
            guard channel == selectionChannel else { throw CancellationError() }
            exportStatus = nil
            session.sendFiles(files, channel: channel)
        } catch {
            exportStatus = Task.isCancelled || error is CancellationError ? nil : "文件读取失败：\(error.localizedDescription)"
        }
    }
}
#endif
