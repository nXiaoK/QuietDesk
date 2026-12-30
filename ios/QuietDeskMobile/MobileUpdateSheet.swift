#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit

struct MobileUpdateSheet: View {
    @ObservedObject var updater: MobileUpdateManager
    @Environment(\.dismiss) private var dismiss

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

                Section {
                    statusSectionContent
                } header: {
                    Text("Ed25519 签名更新状态")
                } footer: {
                    Text("更新清单经内置 Ed25519 公钥与 QuietDesk-ios-update-v1 域分离签名严格校验；下载无签名 IPA 后可通过 TrollStore、AltStore 或 SideStore 覆盖安装升级。")
                }
            }
            .navigationTitle("检查软件更新")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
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
            Label("当前已是最新版本（\(ver)）", systemImage: "checkmark.seal.fill")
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
                        UIApplication.shared.open(manifest.ipa.url)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("发布说明") {
                        UIApplication.shared.open(manifest.releaseNotesURL)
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
                    UIApplication.shared.open(url)
                }
            }
        case .requiresNewerIOS(let minVer, let url):
            VStack(alignment: .leading, spacing: 6) {
                Text("新版本需要 iOS / iPadOS \(minVer) 或更高系统版本。")
                Button("查看发布说明") {
                    UIApplication.shared.open(url)
                }
            }
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}
#endif
