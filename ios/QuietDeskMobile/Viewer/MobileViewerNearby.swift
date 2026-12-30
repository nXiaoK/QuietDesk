import Foundation
import QuietDeskCore

/// A discovered endpoint is tentative until the authenticated hello agrees
/// with both the advertisement and any existing device binding.
struct MobileNearbySession {
    let host: DiscoveredLANHost
    var record: ConnectionRecord?
    var approval: ApprovedConnectionCredential?
    var confirmed: UUID?

    init(_ host: DiscoveredLANHost, saved: ConnectionRecord?) throws {
        guard !host.host.isEmpty, host.port != 0, !AccountAddress.hasPrefix(host.host) else {
            throw DeskError.invalid("目标端口无效")
        }
        if let saved {
            guard !AccountAddress.hasPrefix(saved.address), saved.relay?.strategy != .relay,
                  host.deviceID == nil || saved.deviceID == nil || host.deviceID == saved.deviceID,
                  saved.matches(address: host.host, port: host.port) ||
                    (host.deviceID != nil && saved.deviceID == host.deviceID) else {
                throw DeskError.invalid("设备状态已变化，请刷新后重试。")
            }
        }
        self.host = host
        self.record = saved
    }

    func validate(_ remote: UUID?) throws {
        guard (host.deviceID == nil || remote == host.deviceID),
              (record?.deviceID == nil || remote == record?.deviceID) else {
            throw DeskError.invalid("对端返回的设备身份无效")
        }
    }
}

extension MobileViewerSession {
    func confirmNearby(_ hello: Hello) {
        guard var nearby = nearbySession, let id = hello.deviceID, let store else { return }
        nearby.confirmed = id
        if let record = nearby.record {
            do {
                nearby.record = try store.saveVerifiedNearby(nearby.host, authenticatedID: id,
                    name: hello.name, matching: record, approval: nearby.approval, updateAddress: !usingRelayTransport)
                nearby.approval = nil
            } catch {
                lastDesktopActionError = error.localizedDescription
            }
        }
        nearbySession = nearby
    }

    var canSaveDevice: Bool {
        if canSaveIDConnection || unsavedDirectoryDevice != nil { return true }
        guard phase == .connected, store != nil, let nearbySession else { return false }
        return nearbySession.confirmed != nil && nearbySession.approval != nil && nearbySession.record == nil
    }

    func saveDevice() throws {
        if let peer = unsavedDirectoryDevice {
            try saveDirectoryDevice(peer)
            return
        }
        if canSaveIDConnection {
            try saveIDConnection()
            return
        }
        guard canSaveDevice, var nearby = nearbySession, let confirmed = nearby.confirmed,
              let store, let approval = nearby.approval else { throw DeskError.invalid("此连接已经结束") }
        nearby.record = try store.saveVerifiedNearby(nearby.host, authenticatedID: confirmed, name: hostName,
                                                      matching: nil, approval: approval)
        nearby.approval = nil
        nearbySession = nearby
        objectWillChange.send()
    }
}
