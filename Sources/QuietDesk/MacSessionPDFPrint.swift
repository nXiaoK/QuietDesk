import AppKit
import PDFKit
import QuietDeskCore
import UniformTypeIdentifiers

@MainActor
protocol SessionPDFPrintPanel: AnyObject {
    var canPresent: Bool { get }
    func show(document: PDFDocument, title: String, completion: @escaping (SessionPDFPrintOutcome) -> Void)
    func cancel()
}

enum SessionPDFPrintOutcome: String, Codable {
    case submitted, finished, cancelled, failed

    var label: String {
        switch self {
        case .submitted: "系统已将作业提交到打印队列"
        case .finished: "系统打印操作已完成"
        case .cancelled: "PDF 打印任务已取消"
        case .failed: "PDF 打印任务未完成"
        }
    }
}

@MainActor
final class MacSessionPDFPrint: ObservableObject {
    nonisolated static let maximumBytes: UInt64 = 64 * 1024 * 1024

    private struct Control: Codable {
        enum Action: String, Codable { case offer, outcome }
        let action: Action
        let id: UUID
        var outcome: SessionPDFPrintOutcome?
        var fromQueue: Bool?
    }

    private final class Job {
        let id: UUID
        let directory: URL
        let transfer: ClipboardTransfer
        var receivedBegin = false
        var transferred = false
        var pendingPrintResult: SessionPDFPrintOutcome?
        var fromQueue = false
        var sourceDirectory: URL?

        init(id: UUID, host: Bool, temporaryDirectory: URL) {
            self.id = id
            directory = temporaryDirectory.appendingPathComponent("QuietDeskPrint-\(UUID())", isDirectory: true)
            transfer = ClipboardTransfer(storage: directory, requireFileApproval: true, allowsChunkWindow: false,
                                         allowsDecoupledFileTransfer: true,
                                         singleFileReceiveLimit: host ? nil : MacSessionPDFPrint.maximumBytes)
        }
    }

    @Published private(set) var offer: ClipboardFileOffer?
    @Published private(set) var active = false
    @Published private(set) var readyName: String?
    @Published private(set) var status: String?
    @Published private(set) var permitted = false
    @Published private(set) var queuePermitted = false
    @Published private(set) var queueName: String?
    var queueURI: String? { queueName == nil ? nil : ingress?.uri }
    @Published private(set) var queuedJob: MacPrintIngress.Job?
    @Published private(set) var queueActive = false
    private(set) var selecting = false
    var selectionChanged: (() -> Void)?
    private let host: Bool
    private let temporaryDirectory: URL
    private let makePanel: (@MainActor () -> SessionPDFPrintPanel)?
    private let consoleUnlocked: () -> Bool
    private weak var extensions: AppleSessionExtensions?
    private var allowed = { false }
    private var send: (Message) -> Void = { _ in }
    private var selectPanel: NSOpenPanel?
    private var job: Job?
    private var readyDocument: PDFDocument?
    private var printPanel: SessionPDFPrintPanel?
    private var expiry: Task<Void, Never>?
    private var ingress: MacPrintIngress?
    private var seenQueueOffers = Set<UUID>()
    private var localConfirmation: () -> Bool = { false }

    init(host: Bool, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         consoleUnlocked: @escaping () -> Bool = { ScreenLockState.isUnlockedOnConsole },
         makePanel: (@MainActor () -> SessionPDFPrintPanel)? = nil) {
        self.host = host
        self.temporaryDirectory = temporaryDirectory
        self.consoleUnlocked = consoleUnlocked
        self.makePanel = makePanel
    }

    var available: Bool {
        extensions?.capabilities?.negotiated.isSuperset(of: [.sessionPDFPrint, .sessionPermissions]) == true && allowed()
    }

    private var queueNegotiated: Bool {
        extensions?.capabilities?.negotiated.contains(.sessionPrintQueue) == true
    }

    func register(in extensions: AppleSessionExtensions, allowed: @escaping () -> Bool,
                  localConfirmation: @escaping () -> Bool = { false }, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.allowed = allowed
        self.send = send
        self.localConfirmation = localConfirmation
        extensions.registerOutbound(.sessionPrintQueue)
        extensions.register(.pdfPrintControl, requiring: .sessionPDFPrint, consent: { .init(hostAllows: true, viewerAllows: true) },
                            onEnd: { [weak self] in
            self?.permitted = false
            self?.queuePermitted = false
            self?.seenQueueOffers.removeAll()
            self?.finish(.cancelled, notify: false)
        }) { [weak self] in
            try self?.receiveControl($0)
        }
        extensions.register(.pdfPrintFile, requiring: .sessionPDFPrint, consent: { [weak self] in
            .init(hostAllows: self?.available == true, viewerAllows: true)
        }) { [weak self] in self?.receiveFile($0.payload) }
    }

