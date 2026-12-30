import AppKit
import QuietDeskCore

extension WorkspacePanels {
    func inspect(_ id: String) {
        open("devices")
        selectedDevice = id
    }

    func attempt(_ models: DeskModels, draft: ConnectionEntryDraft? = nil, applicationOnly: Bool? = nil,
                         _ action: () -> DeskModel?) throws {
        let viewer = models.viewer
        guard !viewer.working, !viewer.active, !viewer.isRunningRouteBenchmark else { throw DeskError.invalid(t("请稍后再试。", "Try again later.")) }
        let previous = viewer.hubConnectionDraft
        let mode = viewer.viewerApplicationOnly
        viewer.clearConnectionError()
        if let draft { viewer.hubConnectionDraft = draft }
        if let applicationOnly { viewer.viewerApplicationOnly = applicationOnly }
        guard action() != nil else {
            let failure = viewer.connectionFailure ?? t("无法发起连接，请检查连接信息。", "Check the connection details.")
            viewer.hubConnectionDraft = previous
            viewer.viewerApplicationOnly = mode
            viewer.clearConnectionError()
            throw DeskError.invalid(failure)
        }
        dismiss()
        NSApp.activate(ignoringOtherApps: true)
    }

    func openMapping(_ id: UUID) {
        open("mappings")
        mappingRecordID = id
        mappingEdit = UUID()
    }

    func openFiles(_ models: DeskModels, draft: ConnectionEntryDraft) throws {
        models.fileTransferError = nil
        models.openFileTransfer(draft)
        if let failure = models.fileTransferError {
            models.fileTransferError = nil
            throw DeskError.invalid(failure)
        }
    }
}
