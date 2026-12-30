import SwiftUI
import QuietDeskCore

struct HostUpdateNotice: View {
    @ObservedObject var controller: UpdateController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(controller.bannerTitle).font(.headline)
            Text(QuietDeskText.text("安装时将重启应用并断开当前共享。")).font(.callout)
            HStack {
                Spacer()
                Button(QuietDeskText.text("稍后")) { controller.later() }.keyboardShortcut(.cancelAction)
                Button(QuietDeskText.text("查看更新")) { controller.present() }
            }
        }
        .padding(20)
        .frame(width: 426, height: 136)
    }
}

struct UpdateBanner: View {
    @ObservedObject var controller: UpdateController

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: controller.completionNotice != nil ? "checkmark.seal.fill" : "arrow.down.circle.fill")
                .foregroundStyle(controller.completionNotice != nil ? DeskPalette.emerald : DeskPalette.accent)

            Text(controller.bannerTitle)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)

            Spacer()

            if controller.state == .ready && !controller.installBlocked && !controller.needsManualInstall && controller.autoInstallPreference {
                Button("立即安装并重启") { controller.install() }
                    .buttonStyle(DeskButtonStyle(.primary))
            }
            Button("查看更新") { controller.present() }
                .buttonStyle(DeskButtonStyle(.secondary))
            Button { controller.dismissBanner() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DeskPalette.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭更新提示")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(DeskPalette.accent.opacity(0.08))
    }
}
