import SwiftUI

struct MacViewerSerialControls: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var bridge: MacSerialBridge
    @State private var openedAt = ProcessInfo.processInfo.systemUptime

    var body: some View {
        MacSerialBridgeControls(bridge: bridge, peerName: model.remoteName) { device in
            guard model.connected, model.viewerSerialBridge === bridge, bridge.phase == .offered,
                  model.hasLocalDisplayConfirmation(since: max(openedAt, bridge.requestedAt)) else { return }
            bridge.approve(device)
        }
        .onAppear { openedAt = ProcessInfo.processInfo.systemUptime }
    }
}

private struct MacSerialBridgeControls: View {
    @ObservedObject var bridge: MacSerialBridge
    let peerName: String
    let approve: (SessionSerialDevice) -> Void
    @State private var ports: [SessionSerialDevice] = []
    @State private var selected: SessionSerialDevice?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("桌面会话", value: peerName)
            Text("被控端 → 写入本机串口")
            if let device = bridge.device {
                LabeledContent("已批准设备", value: device.path)
            }
            switch bridge.phase {
            case .offered:
                Text("被控端请求转发串口数据。仅批准你准备接收数据的设备。")
            case .awaitingPeer:
                Text("等待控制端批准写入串口")
            case .forwarding:
                Text("串口转发中").font(.headline)
            case .idle:
                if let status = bridge.status { Text(status) }
                Text("等待被控端发起请求")
            }
            if bridge.available && bridge.phase == .offered {
                Picker("本机串口", selection: $selected) {
                    Text("请选择设备").tag(nil as SessionSerialDevice?)
                    ForEach(ports, id: \.self) { Text($0.path).tag(Optional($0)) }
                }
                Text("115200 波特率 · 8N1 · 最长 5 分钟 · 30 秒无进展自动结束")
                    .font(.caption)
                HStack {
                    Button("刷新设备", action: refresh)
                    Button("批准写入并开始") {
                        if let selected { approve(selected) }
                    }
                    .disabled(selected == nil)
                }
            }
            if bridge.phase != .idle {
                Button(bridge.phase == .offered ? "拒绝" : "立即停止", role: .destructive) { bridge.stop() }
            }
        }
        .onChange(of: bridge.phase, initial: true) { _, phase in
            if phase == .offered { refresh() }
            else { ports = []; selected = nil }
        }
    }

    private func refresh() {
        ports = SessionSerialDevice.localPorts()
        selected = nil
    }
}
