import AppKit
import QuietDeskCore

/// A single explicit paste. Never watches the pasteboard or answers clipboard pulls.
/// The receiving Mac holds the materialized payload until the viewer confirms the
/// original canvas still owns the keyboard. Nothing replays automatically.
@MainActor
final class MacDirectPaste {
    struct Destination {
        let isCurrent: @MainActor () -> Bool
        var write: (@MainActor (ClipboardPayload) -> Bool)?
        let paste: @MainActor () -> Bool
    }

    struct Token: Equatable {
        let serial: UInt64
        let epoch: UUID?
        let files: Bool
    }

    enum Action {
        case abort, ready, commit, transfer(Message)

        func encode(_ token: Token) -> Message {
            var data = Data()
            data.put(token.serial)
            data.append((token.files ? 1 : 0) | (token.epoch == nil ? 0 : 2))
            if let epoch = token.epoch { withUnsafeBytes(of: epoch.uuid) { data.append(contentsOf: $0) } }
            switch self {
            case .abort: data.append(0)
            case .ready: data.append(1)
            case .commit: data.append(2)
            case .transfer(let message):
                data.append(message.kind.rawValue)
                data.append(message.payload)
            }
            return Message(.directPaste, data)
        }

        static func decode(_ data: Data, host: Bool) throws -> (Token, Action) {
            let invalid = DeskError.invalid("粘贴请求无效")
            guard data.count <= 266_240 else { throw invalid }
            var reader = ByteReader(data)
            let serial: UInt64 = try reader.take()
            let flags: UInt8 = try reader.take()
            guard serial > 0, flags <= 3 else { throw invalid }
            let epoch = flags & 2 == 0 ? nil : try reader.bytes(16).withUnsafeBytes {
                UUID(uuid: $0.loadUnaligned(as: uuid_t.self))
            }
            let token = Token(serial: serial, epoch: epoch, files: flags & 1 != 0)
            let code: UInt8 = try reader.take()
            if reader.remaining == 0 {
                switch code {
                case 0: return (token, .abort)
                case 1 where !host: return (token, .ready)
                case 2 where host: return (token, .commit)
                default: throw invalid
                }
            }
            guard let kind = MessageKind(rawValue: code) else { throw invalid }
            switch kind {
            case .clipboardBegin, .clipboardEntry, .clipboardChunk, .clipboardEnd:
                guard host else { throw invalid }
            case .clipboardReceipt:
                guard !host else { throw invalid }
            case .clipboardCancel: break
            default: throw invalid
            }
            return (token, .transfer(Message(kind, try reader.bytes(reader.remaining))))
        }
    }

    enum Focus: Equatable {
        case window(CGWindowID)
        case finderDesktop
    }

    static func focusedWindow(owner: NSRunningApplication, application: MacApplicationInput?) -> Focus? {
        guard !owner.isTerminated, owner.isActive else { return nil }
        return focus(pid: owner.processIdentifier, finder: owner.bundleIdentifier == "com.apple.finder",
                     application: application, windows: MacApplicationWindow.visible)
    }

    static func focus(pid: pid_t, finder: Bool, application: MacApplicationInput?,
                      windows: () -> [MacApplicationWindow]) -> Focus? {
        if let application {
            guard pid == application.layout.pid else { return nil }
            var key = RemoteInput(kind: .keyDown)
            key.applicationEpoch = application.epoch
            guard let window = application.destination(for: key) else { return nil }
            return .window(window.id)
        }
        if let window = windows().first(where: {
            $0.pid == pid && $0.layer == 0 && MacApplicationWindow.documentSize($0.bounds)
        }) { return .window(window.id) }

        // The desktop is excluded from the document list. Only the active Finder
        // in a full session can accept a file paste without a visible document.
        return finder ? .finderDesktop : nil
    }

