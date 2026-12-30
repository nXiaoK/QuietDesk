import Combine
import Foundation
#if os(iOS)
import UIKit
#endif

@MainActor
public final class ViewerSessionTools: ObservableObject {
    public struct ChatLine: Identifiable {
        public let id = UUID()
        public let text: String
        public let incoming: Bool

        public init(text: String, incoming: Bool) {
            self.text = text
            self.incoming = incoming
        }
    }

    public enum RecordingState: Equatable {
        case idle, awaitingConsent, awaitingFrame, recording(VideoCodec), finalizing, stopped(String)

        public var label: String? {
            switch self {
            case .idle: nil
            case .awaitingConsent: "等待远端同意录制"
            case .awaitingFrame: "已获同意，等待视频关键帧"
            case .recording(let codec): "正在录制 \(codec.displayName) 画面"
            case .finalizing: "正在保存录制"
            case .stopped(let reason): reason
            }
        }

        public var canStop: Bool {
            switch self {
            case .awaitingConsent, .awaitingFrame, .recording: true
            default: false
            }
        }
    }

    @Published public private(set) var recordingState: RecordingState = .idle
    @Published public private(set) var recordingURLs: [URL] = []
    @Published public private(set) var snapshot: SessionPermissionSnapshot?
    @Published public private(set) var localChatConsent = false
    @Published public private(set) var peerChatConsent = false
    @Published public private(set) var transcript: [ChatLine] = []
    @Published public private(set) var summary: SessionSummaryOutcome?
    @Published public private(set) var summaryPending = false

    private var mirror = SessionPermissionMirror()
    private var chat: SessionChat?
    private var summaryQuery: SessionSystemSummaryQuery?
    private var summaryTimeout: Task<Void, Never>?
    private var send: ((Message) -> Void)?
    private var recordingConsent: RecordingConsent?
    private var recordingDirectory: URL
    private var recordingTimeout: Task<Void, Never>?
    private var approvedAt: TimeInterval?
    private var movie: SessionMovie?
    private var movieStream: MediaStreamID?
    private var finalizingMovie = false
    private var nextSegmentKeyframe: (packet: VideoPacket, stream: MediaStreamID?, frameID: UInt64?, time: TimeInterval)?
    private var completionNote: String?
#if os(iOS)
    private var recordingBackgroundTask = UIBackgroundTaskIdentifier.invalid
#endif

    public init(recordingDirectory: URL = URL.documentsDirectory.appendingPathComponent("QuietDeskRecordings", isDirectory: true)) {
        self.recordingDirectory = recordingDirectory
    }

    public var hasChat: Bool { chat != nil }
    public var hasSummary: Bool { summaryQuery != nil }
    public var hasRecording: Bool { recordingConsent != nil }
    public var mayRequestRecording: Bool {
        hasRecording && allows([.view, .recording]) && !recordingState.canStop && !finalizingMovie
    }

    public func allows(_ permission: SessionPermission) -> Bool {
        snapshot?.permissions.contains(permission) == true
    }

