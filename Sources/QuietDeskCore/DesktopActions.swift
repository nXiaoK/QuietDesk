import Foundation

public enum RemoteDesktopAction: String, Codable, CaseIterable, Sendable {
    case previousSpace, nextSpace, missionControl, showDesktop, lockScreen, restartSystem, shutDownSystem

    public var isPowerAction: Bool {
        switch self {
        case .lockScreen, .restartSystem, .shutDownSystem: true
        default: false
        }
    }

    public var requiredSessionPermissions: SessionPermission {
        isPowerAction ? [.input, .power] : .input
    }
}

public struct DesktopActionRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let action: RemoteDesktopAction

    public init(id: UUID = UUID(), action: RemoteDesktopAction) {
        self.id = id; self.action = action
    }
}

public enum DesktopPowerOutcome: String, Sendable {
    case submitted, denied, failed, unconfirmed

    fileprivate var fallbackError: String? {
        switch self {
        case .submitted: nil
        case .denied: "被控端拒绝电源操作"
        case .failed: "电源操作提交失败"
        case .unconfirmed: "电源操作提交结果未确认"
        }
    }
}

/// A successful reply confirms that the host sent the shortcut or started the system action.
public struct DesktopActionResult: Codable, Equatable, Sendable {
    public let id: UUID
    public let error: String?
    private let powerOutcome: String?

    public init(id: UUID, error: String? = nil) {
        self.id = id; self.error = error; self.powerOutcome = nil
    }

    public init(for request: DesktopActionRequest, powerOutcome: DesktopPowerOutcome,
                error: String? = nil, using capabilities: SessionCapabilities) {
        let isPower = request.action.isPowerAction
        self.id = request.id
        self.error = error ?? (isPower ? powerOutcome.fallbackError : nil)
        self.powerOutcome = isPower && capabilities.negotiated.contains(.powerActionOutcome)
            ? powerOutcome.rawValue : nil
    }

    public func negotiatedPowerOutcome(for request: DesktopActionRequest, using capabilities: SessionCapabilities) -> DesktopPowerOutcome? {
        guard id == request.id, request.action.isPowerAction, capabilities.negotiated.contains(.powerActionOutcome),
              let powerOutcome else { return nil }
        let reported = DesktopPowerOutcome(rawValue: powerOutcome) ?? .unconfirmed
        return reported == .submitted && error != nil ? .unconfirmed : reported
    }
}