    func choosePDF() {
        guard host, available, !active, !selecting, !queueActive else { return }
        selecting = true
        selectionChanged?()
        let panel = NSOpenPanel()
        selectPanel = panel
        panel.title = "选择交给控制端打印的 PDF"
        panel.prompt = "发送打印请求"
        panel.allowedContentTypes = [.pdf]
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        panel.begin { [weak self, weak panel] response in
            guard let self, let panel, self.selectPanel === panel else { return }
            self.closePicker()
            if response == .OK, ScreenLockState.isUnlockedOnConsole, let url = panel.url { self.sendPDF(url) }
        }
    }

    func sendPDF(_ url: URL) {
        guard host, available, !active, !queueActive else { return }
        do {
            try FileTransferPath.validateName(url.lastPathComponent)
            let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard url.lastPathComponent.utf8.count <= 120, url.pathExtension.lowercased() == "pdf", properties.isRegularFile == true,
                  properties.isSymbolicLink == false, let size = properties.fileSize,
                  size > 0, UInt64(size) <= Self.maximumBytes else {
                throw DeskError.invalid("请选择 64 MiB 以内、文件名不超过 120 字节的普通 PDF 文件")
            }
            dispatchPDF(url, sourceDirectory: nil)
        } catch {
            status = error.localizedDescription
        }
    }

