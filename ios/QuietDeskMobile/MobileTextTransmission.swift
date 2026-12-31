import Foundation
import QuietDeskCore

@MainActor
final class MobileTextTransmission {
    private enum Step {
        case text(TypeTextRequest)
        case editingKey(UInt16)
    }

    private struct Pending {
        let id: UUID
        let expectedCount: Int
        let secure: Bool
    }

    private static let maximumQueuedSteps = 128
    private var queue: [Step] = []
    private var pending: Pending?
    private var deadline: Task<Void, Never>?
    private weak var peer: Peer?
    weak var mediaSession: MediaSession?
    private let report: (String) -> Void
    private let tapKey: (UInt16) -> Void

    init(report: @escaping (String) -> Void, tapKey: @escaping (UInt16) -> Void) {
        self.report = report
        self.tapKey = tapKey
    }

    var busy: Bool { pending != nil }

    func enqueue(_ text: String, submitReturn: Bool, peer: Peer, hostPlatform: String?, applicationEpoch: UUID? = nil) throws {
        func step(_ part: String, submit: Bool = false) throws -> Step {
            var request = try TypeTextRequest(text: part, submitReturn: submit)
            request.applicationEpoch = applicationEpoch
            return .text(request)
        }
        guard pending?.secure != true else { throw DeskError.invalid("请等待上一次安全键入完成") }
        guard text.utf8.count <= 32_768 else { throw DeskError.invalid("文字太长，未发送，请分段输入") }
        let normalized = TypeTextRequest.normalizeLineEndings(text)
        var steps: [Step] = []
        var chunk = ""
        var scalarCount = 0
        for character in normalized {
            let value = String(character)
            let scalars = value.unicodeScalars.count
            guard scalars <= TypeTextRequest.maximumCharacterCount, value.utf8.count <= TypeTextRequest.maximumUTF8Bytes else {
                throw DeskError.invalid("单个字符超过远端键入限制，未发送")
            }
            if scalarCount + scalars > TypeTextRequest.maximumCharacterCount ||
                chunk.utf8.count + value.utf8.count > TypeTextRequest.maximumUTF8Bytes {
                steps.append(try step(chunk))
                chunk = ""
                scalarCount = 0
            }
            chunk.append(character)
            scalarCount += scalars
        }
        steps.append(try step(chunk, submit: submitReturn))
        guard steps.count + queue.count <= Self.maximumQueuedSteps else {
            throw DeskError.invalid("待输入的文字过多，本次未发送")
        }
        queue.append(contentsOf: steps)
        sendNext(peer: peer, hostPlatform: hostPlatform)
    }

    func enqueueEditingKey(_ code: UInt16) {
        guard busy else { tapKey(code); return }
        guard pending?.secure != true, queue.count < Self.maximumQueuedSteps else {
            report("正在键入，编辑按键未发送")
            return
        }
        queue.append(.editingKey(code))
    }

    func sendSecure(_ request: TypeTextRequest, peer: Peer, hostPlatform: String?) throws {
        guard !busy else { throw DeskError.invalid("正在执行上一次模拟键入，请稍候") }
        try send(request, secure: true, peer: peer, hostPlatform: hostPlatform)
    }

    private func sendNext(peer: Peer, hostPlatform: String?) {
        while !busy && !queue.isEmpty {
            switch queue.removeFirst() {
            case .editingKey(let code): tapKey(code)
            case .text(let request):
                do { try send(request, secure: false, peer: peer, hostPlatform: hostPlatform) }
                catch {
                    queue.removeAll()
                    report("文字未能发送，请检查远端输入框")
                }
            }
        }
    }

    private func send(_ request: TypeTextRequest, secure: Bool, peer: Peer, hostPlatform: String?) throws {
        let message = try Wire.json(.typeTextRequest, request)
        let countsScalars = hostPlatform == "windows" || hostPlatform == "android" || hostPlatform == "linux"
        let count = countsScalars ? request.text.unicodeScalars.count : request.text.count
        let id = request.id
        self.peer = peer
        pending = Pending(id: id, expectedCount: count, secure: secure)
        if mediaSession?.sendAfterReliableInput(message, to: peer) != true { peer.send(message) }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(10, Double(count) * 0.05 + 8))) } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.cancel(reason: "键入回执超时，未自动重发，请检查远端输入框")
        }
    }

    func receive(_ result: TypeTextResult, peer: Peer, hostPlatform: String?) -> Bool {
        guard self.peer === peer, let pending, pending.id == result.id else { return false }
        clearPending()
        if result.error != nil || result.cancelled || result.typedCount != pending.expectedCount {
            queue.removeAll()
            if pending.secure {
                report("安全键入未完成，请检查远端输入框")
            } else if result.typedCount <= pending.expectedCount {
                report("键入未完成（本段已输入 \(result.typedCount)/\(pending.expectedCount)），已停止后续输入，请核对远端内容")
            } else {
                report("键入回执计数异常，已停止后续输入，请核对远端内容")
            }
        } else {
            sendNext(peer: peer, hostPlatform: hostPlatform)
        }
        return true
    }

    func cancel(reason: String = "键入已中断，未自动重发，请检查远端输入框") {
        queue.removeAll()
        guard let pending else { return }
        if let peer, let message = try? Wire.json(.typeTextRequest, TypeTextRequest.cancel(id: pending.id)),
           mediaSession?.sendAfterReliableInput(message, to: peer) != true { peer.send(message) }
        clearPending()
        report(reason)
    }

    private func clearPending() {
        deadline?.cancel()
        deadline = nil
        pending = nil
        peer = nil
    }
}