    static func postPaste(to pid: pid_t, post: (CGEvent, pid_t) -> Void = { $0.postToPid($1) }) -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = []
        post(down, pid)
        post(up, pid)
        return true
    }

    private let host: Bool
    private let storage: URL
    private let board: @MainActor () -> ClipboardPasteboard
    private weak var session: AppleSessionExtensions?
    private var send: ((Message) -> Void)?
    private var destination: ((Token) -> Destination?)?
    private var lastSerial: UInt64 = 0
    private var current: Token?
    private var transfer: ClipboardTransfer?
    private var monitor: Task<Void, Never>?
    private var lastProgress: TimeInterval = 0
    private var valid: (() -> Bool)?
    private var apply: (() -> Bool)?
    private var committed = false
    private var remoteCopyChange: Int?
    var notice: ((String) -> Void)?
    var busy: Bool { current != nil }
    var supported: Bool {
        session?.capabilities?.negotiated.isSuperset(of: [.directPaste, .sessionPermissions]) == true
    }

    init(host: Bool, storage: URL? = nil, board: @escaping @MainActor () -> ClipboardPasteboard = { SystemClipboardPasteboard() }) {
        self.host = host
        self.storage = storage ?? ClipboardSync.storageURL
        self.board = board
    }

    func register(in session: AppleSessionExtensions, destination: ((Token) -> Destination?)? = nil,
                  send: @escaping (Message) -> Void) {
        self.session = session
        self.destination = destination
        self.send = send
        session.register(.directPaste, requiring: .directPaste, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in
            self?.send = nil
            self?.finish()
        }) { [weak self] message in
            try self?.receive(message.payload)
        }
    }

    func copiedRemotely() {
        if supported && !host { remoteCopyChange = board().changeCount }
    }

    /// False leaves ordinary remote copy/paste, desktop text/image sync and old peers untouched.
    func paste(epoch: UUID?, allowed: @escaping (Bool) -> Bool) -> Bool {
        guard !host, supported else { return false }
        if busy { notice?("正在处理上一次粘贴"); return true }
        let source = board()
        let change = source.changeCount
        guard remoteCopyChange != change, !source.hasContentMarker, !source.isRelayedFromOtherDevice,
              let kind = source.inspectCurrentKind(), epoch != nil || kind == .files else { return false }
        guard !source.isSensitive else { notice?("剪贴板内容已标记为敏感，未发送"); return true }
        let files = kind == .files
        guard allowed(files) else { notice?("请检查两端的剪贴板开关和当前传输权限"); return true }
        let payload: ClipboardPayload
        switch kind {
        case .files:
            let urls = ClipboardSync.normalizeDroppedFileURLs(source.fileURLs ?? [])
            guard !urls.isEmpty else { notice?("未能读取复制的文件"); return true }
            payload = .files(urls)
        case .text:
            guard let text = source.text, !text.isEmpty else { notice?("未能读取复制的文字"); return true }
            payload = .text(Data(text.utf8))
        case .png:
            var bytes = source.pngData
            if bytes == nil, let tiff = source.tiffData, UInt64(tiff.count) <= ClipboardAutomaticLimits.imageBytes {
                bytes = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            }
            guard let bytes else { notice?("未能读取复制的图片"); return true }
            payload = .png(bytes)
        }
        guard source.changeCount == change, allowed(files) else { notice?("复制内容或目标已变化，未粘贴"); return true }
        lastSerial += 1
        let token = Token(serial: lastSerial, epoch: epoch, files: files)
        let pipe = start(token) { source.changeCount == change && allowed(files) }
        if files { notice?("正在传输文件，完成后粘贴到当前窗口…") }
        pipe.send(payload, completion: { [weak self] success in
            DispatchQueue.main.async {
                guard let self, self.current == token else { return }
                if !success { self.send?(Action.abort.encode(token)) }
                self.finish()
                if !success { self.notice?("粘贴未完成，请检查文件、权限和目标窗口") }
                else if files { self.notice?("文件已传输，已向目标窗口发送粘贴") }
            }
        })
        return true
    }

    private func start(_ token: Token, valid: @escaping () -> Bool) -> ClipboardTransfer {
        let policy = ClipboardTransferPolicy(sendFiles: !host && token.files, receiveFiles: host && token.files,
            sendClipboard: !host && !token.files, receiveClipboard: host && !token.files)
        let pipe = ClipboardTransfer(storage: storage, allowsChunkWindow: true, policy: policy)
        current = token
        self.valid = valid
        transfer = pipe
        lastProgress = SessionClock.now
        pipe.onSend = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.current == token else { return }
                self.send?(Action.transfer(message).encode(token))
                if message.kind == .clipboardCancel {
                    self.finish()
                    if !self.host { self.notice?("粘贴未完成，请重新复制后再试") }
                } else if self.host && self.committed && message.kind == .clipboardReceipt {
                    self.finish()
                }
            }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, self.current == token else { return }
                if SessionClock.now - self.lastProgress > 90 || (!self.committed && !valid()) {
                    self.cancel()
                    return
                }
            }
        }
        return pipe
    }

    private func receive(_ data: Data) throws {
        let (token, action) = try Action.decode(data, host: host)
        if case .transfer(let message) = action, message.kind == .clipboardBegin {
            guard token.serial > lastSerial else { return }
            lastSerial = token.serial
            guard current == nil, supported, let target = destination?(token), target.isCurrent() else {
                send?(Action.abort.encode(token))
                return
            }
            let receiver = board()
            let change = receiver.changeCount
            let pipe = start(token) { receiver.changeCount == change && target.isCurrent() }
            pipe.onApplyWithPermit = { [weak self] payload, permit, completion in
                if case .png(let bytes) = payload {
                    guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                          NSBitmapImageRep(data: bytes) != nil else { completion(false); return }
                }
                DispatchQueue.main.async {
                    guard let self, self.current == token, self.valid?() == true else {
                        completion(false)
                        return
                    }
                    self.apply = {
                        let ok = permit.performIfValid {
                            guard receiver.changeCount == change, target.isCurrent() else { return false }
                            let written = target.write?(payload) ?? receiver.write(payload, marker: UUID().uuidString)
                            return written && target.isCurrent() && target.paste()
                        }
                        completion(ok)
                        return ok
                    }
                    self.send?(Action.ready.encode(token))
                }
            }
        }
        guard current == token else { return }
        lastProgress = SessionClock.now
        switch action {
        case .abort:
            finish()
            if !host { notice?("目标窗口、剪贴板或权限已变化，未粘贴") }
        case .ready:
            guard !committed else { return }
            guard valid?() == true else { cancel(); return }
            committed = true
            send?(Action.commit.encode(token))
        case .commit:
            guard !committed, let apply, valid?() == true else { cancel(); return }
            committed = true
            self.apply = nil
            if !apply() { cancel() }
        case .transfer(let message):
            transfer?.receive(message)
            if host && message.kind == .clipboardCancel { finish() }
        }
    }

    func cancel() {
        guard let current else { return }
        send?(Action.abort.encode(current))
        finish()
        if !host { notice?("粘贴已取消，请确认焦点和复制内容未变化") }
    }

    private func finish() {
        monitor?.cancel()
        monitor = nil
        current = nil
        valid = nil
        apply = nil
        committed = false
        transfer?.stop()
        transfer = nil
    }
}