    func startQueue() {
        guard host, available, queueNegotiated, !active, !queueActive, !selecting, localConfirmation() else { return }
        do {
            let ingress = try MacPrintIngress(root: temporaryDirectory)
            self.ingress = ingress
            let name = ingress.name
            queueActive = true
            status = "正在开启本机打印队列"
            ingress.watch(allowed: { [weak self] in
                self?.available == true && self?.consoleUnlocked() == true
            }, ready: { [weak self] in
                self?.queueName = name
                self?.status = "一次性队列已就绪 · 等待本机应用提交 PDF（最多 64 MiB）"
            }, completion: { [weak self] result in
                guard let self else { return }
                self.ingress = nil
                self.queueName = nil
                switch result {
                case .success(let queuedJob):
                    self.queuedJob = queuedJob
                    self.status = "本机队列已接收 PDF · 请预览并确认发送给此会话"
                    self.expiry = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(120)) } catch { return }
                        self?.finish(.cancelled, detail: "预览确认已超时 · 请重新开启队列")
                    }
                case .failure(let error):
                    self.queueActive = false
                    self.status = switch error {
                    case MacPrintIngress.Failure.invalidJob: "本机作业已取消或无法读取 · 请重新开启队列"
                    case MacPrintIngress.Failure.expired: "等候本机应用提交已超时 · 请重新开启队列"
                    case is CancellationError: "本机队列已关闭"
                    default: "本机打印队列不可用 · 请重新开启队列"
                    }
                }
            })
        } catch {
            status = "无法开启本机打印队列"
        }
    }

    func sendQueuedPDF() {
        guard available, localConfirmation(), let queuedJob else { return }
        self.queuedJob = nil
        queueActive = false
        expiry?.cancel()
        expiry = nil
        dispatchPDF(queuedJob.file, sourceDirectory: queuedJob.temporaryDirectory)
    }

    private func dispatchPDF(_ url: URL, sourceDirectory: URL?) {
        let job = begin(UUID())
        job.sourceDirectory = sourceDirectory
        job.fromQueue = sourceDirectory != nil
        status = "等待控制端接收 PDF"
        sendControl(.init(action: .offer, id: job.id, fromQueue: job.fromQueue ? true : nil))
        job.transfer.sendExplicitFiles([url])
    }

    func accept() {
        guard let job, let offer, available else { return }
        guard !job.fromQueue || localConfirmation() else { return }
        self.offer = nil
        status = "正在接收 PDF"
        job.transfer.respondToFileOffer(id: offer.id, accept: true)
    }

    func openPanel(on parent: NSWindow? = nil) {
        guard available, let job, let document = readyDocument, let name = readyName else { return }
        guard !job.fromQueue || localConfirmation() else { return }
        let panel: SessionPDFPrintPanel
        if let makePanel {
            panel = makePanel()
        } else if let parent, parent.isVisible {
            panel = SystemPDFPrintPanel(parent: parent)
        } else {
            status = QuietDeskText.text("请返回当前会话窗口再打印。")
            return
        }
        guard panel.canPresent else {
            status = "另一个系统打印面板已打开，关闭后可重试"
            return
        }
        readyName = nil
        status = "系统打印面板已打开"
        printPanel = panel
        panel.show(document: document, title: name) { [weak self, weak job] result in
            guard let self, let job, self.job === job else { return }
            self.finish(result)
        }
    }

    func cancel() { finish(.cancelled) }

    func accessChanged() {
        let current = available
        if permitted != current { permitted = current }
        let queueCurrent = current && queueNegotiated
        if queuePermitted != queueCurrent { queuePermitted = queueCurrent }
        if !current { finish(.cancelled) }
    }

    private func closePicker() {
        guard selecting else { return }
        selecting = false
        let panel = selectPanel
        selectPanel = nil
        panel?.cancel(nil)
        selectionChanged?()
    }

    private func begin(_ id: UUID) -> Job {
        let job = Job(id: id, host: host, temporaryDirectory: temporaryDirectory)
        self.job = job
        active = true
        job.transfer.onSend = { [weak self, weak job] message in
            DispatchQueue.main.async {
                guard let self, let job, self.job === job, self.available else { return }
                var payload = withUnsafeBytes(of: id.uuid) { Data($0) }
                payload.append(message.kind.rawValue)
                payload.append(message.payload)
                self.send(Message(.pdfPrintFile, payload))
            }
        }
        job.transfer.onFileResult = { [weak self, weak job] result in
            DispatchQueue.main.async {
                guard let self, let job, self.job === job else { return }
                self.fileResult(result, job: job)
            }
        }
        if !host {
            job.transfer.onFileOffer = { [weak self, weak job] offer in
                DispatchQueue.main.async {
                    guard let self, let job, self.job === job, let offer else { return }
                    guard offer.names.count == 1, let name = offer.names.first,
                          (name as NSString).pathExtension.lowercased() == "pdf" else {
                        self.finish(.failed)
                        return
                    }
                    self.offer = offer
                    self.status = "被控端请求打印 PDF"
                }
            }
        }
        expiry = Task { [weak self, weak job] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let self, let job, self.job === job else { return }
            self.finish(.failed, detail: "PDF 打印任务已超时")
        }
        return job
    }

    private func fileResult(_ result: ClipboardFileResult, job: Job) {
        switch result.outcome {
        case .cancelled: finish(.cancelled)
        case .failed: finish(.failed)
        case .completed:
            guard available else { finish(.cancelled); return }
            job.transferred = true
            if host {
                if let result = job.pendingPrintResult { finish(result, notify: false, receivedOutcome: true) }
                else { status = "PDF 已传输 · 等待控制端打印" }
            } else {
                guard result.files.count == 1, let url = result.files.first,
                      let document = PDFDocument(url: url), !document.isLocked, document.allowsPrinting,
                      document.pageCount > 0 else {
                    finish(.failed, detail: "PDF 无法打开或不允许打印")
                    return
                }
                readyDocument = document
                readyName = url.lastPathComponent
                status = "PDF 已接收 · 可以打开系统打印面板"
            }
        }
    }

    private func finish(_ result: SessionPDFPrintOutcome, notify: Bool = true,
                        receivedOutcome: Bool = false, detail: String? = nil) {
        closePicker()
        if queueActive {
            ingress?.stop()
            ingress = nil
            if let queuedJob { try? FileManager.default.removeItem(at: queuedJob.temporaryDirectory) }
            queuedJob = nil
            queueName = nil
            queueActive = false
            expiry?.cancel()
            expiry = nil
            status = detail ?? result.label
        }
        guard let job else { return }
        self.job = nil
        expiry?.cancel()
        expiry = nil
        offer = nil
        active = false
        readyName = nil
        let panel = printPanel
        printPanel = nil
        panel?.cancel()
        readyDocument = nil
        job.transfer.stop {
            try? FileManager.default.removeItem(at: job.directory)
            if let sourceDirectory = job.sourceDirectory { try? FileManager.default.removeItem(at: sourceDirectory) }
        }
        if notify { sendControl(.init(action: .outcome, id: job.id, outcome: result)) }
        let transferStatus = job.transferred ? "PDF 传输完成 · " : ""
        let remoteResult = host && !notify && (result == .submitted || result == .finished) ? "控制端报告：" : ""
        let paperStatus = job.fromQueue && result == .submitted ? " · 出纸状态未知" : ""
        if job.fromQueue && host && !receivedOutcome {
            status = transferStatus + "打印结果未确认 · 重试前请核对控制端队列"
        } else {
            status = detail ?? transferStatus + remoteResult + result.label + paperStatus
        }
    }

    private func sendControl(_ control: Control) {
        if let message = try? Wire.json(.pdfPrintControl, control) { send(message) }
    }

    private func receiveControl(_ message: Message) throws {
        guard message.payload.count <= 256 else { return }
        let control = try Wire.readJSON(Control.self, message.payload)
        switch control.action {
        case .offer where !host:
            guard job?.id != control.id else { return }
            guard !seenQueueOffers.contains(control.id) else { return }
            if control.fromQueue == true {
                guard queueNegotiated, seenQueueOffers.count < 1024 else {
                    sendControl(.init(action: .outcome, id: control.id, outcome: .cancelled))
                    return
                }
                seenQueueOffers.insert(control.id)
            }
            guard available, job == nil else {
                sendControl(.init(action: .outcome, id: control.id, outcome: .cancelled))
                return
            }
            begin(control.id).fromQueue = control.fromQueue == true
        case .outcome:
            guard let job, job.id == control.id, let result = control.outcome else { return }
            if result == .submitted || result == .finished {
                guard host else { return }
                if !job.transferred { job.pendingPrintResult = result; return }
            }
            finish(result, notify: false, receivedOutcome: true)
        default:
            break
        }
    }

    private func receiveFile(_ payload: Data) {
        guard let job, payload.count > 17,
              payload.count <= 17 + 32_768 + 32,
              payload.prefix(16).withUnsafeBytes({ UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }) == job.id,
              let kind = MessageKind(rawValue: payload[payload.startIndex + 16]) else { return }
        switch kind {
        case .clipboardReceipt where host, .clipboardCancel:
            break
        case .clipboardBegin where !host && !job.receivedBegin:
            job.receivedBegin = true
        case .clipboardEntry, .clipboardChunk, .clipboardEnd:
            guard !host, job.receivedBegin, !job.transferred else { return }
        default:
            return
        }
        job.transfer.receive(Message(kind, Data(payload.dropFirst(17))))
    }
}

