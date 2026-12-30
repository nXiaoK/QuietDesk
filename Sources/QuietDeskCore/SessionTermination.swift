import Foundation
import Network

/// A host advertises this optional extension in Hello; only a subscribed viewer receives an ending notice.
public struct SessionTermination: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case subscribe, ended }
    public enum ScreenWallFailure: String, Sendable {
        case approvalUnavailable, approvalNotGranted, approvalExpired, captureUnavailable, frameTooLarge
    }
    public let operation: Operation
    private let desktop: String?
    private let wallFailure: String?
    public var screenWallFailure: ScreenWallFailure? { wallFailure.flatMap(ScreenWallFailure.init(rawValue:)) }
    public var endReason: String {
        switch desktop {
        case "locked": "等待现场用户解锁被控端后重新连接"
        case "protected": "等待现场用户完成系统批准或返回普通 Windows 桌面后重新连接"
        case "signedOut": "被控端用户正在注销，等待登录后重新授权"
        case "sessionChanged": "被控端已切换登录会话，请返回原会话后重新连接"
        case "systemEnding": "Windows 正在结束系统会话，等待系统恢复后重新连接"
        case "suspended": "Windows 正在休眠，等待唤醒后重新连接"
        case "resumed": "Windows 已从休眠恢复，请重新连接并验证授权"
        case "unavailable": "无法确认被控端桌面状态，等待现场用户检查后重新连接"
        default: Self.hostEndedReason
        }
    }
    public let supportsUpdateRestart: Bool?
    public static let hostEndedReason = "被控端已结束本次连接"

    public init(_ operation: Operation, supportsUpdateRestart: Bool? = nil, screenWallFailure: ScreenWallFailure? = nil) {
        self.operation = operation
        self.desktop = nil
        self.wallFailure = screenWallFailure?.rawValue
        self.supportsUpdateRestart = supportsUpdateRestart
    }

    public func message() throws -> Message { try Wire.json(.sessionTermination, self) }

    public static func read(_ payload: Data) throws -> Self {
        try Wire.readJSON(Self.self, payload)
    }
}

public struct HostUpdateRestartNotice: Codable, Equatable, Sendable {
    public static let maximumWaitSeconds: TimeInterval = 180
    public static let fastReconnectInterval: TimeInterval = 2
    private static let maximumVersionBytes = 128
    public let targetVersion: String

    public init(targetVersion: String) { self.targetVersion = targetVersion }

    public func validate() throws {
        guard targetVersion.utf8.count <= Self.maximumVersionBytes else {
            throw UpdateManifestError.invalidField("version")
        }
        _ = try UpdateVersion(targetVersion)
    }

    public static func reconnectDelay(startedAt: TimeInterval, now: TimeInterval) -> TimeInterval? {
        let elapsed = now - startedAt
        guard elapsed.isFinite, elapsed < maximumWaitSeconds else { return nil }
        return min(maximumWaitSeconds - elapsed, elapsed < 60 ? fastReconnectInterval : 5)
    }

    /// Account route and handshake setup errors that remain transient while the host updates and relaunches.
    /// Authentication, authorization, quota and proxy configuration failures stay terminal.
    public static func shouldRetryAccountSetupError(_ error: any Error) -> Bool {
        if let exchange = error as? AccountExchangeFailure {
            if let kernel = exchange.underlyingError as? AccountKernelError {
                return shouldRetryAccountKernelError(kernel)
            }
            if let proxy = exchange.underlyingError as? OutboundProxy.Failure { return proxy.retryable }
            if let service = exchange.underlyingError as? RelayServiceError { return service.retryable }
            if let transport = exchange.underlyingError as? RelayTransportError { return transport.retryable }
            return true
        }
        if let kernel = error as? AccountKernelError {
            return shouldRetryAccountKernelError(kernel)
        }
        if let proxy = error as? OutboundProxy.Failure { return proxy.retryable }
        if let service = error as? RelayServiceError { return service.retryable }
        if let transport = error as? RelayTransportError { return transport.retryable }
        if error is NWError { return true }
        return false
    }

    private static func shouldRetryAccountKernelError(_ error: AccountKernelError) -> Bool {
        switch error.code {
        case "no_route", "network", "unsupported", "offline", "timeout", "unavailable":
            return true
        default:
            return false
        }
    }

    public func message() throws -> Message {
        try validate()
        return try Wire.json(.hostUpdateRestart, self)
    }

    public static func read(_ payload: Data) throws -> Self {
        let notice = try Wire.readJSON(Self.self, payload)
        try notice.validate()
        return notice
    }
}

extension Peer {
    /// Resources are revoked by the caller first. Delivery is best effort and cannot keep the old peer alive
    /// indefinitely behind a stalled video/send queue; neither completion path refers to the next session.
    public func closeAfterSessionTermination(notify: Bool, timeout: TimeInterval = 0.5,
                                             screenWallFailure: SessionTermination.ScreenWallFailure? = nil) {
        guard notify, let message = try? SessionTermination(.ended, screenWallFailure: screenWallFailure).message() else {
            close(SessionTermination.hostEndedReason)
            return
        }
        send(message) { [self] _ in close(SessionTermination.hostEndedReason) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, min(timeout, 2))) { [self] in
            close(SessionTermination.hostEndedReason)
        }
    }

    /// Only a subscribed viewer receives the restart notice. The callback runs once after local closure.
    public func closeAfterHostUpdateRestart(version: String?, notify: Bool, timeout: TimeInterval = 0.4,
                                            completion: (() -> Void)? = nil) {
        let reason = "被控端正在安装更新并重新启动"
        guard notify, let version, let message = try? HostUpdateRestartNotice(targetVersion: version).message() else {
            close(reason, retryable: true, completion: completion)
            return
        }
        // The send completion and bounded fallback both run on the serial peer queue.
        var closing = false
        let closeOnce = { [self] in
            guard !closing else { return }
            closing = true
            close(reason, retryable: true, completion: completion)
        }
        send(message) { _ in closeOnce() }
        queue.asyncAfter(deadline: .now() + max(0, min(timeout, 1))) { closeOnce() }
    }
}
