import QuietDeskCore

/// Published only after a decoded keyframe commits. The bridge can change
/// independently and must never relabel a reliable stream as punched UDP.
struct SessionMediaRoute {
    let path: MediaSession.DiagnosticVideoPath
    let relayed: Bool
    let dialBack: Bool
    var line: String? = nil

    @MainActor func label(peer: RelayPeerPathState) -> String {
        let base: String
        switch path.diagnosticMedia(relayControl: relayed, directPeer: peer.isDirect) {
        case .punchedUDP: return "P2P UDP 视频"
        case .relayUDP: return "中继 UDP 视频"
        case .relayTCP: return "中继 TCP 视频"
        case .relayCompatibleTCP: return "中继 TCP 兼容模式"
        case .directUDP: base = "UDP 视频"
        case .directTCP: base = "TCP 视频"
        case .directCompatibleTCP: base = "TCP 兼容模式"
        default: return "正在准备视频"
        }
        if let line { return line + " " + base }
        return dialBack ? AccountRouteRunner.dialBackMediaLabel(base) : base
    }

    static func peerPathDescription(_ state: RelayPeerPathState) -> String {
        switch state {
        case .relay: return "视频经中继"
        case .checking: return "正在尝试打洞…"
        case .direct(.host): return "P2P 已打通 · 网卡地址"
        case .direct(.srflx): return "P2P 已打通 · 公网映射"
        case .direct(.prflx): return "P2P 已打通 · 对端映射"
        case .relayFaster: return "中继延迟或丢包更低，视频保持中继"
        case .unreachable: return "未能打通或 P2P 中断，视频经中继，稍后重试"
        }
    }
}
