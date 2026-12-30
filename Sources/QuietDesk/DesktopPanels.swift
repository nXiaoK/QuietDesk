import AppKit
import QuietDeskCore

@MainActor
final class WorkspacePanels {
    var changed: (() -> Void)?
    private(set) var page: String? { didSet { changed?() } }
    private(set) var token = UUID().uuidString { didSet { changed?() } }
    var message: String? { didSet { changed?() } }
    var problem: String? { didSet { changed?() } }
    var traffic = WorkspaceTraffic()
    var relay: WorkspaceRelayDraft?
    var benchmark: RouteQualityBenchmarkRunner?
    var originalMapping: PortMappingRule?
    var mappingEdit: UUID?
    var mappingRecordID: UUID?
    weak var permissionGuide: PermissionGuide?
    weak var releasedSession: DeskModel?
    var sessionID: UUID?
    var reportID: UUID?
    var anonymousReport: Data?
    var listOffset = 0
    var opaqueIDs: [String: String] = [:]
    var selectedDevice: String?
    var requestedID: Int? { didSet { changed?() } }
    var viewOnly = false
    weak var scanningModel: DeskModel?
    var newBookGroup = UUID()
    var notes = [AccountSessionNotes.Note]() { didSet { changed?() } }
    var notesScope: AccountSessionNotes?
    var notesTask: Task<Void, Never>? { didSet { changed?() } }
    var accountIdentity: WorkspaceAccountIdentity?
    var enrollmentID = UUID()
    var approvalID = UUID()
    var enrollmentExpiry = Date.distantPast
    var enrollmentVisible = false
    var qrAddress: String?
    var idCodeIssued: Int64?
    var codeExpiry = Date.distantPast
    var idExpiry = Date.distantPast
    var accessBusy = false { didSet { changed?() } }
    var idLists: AccountIDListState? { didSet { changed?() } }
    var idListOwner: AccountInstallationBinding?
    var idListTask: Task<Void, Never>? { didSet { changed?() } }
    var fileSession: UUID?
    weak var fileManager: FileTransferManager?
    var queueOffset = 0
    var historyOffset = 0
    var finderDrop: WorkspaceFinderDrop? { didSet { changed?() } }
    var selectedFolder: URL? { didSet { changed?() } }
    var distributionSources: [URL] = [] { didSet { changed?() } }
    var pickerOpen = false { didSet { changed?() } }
    var assistance: TemporaryAssistanceViewer?
    var directory: WorkspaceDirectory?
    let devicePreview = FocusedDevicePreview()
    var approval: WorkspaceLocalApproval? { didSet { changed?() } }
    var inbound: WorkspaceInbound?

    func hideCodes() {
        traffic.forgetSecret()
        assistance?.hideCodes()
        enrollmentVisible = false
        enrollmentExpiry = .distantPast
        qrAddress = nil
        idCodeIssued = nil
        idExpiry = .distantPast
        codeExpiry = .distantPast
    }

    func rowID(_ key: String) -> String {
        if let token = opaqueIDs[key] { return token }
        let value = UUID().uuidString
        opaqueIDs[key] = value
        return value
    }

    var english: Bool { Bundle.main.preferredLocalizations.first?.hasPrefix("en") == true }
    func t(_ zh: String, _ en: String) -> String { english ? en : zh }

    /// Rotate the capability whenever an operation would refer to a different owner or workflow.
    func resetFields() { token = UUID().uuidString }

    func dismiss() {
        if let fileSession { fileManager?.dismiss(fileSession) }
        finderDrop = nil
        fileSession = nil
        fileManager = nil
        queueOffset = 0
        historyOffset = 0
        selectedFolder = nil
        distributionSources = []
        assistance?.finish("已关闭临时协助", reportReason: .local)
        assistance = nil
        directory?.stop()
        directory = nil
        devicePreview.update(nil)
        permissionGuide?.close()
        permissionGuide = nil
        inbound?.pause()
        inbound = nil
        approval?.cancelRequest()
        approval = nil
        page = nil
        message = nil
        problem = nil
        traffic.stop()
        traffic = WorkspaceTraffic()
        relay?.cancel()
        relay = nil
        benchmark?.shutdown()
        benchmark = nil
        originalMapping = nil
        mappingEdit = nil
        mappingRecordID = nil
        releasedSession?.resumeControlAfterLocalUI()
        releasedSession = nil
        sessionID = nil
        reportID = nil
        anonymousReport = nil
        listOffset = 0
        opaqueIDs.removeAll()
        scanningModel?.stopLANScan()
        scanningModel = nil
        selectedDevice = nil
        requestedID = nil
        viewOnly = false
        notesTask?.cancel()
        notesTask = nil
        accountIdentity = nil
        notesScope = nil
        notes = []
        hideCodes()
        idLists = nil
        idListOwner = nil
        idListTask?.cancel()
        idListTask = nil
        resetFields()
    }

    func open(_ page: String) {
        dismiss()
        self.page = page
        if ["devices", "byId", "newConnection"].contains(page) {
            viewOnly = UserDefaults.standard.bool(forKey: "viewerViewOnlyLock")
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { message = t("已复制", "Copied") }
        else { problem = t("无法复制", "Copy failed") }
    }
}