    public func register(in extensions: AppleSessionExtensions, send: @escaping (Message) -> Void,
                  permissionsChanged: @escaping (SessionPermission) -> Void) {
        self.send = send
        extensions.register(.sessionPermissions, requiring: .sessionPermissions, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in self?.reset() }) { [weak self, weak extensions] message in
            guard let self, let capabilities = extensions?.capabilities else { return }
            let removed = try self.mirror.receive(message, using: capabilities)
            guard let snapshot = self.mirror.snapshot else { return }
            if self.snapshot == nil {
                self.chat = SessionChat(sessionID: snapshot.sessionID, capabilities: capabilities)
                self.summaryQuery = SessionSystemSummaryQuery(sessionID: snapshot.sessionID, capabilities: capabilities)
                self.recordingConsent = RecordingConsent(sessionID: snapshot.sessionID, role: .viewer,
                                                         capabilities: capabilities)
            }
            self.snapshot = snapshot
            if removed.contains(.chat) { self.withdrawChat() }
            if removed.contains(.systemSummary) { self.clearSummary() }
            if !removed.intersection([.view, .recording]).isEmpty, self.recordingState.canStop {
                self.stopRecording(reason: "远端已撤回录制权限")
            }
            permissionsChanged(removed)
        }
        extensions.register(.sessionChat, requiring: .textChat, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }) { [weak self] message in
            guard let self, let event = try self.chat?.receive(message) else { return }
            switch event {
            case .peerConsent(let allows):
                self.peerChatConsent = allows
            case .text(let text):
                if self.allows(.chat) { self.addChatLine(text, incoming: true) }
            }
        }
        extensions.register(.sessionSystemSummaryResult, requiring: .systemSummary, consent: { [weak self] in
            .init(hostAllows: self?.allows(.systemSummary) == true, viewerAllows: true)
        }) { [weak self] message in
            guard let self, let outcome = try self.summaryQuery?.receive(message) else { return }
            self.summaryTimeout?.cancel()
            self.summaryTimeout = nil
            self.summaryPending = false
            self.summary = outcome
        }
        for kind in [MessageKind.recordingDecision, .recordingStop] {
            extensions.register(kind, requiring: .recordingConsent, consent: { [weak self] in
                .init(hostAllows: self?.allows([.view, .recording]) == true, viewerAllows: true)
            }) { [weak self] message in
                try self?.receiveRecording(message)
            }
        }
    }

    public func setChatConsent(_ allows: Bool) throws {
        guard self.allows(.chat), let packet = try chat?.setConsent(allows) else { return }
        localChatConsent = allows
        send?(packet)
    }

    public func sendChat(_ text: String) throws {
        guard allows(.chat), let packet = try chat?.send(text) else {
            throw DeskError.invalid("请确认双方已同意聊天，稍后重试")
        }
        send?(packet)
        addChatLine(text, incoming: false)
    }

    public func requestSummary() throws {
        guard allows(.systemSummary), let packet = try summaryQuery?.request() else { return }
        summary = nil
        summaryPending = true
        send?(packet)
        summaryTimeout?.cancel()
        summaryTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.summaryQuery?.expire() == true else { return }
            self.summaryTimeout = nil
            self.summaryPending = false
            self.summary = .failed(.unavailable)
        }
    }

    public func requestRecording(directory: URL? = nil) throws {
        guard mayRequestRecording, let packet = try recordingConsent?.request() else { return }
        if let directory { recordingDirectory = directory }
        completionNote = nil
        recordingState = .awaitingConsent
        send?(packet)
        recordingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, let stop = try? self.recordingConsent?.expire() else { return }
            self.send?(stop)
            self.stopRecording(reason: "等待远端同意超时", notifyHost: false)
        }
    }

    public func stopRecording(reason: String = "录制已停止", notifyHost: Bool = true) {
        guard recordingState.canStop else { return }
        if let stop = try? recordingConsent?.stop(), notifyHost { send?(stop) }
        recordingTimeout?.cancel()
        recordingTimeout = nil
        approvedAt = nil
        nextSegmentKeyframe = nil
        completionNote = reason
        if movie != nil { finalizeMovie() }
        recordingState = finalizingMovie ? .finalizing : .stopped(reason)
    }

    public func record(_ packet: VideoPacket, stream: MediaStreamID? = nil, frameID: UInt64? = nil,
                receivedAt time: TimeInterval) {
        guard let approvedAt, time >= approvedAt, let ticket = recordingConsent?.ticket else { return }
        let keyframe = packet.hasParameterSets ? (packet, stream, frameID, time) : nil
        if finalizingMovie {
            if let keyframe, time > (nextSegmentKeyframe?.time ?? -.infinity) {
                nextSegmentKeyframe = keyframe
            }
            return
        }
        do {
            _ = try recordingConsent?.writeSample(ticket) {
                if let movie, stream != movieStream || (packet.hasParameterSets && time - movie.startedAt >= 60) {
                    nextSegmentKeyframe = keyframe
                    finalizeMovie()
                    return
                }
                if movie == nil {
                    guard packet.hasParameterSets else { return }
                    movie = try SessionMovie(directory: recordingDirectory, packet: packet, at: time)
                    movieStream = stream
                }
                guard let movie else { return }
                switch try movie.append(packet, frameID: frameID, at: time) {
                case .written:
                    if recordingState != .recording(packet.codec) { recordingState = .recording(packet.codec) }
                    recordingTimeout?.cancel()
                    recordingTimeout = nil
                case .skipped:
                    break
                case .newFormat:
                    nextSegmentKeyframe = keyframe
                    finalizeMovie()
                }
            }
        } catch {
            stopRecording(reason: "录制写入失败（\(error.localizedDescription)）")
        }
    }

    private func receiveRecording(_ message: Message) throws {
        guard let event = try recordingConsent?.receive(message) else { return }
        switch event {
        case .decided(true):
            recordingTimeout?.cancel()
            approvedAt = SessionClock.uptime
            awaitKeyframe()
        case .decided(false):
            stopRecording(reason: "远端拒绝录制", notifyHost: false)
        case .stopped:
            stopRecording(reason: "远端已停止录制", notifyHost: false)
        case .requested:
            break
        }
    }

    private func awaitKeyframe() {
        recordingState = .awaitingFrame
        recordingTimeout?.cancel()
        recordingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.stopRecording(reason: "等待视频关键帧超时")
        }
    }

    private func finalizeMovie() {
        guard let movie else { return }
        self.movie = nil
        movieStream = nil
        finalizingMovie = true
        #if os(iOS)
        recordingBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "QuietDeskRecording") { [weak self] in
            self?.endRecordingBackgroundTask()
        }
        #endif
        Task {
            var failure: String?
            do {
                if let saved = try await movie.finish() { recordingURLs.append(saved) }
            } catch {
                failure = "录制保存失败（\(error.localizedDescription)）"
            }
            #if os(iOS)
            endRecordingBackgroundTask()
            #endif
            finalizingMovie = false
            if let failure {
                if approvedAt != nil { stopRecording(reason: failure) }
                recordingState = .stopped(failure)
            } else if approvedAt != nil {
                awaitKeyframe()
                if let next = nextSegmentKeyframe {
                    nextSegmentKeyframe = nil
                    record(next.packet, stream: next.stream, frameID: next.frameID, receivedAt: next.time)
                }
            } else {
                recordingState = .stopped(completionNote ?? "录制已停止")
            }
        }
    }

    #if os(iOS)
    private func endRecordingBackgroundTask() {
        guard recordingBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recordingBackgroundTask)
        recordingBackgroundTask = .invalid
    }
    #endif

    private func addChatLine(_ text: String, incoming: Bool) {
        transcript.append(ChatLine(text: text, incoming: incoming))
        if transcript.count > 100 { transcript.removeFirst() }
    }

    private func withdrawChat() {
        if localChatConsent, let withdrawal = try? chat?.setConsent(false) { send?(withdrawal) }
        chat?.resetConsent()
        localChatConsent = false
        peerChatConsent = false
        transcript.removeAll()
    }

    private func clearSummary() {
        summaryTimeout?.cancel()
        summaryTimeout = nil
        summaryQuery?.cancel()
        summary = nil
        summaryPending = false
    }

    private func reset() {
        stopRecording(reason: "会话已结束，录制已停止", notifyHost: false)
        recordingConsent = nil
        send = nil
        withdrawChat()
        chat = nil
        clearSummary()
        summaryQuery = nil
        mirror = SessionPermissionMirror()
        snapshot = nil
    }
}
