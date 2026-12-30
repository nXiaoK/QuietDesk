import Foundation
import QuietDeskCore

/// A guest credential belongs to one assistance invitation. No account tokens cross into ReplayKit.
struct BroadcastInvitation: Codable {
    let id: UUID
    let origin: URL
    let token: String
    let invite: String
    let startBefore: Date
}

enum BroadcastPhase: String, Codable {
    case connecting, waitingForFrames, sharing, paused, unavailable, ended, revoked

    var title: String {
        switch self {
        case .connecting: "正在连接已获同意的技术员"
        case .waitingForFrames: "连接成功，正在等待系统画面"
        case .sharing: "正在共享屏幕 · 仅观看"
        case .paused: "广播已暂停"
        case .unavailable: "暂无新画面。锁屏、系统中断或受保护内容均可能影响显示。"
        case .ended: "广播已结束"
        case .revoked: "广播或临时授权已失效"
        }
    }
}

struct BroadcastStatus: Codable {
    let phase: BroadcastPhase
    let updated: Date
}

struct BroadcastMailbox {
    private let folder: URL

    init?() {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "QuietDeskBroadcastGroup") as? String,
              group.hasPrefix("group."),
              let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        self.folder = folder
    }

    init(folder: URL) { self.folder = folder }

    var invitation: BroadcastInvitation? { read("invitation.json") }

    func status(for id: UUID) -> BroadcastStatus? { read(statusFile(id)) }

    func arm(_ invitation: BroadcastInvitation) throws {
        if let previous = self.invitation { disarm(previous.id) }
        try write(invitation, "invitation.json")
    }

    func consume() throws -> BroadcastInvitation {
        guard let invitation, invitation.startBefore > .now,
              OfficialAccount.isOrigin(invitation.origin.absoluteString) else {
            throw DeskError.invalid("请先在 QuietDesk 中同意本次屏幕共享")
        }
        let status = BroadcastStatus(phase: .connecting, updated: .now)
        do {
            try write(status, statusFile(invitation.id), options: [.withoutOverwriting, .completeFileProtection])
        } catch {
            throw DeskError.invalid("无法启动此广播。请在 QuietDesk 中发起新邀请。")
        }
        return invitation
    }

    func publish(_ phase: BroadcastPhase, for id: UUID) throws {
        try write(BroadcastStatus(phase: phase, updated: .now), statusFile(id))
    }

    func disarm(_ id: UUID) {
        if invitation?.id == id {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("invitation.json"))
        }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(statusFile(id)))
    }

    private func statusFile(_ id: UUID) -> String { "broadcast-\(id.uuidString).json" }

    private func read<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, _ name: String,
                                     options: Data.WritingOptions = [.atomic, .completeFileProtection]) throws {
        try JSONEncoder().encode(value).write(to: folder.appendingPathComponent(name), options: options)
    }
}

@MainActor
final class BroadcastGuestService: NSObject, URLSessionTaskDelegate {
    private struct Request: Encodable {
        let action: String
        let invite: String?
        let code: String?
        let decision: String?
        let guestToken: String
    }

    private struct Failure: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }

    private let origin: URL
    private let token: String
    private lazy var client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(origin: URL, token: String) {
        self.origin = origin
        self.token = token
    }

    static func origin(_ value: String) -> URL? {
        guard OfficialAccount.isOrigin(value) else { return nil }
        return URL(string: OfficialAccount.origin)
    }

    func request(_ action: String, invite: String? = nil, code: String? = nil,
                 decision: String? = nil) async throws -> TemporaryAssistance.Status {
        guard let origin = Self.origin(origin.absoluteString) else {
            throw DeskError.invalid("请在官方账号服务中重新发起共享。")
        }
        var request = URLRequest(url: origin.appending(path: "api/v1/assist/guest"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Request(action: action, invite: invite, code: code,
                                                           decision: decision, guestToken: token))
        let (body, response) = try await client.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: body)
            throw DeskError.invalid(failure?.error.message ?? "无法完成临时协助请求")
        }
        return try JSONDecoder().decode(TemporaryAssistance.Status.self, from: body)
    }

    func invalidate() { client.invalidateAndCancel() }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