@MainActor
private final class SystemPDFPrintPanel: NSObject, SessionPDFPrintPanel {
    private static weak var current: SystemPDFPrintPanel?
    private weak var window: NSWindow?
    private weak var ownedSheet: NSWindow?
    init(parent: NSWindow) { window = parent }
    var canPresent: Bool { Self.current == nil && window?.isVisible == true && window?.attachedSheet == nil }

    func show(document: PDFDocument, title: String, completion: @escaping (SessionPDFPrintOutcome) -> Void) {
        guard canPresent, let window, let jobSettings = NSPrintInfo.shared.copy() as? NSPrintInfo,
              let operation = document.printOperation(for: jobSettings, scalingMode: .pageScaleToFit, autoRotate: true) else {
            completion(.failed)
            return
        }
        Self.current = self
        operation.jobTitle = title
        let printInfo = operation.printInfo
        NSPrintPanel().beginSheet(using: printInfo, on: window) { [weak self] result in
            guard let self, Self.current === self, self.window === window else { return }
            self.close()
            guard result == .printed else { completion(.cancelled); return }
            operation.printInfo = printInfo
            operation.jobTitle = title
            operation.showsPrintPanel = false
            operation.showsProgressPanel = false
            guard operation.run() else { completion(.failed); return }
            completion(printInfo.jobDisposition == .spool ? .submitted : .finished)
        }
        ownedSheet = window.attachedSheet
    }

    func cancel() {
        let parent = window, sheet = ownedSheet
        close()
        if let parent, let sheet, parent.attachedSheet === sheet {
            parent.endSheet(sheet, returnCode: .cancel)
        }
    }

    private func close() {
        ownedSheet = nil
        window = nil
        if Self.current === self { Self.current = nil }
    }
}
