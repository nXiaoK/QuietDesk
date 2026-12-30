import AppKit
import CoreImage
import AVFoundation
import PDFKit
import QuietDeskCore

/// Scope every control to a single live host connection. The workspace never
/// receives serial handles, document URLs, or the account session credential.
@MainActor
final class WorkspaceInbound {
    let id: UUID
    private var ports = [SessionSerialDevice]()
    private var previewTask: Task<Void, Never>?
    private var image: String?
    private var binding: VideoStreamState?
    private var previous: CollaborationPoint?
    private weak var speaker: MacPushToTalk?
    private var lease: Task<Void, Never>?

    init(_ id: UUID) { self.id = id }

    func release() {
        lease?.cancel()
        lease = nil
        speaker?.release()
        speaker = nil
        previous = nil
    }

    func perform(_ gesture: WorkspaceRequest.Gesture, host: DeskModel) {
        guard let session = host.inboundCollaboration(id), host.inboundSessionRows.contains(where: { $0.id == id }) else {
            release()
            return
        }
        switch gesture.kind {
        case .release: release()
        case .press:
            guard session.canSpeak, session.speakConsent, ScreenLockState.isUnlockedOnConsole else { release(); return }
            if speaker !== session.voice {
                release()
                speaker = session.voice
                session.voice.hold()
            }
            lease?.cancel()
            lease = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                if !Task.isCancelled { self?.release() }
            }
        case .point, .draw:
            guard image != nil, let binding, host.inboundAnnotationSource(id, declaration: binding) != nil,
                  session.drawable, session.annotationConsent,
                  let x = gesture.x, x <= 10000, let y = gesture.y, y <= 10000 else { previous = nil; return }
            let point = CollaborationPoint(id: 0, x: x, y: y)
            if gesture.kind == .point {
                if session.pointerMode, session.pointersAvailable { session.point(point) }
            } else if !session.pointerMode {
                if gesture.start == true { previous = nil }
                if session.draw(previous.map { [$0, point] } ?? [point]) { previous = point }
            }
        }
    }

    func local(_ ui: WorkspacePanels, _ host: DeskModel, _ title: String, _ detail: String, _ run: @escaping () -> Void) {
        guard ui.approval == nil else { return }
        let token = ui.token
        let since = ProcessInfo.processInfo.systemUptime
        ui.approval = WorkspaceLocalApproval(title, detail: detail, approve: { [weak ui, weak host, weak self] in
            guard let self, let host, let ui, ui.inbound === self, token == ui.token,
                  host.hasLocalDisplayConfirmation(since: since), host.inboundSessionRows.contains(where: { $0.id == self.id }) else { return }
            run()
        }, dismissed: { [weak ui] in
            ui?.approval = nil
        })
        ui.approval?.present()
    }

    func pause() {
        release()
        previewTask?.cancel()
        previewTask = nil
        image = nil
        binding = nil
    }

    private func updatePreview(_ ui: WorkspacePanels, _ models: DeskModels, _ session: MacCollaboration) {
        let host = models.host
        guard models.desktop.focused, session.annotationConsent, session.drawable, let canvas = session.declaration,
              let source = host.inboundAnnotationSource(id, declaration: canvas) else {
            if previewTask != nil { pause() }
            return
        }
        if binding == canvas && previewTask != nil { return }
        pause()
        binding = canvas
        let id = self.id
        previewTask = Task { [weak self, weak ui, weak models, weak source] in
            let context = CIContext(options: [.cacheIntermediates: false])
            while !Task.isCancelled {
                guard let source, let models, let ui, let self, ui.inbound === self, models.desktop.focused,
                      models.host.inboundAnnotationSource(id, declaration: canvas) === source else { break }
                let preview = await source.annotationImage(width: canvas.width, height: canvas.height, context: context)
                guard !Task.isCancelled, ui.inbound === self, models.desktop.focused,
                      models.host.inboundAnnotationSource(id, declaration: canvas) === source else { break }
                let encoded = WorkspaceImage.jpeg(preview)
                if encoded != image { image = encoded; ui.changed?() }
                try? await Task.sleep(for: .milliseconds(240))
            }
            if !Task.isCancelled { self?.pause(); ui?.changed?() }
        }
    }

    func state(_ ui: WorkspacePanels, _ models: DeskModels) -> RPC.HostSession {
        let host = models.host
        let t = ui.t
        let row = host.inboundSessionRows.first { $0.id == id }
        var data = RPC.HostSession(key: id.uuidString, name: row?.name ?? t("此会话已结束", "Session ended"), ended: row == nil,
                                   status: host.sessionDisplayModeNotice, grants: [], messages: [], chatReady: false, canMatch: false,
                                   canRestore: false, canNote: false, recordingRequested: false, recordingActive: false)
        guard let row else { pause(); return data }
        if !row.presenting {
            data.canRestore = host.ownsSessionDisplayMode(id)
            data.canMatch = !data.canRestore && host.canMatchSessionDisplay(id)
            if let video = host.activeVideoState, host.connected {
                data.status = [data.status, host.hostAppliedPresetTitle, video.settings.summary + host.activeVideoFormatSuffix]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            if let tools = host.inboundTools(id) {
                if tools.mayAllowScreenshot { data.grants.append(.init(grant: .screenshot, enabled: tools.screenshotAllowed)) }
                if tools.hasChat {
                    data.grants.append(.init(grant: .chat, enabled: tools.localChatConsent))
                    data.chatReady = tools.localChatConsent && tools.peerChatConsent
                    if tools.localChatConsent {
                        data.messages = tools.transcript.suffix(100).map { .init(incoming: $0.incoming, text: $0.text) }
                    }
                }
                let account = models.services.account
                data.canNote = host.inboundSessionNoteID(id) != nil && AccountSessionNotes(account.snapshot) != nil && ui.notesTask == nil && !account.busy
            }
        }
        if let share = host.inboundReverseShare(id), share.available {
            let phase: RPC.ReversePhase = switch share.phase {
            case .idle: .idle
            case .invited: .invited
            case .offered: .offered
            case .active: .active
            }
            data.reverse = .init(phase: phase, notice: share.notice)
        }
        if let camera = host.inboundCamera(id), camera.available || camera.status != nil {
            data.camera = .init(available: camera.available && !camera.selecting, active: camera.active, status: camera.status)
        }
        if let bridge = host.inboundSerialBridge(id), bridge.available || bridge.phase != .idle {
            var details = [bridge.device?.path, bridge.status].compactMap { $0 }
            switch bridge.phase {
            case .forwarding: details.append(t("转发中", "Forwarding"))
            case .awaitingPeer: details.append(t("等待对方批准写入", "Waiting for peer approval"))
            case .offered: break
            case .idle: details.append(t("只读取本机串口。115200 波特率，8N1，最长 5 分钟。", "Read for at most five minutes, 115200 baud, 8N1."))
            }
            data.serial = .init(idle: bridge.phase == .idle, ports: ports.map { .init(id: ui.rowID($0.path), name: $0.path) },
                                status: details.joined(separator: "\n"))
        }
        if let printer = host.inboundPDFPrint(id), printer.permitted || printer.active || printer.queueActive || printer.status != nil {
            let available = printer.permitted && !printer.active && !printer.queueActive
            var details = [printer.status, printer.queueName, printer.queueURI].compactMap { $0 }
            var preview: String?
            var jobKey: String?
            if printer.queueActive, let job = printer.queuedJob {
                if models.desktop.focused, let page = job.pdf.page(at: 0) {
                    let first = page.thumbnail(of: NSSize(width: 240, height: 240), for: .cropBox)
                    preview = WorkspaceImage.jpeg(first.cgImage(forProposedRect: nil, context: nil, hints: nil))
                }
                details.append([String(job.pdf.pageCount) + t(" 页", " pages"), job.media, job.sides].compactMap { $0 }.joined(separator: " · "))
                jobKey = ui.rowID(String(describing: ObjectIdentifier(job.pdf)))
            }
            data.print = .init(available: available && !printer.selecting, queueAvailable: available && printer.queuePermitted,
                               active: printer.active, queued: printer.queueActive, job: jobKey, thumbnail: preview,
                               status: details.joined(separator: "\n"))
        }
        if let session = host.inboundCollaboration(id) { collaboration(&data, ui, models, session) }
        else { pause() }
        return data
    }

    private func collaboration(_ data: inout RPC.HostSession, _ ui: WorkspacePanels, _ models: DeskModels, _ session: MacCollaboration) {
        updatePreview(ui, models, session)
        if session.annotationAvailable {
            data.grants.append(.init(grant: .annotation, enabled: session.annotationConsent))
            if session.drawable && session.annotationConsent, let canvas = session.declaration {
                let points: ([[CollaborationPoint]]) -> [[RPC.DrawingPoint]] = { layer in
                    layer.map { $0.map { .init(x: $0.x, y: $0.y) } }
                }
                data.drawing = .init(width: canvas.width, height: canvas.height, pointing: session.pointersAvailable && session.pointerMode,
                                     pointersAvailable: session.pointersAvailable, label: session.pointerCaption,
                                     local: points(session.localLayer), remote: points(session.remoteLayer),
                                     pointers: session.participantPointers.values.map { .init(x: $0.point.x, y: $0.point.y, label: $0.displayText) },
                                     thumbnail: image)
            }
        }
        if session.canOfferTalkReceive { data.grants.append(.init(grant: .listen, enabled: session.listenConsent)) }
        if session.canOfferTalkSend { data.grants.append(.init(grant: .speak, enabled: session.speakConsent)) }
        if session.canOfferTalkSend || session.canOfferTalkReceive {
            let voice = session.voice
            let status = voice.error ?? (voice.transmitting ? ui.t("正在发送语音", "Transmitting") : voice.receiving ? ui.t("正在接收语音", "Receiving") : nil)
            let devices = session.speakConsent ? voice.devices.map {
                RPC.OptionName(id: ui.rowID($0.uniqueID), name: $0.localizedName)
            } : []
            data.talk = .init(active: session.canSpeak && session.speakConsent, devices: devices, selected: voice.deviceID.map(ui.rowID), status: status)
        }
    }

    func execute(_ operation: RPC.Operation, _ ui: WorkspacePanels, _ models: DeskModels) throws {
        let host = models.host
        let live = state(ui, models)
        guard !live.ended, ui.approval == nil else { throw RPC.Failure.stale }
        let t = ui.t
        if case .changeGrant(let input) = operation {
            guard input.key == live.key, live.grants.contains(where: { $0.grant == input.grant && $0.enabled != input.enabled }) else { throw RPC.Failure.stale }
            switch input.grant {
            case .chat:
                guard let tools = host.inboundTools(id) else { throw RPC.Failure.stale }
                try tools.setChatConsent(input.enabled)
            case .screenshot:
                guard let tools = host.inboundTools(id) else { throw RPC.Failure.stale }
                if input.enabled { local(ui, host, t("允许对方保存截图", "Allow screenshots"), live.name) { tools.setScreenshotAllowed(true) } }
                else { tools.setScreenshotAllowed(false) }
            case .annotation:
                previous = nil
                host.inboundCollaboration(id)?.annotationConsent = input.enabled
            case .listen: host.inboundCollaboration(id)?.listenConsent = input.enabled
            case .speak:
                guard let session = host.inboundCollaboration(id) else { throw RPC.Failure.stale }
                if input.enabled {
                    local(ui, host, t("本次会话允许使用麦克风", "Allow microphone for this session"), live.name) { session.speakConsent = true }
                } else { release(); session.speakConsent = false }
            default: throw RPC.Failure.stale
            }
            return
        }
        guard case .hostSession(let input) = operation, input.key == live.key else { throw RPC.Failure.stale }
        switch input.step {
        case .sendChat where live.chatReady:
            guard let text = input.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let tools = host.inboundTools(id) else { throw RPC.Failure.stale }
            do { try tools.sendChat(text) } catch { throw RPC.Failure.invalid("text", error.localizedDescription) }
        case .matchDisplay where live.canMatch:
            local(ui, host, t("匹配本机显示模式", "Match display"), live.name) { host.matchSessionDisplay(self.id) }
        case .restoreDisplay where live.canRestore:
            local(ui, host, t("恢复原显示模式", "Restore display"), live.name) { host.cancelSessionDisplayMatch(self.id) }
        case .inviteReverse where live.reverse?.phase == .idle:
            local(ui, host, t("邀请对方共享屏幕", "Invite to share screen"), live.name) { host.inboundReverseShare(self.id)?.invite() }
        case .acceptReverse where live.reverse?.phase == .offered:
            local(ui, host, t("审查观看权限", "Review viewing permissions"), live.name) { host.inboundReverseShare(self.id)?.accept() }
        case .stopReverse where live.reverse != nil: host.inboundReverseShare(id)?.stop()
        case .chooseCamera where live.camera?.available == true:
            local(ui, host, t("选择并共享摄像头", "Choose and share a camera"), live.name) { host.chooseInboundCamera(self.id) }
        case .stopCamera where live.camera?.active == true: host.inboundCamera(id)?.stop()
        case .loadPorts where live.serial?.idle == true:
            ports = SessionSerialDevice.localPorts()
            if ports.isEmpty { ui.message = t("没有可用串口。", "No serial ports available.") }
        case .startSerial where live.serial?.idle == true:
            guard let device = ports.first(where: { ui.rowID($0.path) == input.id }) else { throw RPC.Failure.invalid("port", t("请选择串口。", "Select a port.")) }
            local(ui, host, t("批准读取并发送请求", "Approve reading and request forwarding"), live.name + "\n" + device.path) {
                host.approveInboundSerial(self.id, device: device)
            }
        case .stopSerial where live.serial?.idle == false: host.inboundSerialBridge(id)?.stop()
        case .choosePdf where live.print?.available == true:
            local(ui, host, t("选择 PDF 交给对方打印", "Choose PDF to print remotely"), live.name) { host.chooseInboundPDF(self.id) }
        case .startQueue where live.print?.queueAvailable == true:
            local(ui, host, t("开启本次会话的打印队列", "Start print queue for this session"), live.name) { host.inboundPDFPrint(self.id)?.startQueue() }
        case .sendJob where live.print?.job != nil && input.id == live.print?.job:
            guard let printer = host.inboundPDFPrint(id), let document = printer.queuedJob?.pdf else { throw RPC.Failure.stale }
            local(ui, host, t("发送给对方", "Send to peer"), live.name) { if printer.queuedJob?.pdf === document { printer.sendQueuedPDF() } }
        case .stopPrint where live.print?.active == true || live.print?.queued == true: host.inboundPDFPrint(id)?.cancel()
        case .clearDrawing where live.drawing != nil:
            previous = nil
            host.inboundCollaboration(id)?.clear()
        case .setPointer where live.drawing?.pointersAvailable == true:
            previous = nil
            host.inboundCollaboration(id)?.pointerMode = input.enabled == true
        case .setCaption where live.drawing?.pointing == true:
            guard let text = input.text, ParticipantPointer(x: 0, y: 0, caption: text).isValid else {
                throw RPC.Failure.invalid("caption", t("标签无效。", "Invalid label."))
            }
            host.inboundCollaboration(id)?.pointerCaption = text
        case .microphone where live.talk != nil:
            guard let session = host.inboundCollaboration(id), session.speakConsent else { throw RPC.Failure.stale }
            let voice = session.voice
            let device = voice.devices.first { ui.rowID($0.uniqueID) == input.id }
            guard device != nil || input.id == nil else { throw RPC.Failure.stale }
            release()
            voice.deviceID = device?.uniqueID
        case .allowNote where live.canNote: try approveNote(ui, models, live.name)
        default: throw RPC.Failure.stale
        }
    }

    private func approveNote(_ ui: WorkspacePanels, _ models: DeskModels, _ name: String) throws {
        let account = models.services.account, host = models.host
        guard let session = host.inboundSessionNoteID(id), let owner = AccountSessionNotes(account.snapshot) else { throw RPC.Failure.stale }
        local(ui, host, ui.t("允许接收一条留言", "Allow one note"), name) {
            guard host.inboundSessionNoteID(self.id) == session, AccountSessionNotes(account.snapshot) == owner else { return }
            let token = ui.token
            ui.notesTask = Task {
                defer { if !Task.isCancelled { ui.notesTask = nil } }
                do {
                    _ = try await owner.call(account.bridge, action: .allow, session: session)
                    if !Task.isCancelled, token == ui.token { ui.message = ui.t("已允许本次会话结束后接收一条留言。", "One note is allowed after this session.") }
                } catch {
                    if !Task.isCancelled, token == ui.token { ui.problem = error.localizedDescription }
                }
            }
        }
    }
}
