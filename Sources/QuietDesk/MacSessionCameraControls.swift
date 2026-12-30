import SwiftUI

struct MacCameraDevicePicker: View {
    let devices: [(id: String, name: String)]
    let sessionName: String
    let approve: (String) -> Void
    @State private var selected: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("向 \(sessionName) 共享摄像头").font(.headline)
            Picker("摄像头", selection: $selected) {
                Text("请选择").tag(nil as String?)
                ForEach(devices, id: \.id) { device in
                    Text(device.name).tag(Optional(device.id))
                }
            }
            if devices.isEmpty { Text("未检测到可用摄像头") }
            Button("批准并开启") { if let selected { approve(selected) } }
                .disabled(selected == nil)
        }
    }
}

struct MacViewerCameraStatus: View {
    @ObservedObject var camera: MacSessionCamera

    var body: some View {
        if let status = camera.status, camera.active {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(status, systemImage: "video")
                    Button("停止") { camera.stop() }
                }
                if let image = camera.image {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxWidth: 260, maxHeight: 180)
                        .accessibilityLabel("远端摄像头画面")
                }
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct MacCameraAvailability: View {
    @ObservedObject var camera: MacSessionCamera

    var body: some View {
        LabeledContent("远端摄像头", value: camera.status ?? (camera.available
            ? "等待被控端现场开启" : "当前会话不可用"))
    }
}

struct MacCameraHostIndicator: View {
    @ObservedObject var camera: MacSessionCamera
    let sessionName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(camera.status ?? "摄像头共享", systemImage: "video.fill").font(.headline)
            Text(sessionName)
            Button("立即停止", role: .destructive) { camera.stop() }
        }
    }
}
