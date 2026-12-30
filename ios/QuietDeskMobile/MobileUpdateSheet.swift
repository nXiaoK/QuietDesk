#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit

struct MobileUpdateSheet: View {
    @ObservedObject var updater: MobileUpdateManager
    @Environment(\.dismiss) private var dismiss
    @State private var confirmBeta = false

    var body: some View {
        NavigationStack {
            Form {
                Section("当前已安装版本") {
                    HStack {
                        Text("版本号")
                        Spacer()
                        Text("\(updater.currentVersion) (\(updater.currentBuild))")
                            .foregroundStyle(.secondary)
                    }
                    Toggle("空闲时每日自动检查新版", isOn: $updater.autoCheckEnabled)
                    Button {
                        Task {
                            await updater.checkForUpdates(manual: true)
                        }
                    } label: {
                        HStack {
                            Text("立即检查更新")
                            if updater.status == .checking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(updater.status == .checking)
                }

                Section("更新渠道") {
                    Toggle("加入测试渠道", isOn: Binding(
                        get: { updater.channel == .beta },
                        set: { enabled in
                            if enabled { confirmBeta = true }
                            else { updater.setChannel(.stable) }
                        }
                    ))
                    Text(updater.channel == .beta
                         ? "当前使用测试渠道。退出后会等待更高版本的稳定版，不会自动降级。"
                         : "当前使用稳定渠道。只有获准分发的更新才会显示。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    statusSectionContent
                } header: {
                    Text("Ed25519 签名更新状态")
                } footer: {
                    Text("更新策略和清单均经内置 Ed25519 公钥校验。请核对下载的 IPA 与所示 SHA-256 一致，再通过 TrollStore、AltStore 或 SideStore 覆盖安装。")
                }
            }
            .navigationTitle("检查软件更新")
            .alert("加入测试渠道？", isPresented: $confirmBeta) {
                Button("取消", role: .cancel) {}
                Button("加入测试渠道") { updater.setChannel(.beta) }
            } message: {
                Text("测试版本可能不稳定。安装前请备份重要资料。切回稳定渠道后，需要等待版本更高的稳定版。")
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func openReviewed(_ url: URL) {
        Task {
            guard await updater.confirmLink(url) else { return }
            _ = await UIApplication.shared.open(url)
        }
    }

    @ViewBuilder
    private var statusSectionContent: some View {
        switch updater.status {
        case .idle:
            Text("尚未执行检查")
                .foregroundStyle(.secondary)
        case .checking:
            Text("正在获取并校验签名更新清单…")
                .foregroundStyle(.secondary)
        case .upToDate(let ver):
            Label("当前渠道暂无可用更新（\(ver)）", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .available(let manifest):
            VStack(alignment: .leading, spacing: 8) {
                Label("发现新版本 \(manifest.version)（Build \(manifest.build)）", systemImage: "arrow.down.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.blue)
                if let notes = manifest.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.subheadline)
                }
                Text("IPA 大小：\(ByteCountFormatter.string(fromByteCount: manifest.ipa.size, countStyle: .file))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("SHA-256：\(manifest.ipa.sha256)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                HStack {
                    Button("下载无签名 IPA") {
                        openReviewed(manifest.ipa.url)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("发布说明") {
                        openReviewed(manifest.releaseNotesURL)
                    }
                    .buttonStyle(.bordered)

                    Spacer()
                    Button("跳过此版") {
                        updater.skipVersion(manifest.version)
                    }
                    .font(.caption)
                }
                .padding(.top, 4)
            }
        case .requiresManualUpdate(let url):
            VStack(alignment: .leading, spacing: 6) {
                Text("发现新架构更新清单，请前往 GitHub 发布页手动下载升级。")
                Button("打开 GitHub 发布页") {
                    openReviewed(url)
                }
            }
        case .requiresNewerIOS(let minVer, let url):
            VStack(alignment: .leading, spacing: 6) {
                Text("新版本需要 iOS / iPadOS \(minVer) 或更高系统版本。")
                Button("查看发布说明") {
                    openReviewed(url)
                }
            }
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}
#endif
