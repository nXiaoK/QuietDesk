import AppKit
import QuietDeskCore

struct WorkspaceFinderDrop {
    let id = UUID().uuidString
    let urls: [URL]
}

extension WorkspacePanels {
    func acceptFinderDrop(_ drop: WorkspaceRequest.FinderDrop) {
        guard page == "files", token == drop.token, let id = fileSession,
              let session = fileManager?.session(id), !session.isDistribution else { return }
        guard !drop.paths.isEmpty, drop.paths.count <= 256,
              drop.paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
            problem = t("无法接收这批文件，请分批拖入。", "Drop a smaller batch of files.")
            return
        }
        finderDrop = WorkspaceFinderDrop(urls: drop.paths.map { URL(fileURLWithPath: $0) })
        message = t("请选择保存到本机或上传至远端。", "Choose a local or remote destination.")
        problem = nil
    }

    func openFiles(_ models: DeskModels, session: UUID?) {
        if session != nil && session == fileSession { return }
        open("files")
        fileManager = models.fileTransfers
        fileSession = session
    }

    func consumeFileError(_ models: DeskModels) {
        if let failure = models.fileTransferError {
            if page == nil { openFiles(models, session: nil) }
            models.fileTransferError = nil
            problem = failure
        }
    }

    // The picker is created in the native app. The renderer can select a
    // displayed item, but can never supply a local source path or grant.
    func chooseFiles(directory: URL? = nil, multiple: Bool = false, files: Bool = false,
                     _ selected: @escaping @MainActor ([URL]) throws -> Void) {
        guard !pickerOpen else { return }
        let current = token
        let picker = NSOpenPanel()
        picker.directoryURL = directory
        picker.canChooseFiles = files
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = multiple
        picker.resolvesAliases = false
        pickerOpen = true
        NSApp.activate(ignoringOtherApps: true)
        picker.begin { [weak self] response in
            guard let self else { return }
            pickerOpen = false
            guard response == .OK, !picker.urls.isEmpty, token == current else { return }
            do { try selected(picker.urls.map(\.standardizedFileURL)) }
            catch { problem = error.localizedDescription }
        }
    }
}
