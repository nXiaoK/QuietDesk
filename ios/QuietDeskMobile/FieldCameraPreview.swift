import QuietDeskCore
import SwiftUI

struct FieldAssistScanner: View {
    var onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("对准技术员在 QuietDesk 临时协助中生成的二维码。")
                CameraQRPreview(active: phase == .active, onCode: { value in
                    guard let code = CameraAssistance.scannedCode(value) else { return false }
                    onCode(code)
                    return true
                }, onStatusMessage: { message = $0 },
                   permissionMessage: "相机权限未开启，请在系统设置中授权，或返回手动输入协助码。")
                .aspectRatio(1, contentMode: .fit)
                if let message { Text(message) }
            }
            .padding()
            .navigationTitle("扫描协助二维码")
            .toolbar { Button("取消") { dismiss() } }
        }
    }
}

struct FieldCameraPreview: View {
    @ObservedObject var camera: MobileFieldCamera
    let toggleFreeze: () -> Void

    var body: some View {
        if let image = camera.preview {
            Image(decorative: image, scale: 1)
                .resizable()
                .overlay {
                    Canvas { context, size in
                        for point in camera.marks {
                            let x = size.width * CGFloat(point.x) / 10_000
                            let y = size.height * CGFloat(point.y) / 10_000
                            let mark = Path(ellipseIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12))
                            context.fill(mark, with: .color(.yellow))
                            context.stroke(mark, with: .color(.black), lineWidth: 1)
                        }
                    }
                }
                .aspectRatio(CGFloat(image.width) / CGFloat(image.height), contentMode: .fit)
                .accessibilityLabel(camera.frozen ? "冻结的摄像头画面，含二维标注" : "实时后置摄像头画面")
        }
        Button(camera.frozen ? "恢复实时画面" : "冻结画面供二维标注", action: toggleFreeze)
            .disabled(camera.preview == nil)
        Toggle("允许双向语音", isOn: Binding(get: { camera.voiceEnabled }, set: { _ in camera.toggleVoice() }))
        if camera.voiceEnabled {
            FieldCameraTalkButton(talk: camera.talk)
        }
    }
}

private struct FieldCameraTalkButton: View {
    @ObservedObject var talk: MobilePushToTalk
    @GestureState private var pressing = false

    var body: some View {
        Text(talk.transmitting ? "正在说话" : "按住说话")
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($pressing) { _, pressed, _ in
                pressed = true
            })
            .onChange(of: pressing) { _, pressed in
                if pressed { talk.hold() }
                else { talk.release() }
            }
            .onDisappear { talk.release() }
        if let error = talk.error { Text(error).font(.footnote) }
    }
}
