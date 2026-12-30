import Foundation

public enum AccountLinePresentation {
    public static func showsPlatformRelays(_ snapshot: AccountStateSnapshot) -> Bool {
        snapshot.platformRelays?.isEmpty == false
    }

    public static func relayTitle(_ node: AccountPlatformRelayState) -> String {
        guard node.enabled else { return "已停用" }
        switch node.state {
        case "ready": return "可用"
        case "disabled": return "管理员已停用"
        default: return "暂不可用"
        }
    }

    public static func registeredPeers(_ node: String, in snapshot: AccountStateSnapshot) -> String {
        let names = snapshot.devices.filter { !$0.isSelf && $0.relayNode == node }.map { $0.name }
        return names.isEmpty ? "—" : names.joined(separator: "、")
    }

    public static func relayWarning(_ nodes: [AccountPlatformRelayState]) -> String? {
        guard !nodes.isEmpty else { return nil }
        if !nodes.contains(where: { $0.enabled }) {
            return "本机已停用全部平台中继节点，其他设备无法经平台中继连接本机，本机也无法经平台中继连接其他设备。"
        }
        if !nodes.contains(where: { $0.enabled && $0.state == "ready" }) {
            return "本机启用的平台中继节点当前均不可用，其他设备暂时无法经平台中继连接本机。"
        }
        return nil
    }

    public static func showsLines(_ snapshot: AccountStateSnapshot?) -> Bool {
        snapshot?.phase == .loggedIn || snapshot?.phase == .suspended
    }
}

public enum AccountLineCommands {
    private struct Acknowledgement: Decodable { let ok: Bool }
    private struct RelayEnabled: Encodable { let node: String; let enabled: Bool }

    public static func setExchangeRelayEnabled(_ node: String, enabled: Bool, through bridge: any AccountKernelBridge) async throws {
        let result: Acknowledgement = try await bridge.call("relay.exchange.setEnabled",
                                                            params: RelayEnabled(node: node, enabled: enabled))
        guard result.ok else { throw AccountKernelError(code: "line", message: QuietDeskText.text("无法更改共享节点状态")) }
    }

    public static func setPlatformRelayEnabled(_ node: String, enabled: Bool, through bridge: any AccountKernelBridge) async throws {
        let result: Acknowledgement = try await bridge.call("account.platformRelay.setEnabled",
                                                             params: RelayEnabled(node: node, enabled: enabled))
        guard result.ok else { throw AccountKernelError(code: "line", message: "无法更改平台中继节点状态") }
    }
}
