# 用 GitHub Actions 打包和发布

所有入口都在 **Actions → Run workflow**，选择 `main`。推送提交、标签、拉取请求和发布 Release 均不会自动启动工作流。检查、打包、公开预发布、设为 Latest 和同步中继镜像各自有独立入口。打包期间不要并行运行[本地发布](local-release.md)。

## 只打包或创建草稿

打开 [Build verified public candidate](https://github.com/nXiaoK/QuietDesk/actions/workflows/release.yml)。先按下文核对签名环境。

| 输入 | 选择方式 |
| --- | --- |
| `targets` | 默认 `all` 包含 macOS、Windows、iOS、Android、Linux 和独立中继。`auto` 按各端上次稳定附件的提交检测变更，也可指定单端。 |
| `package_only` | 勾选后只生成 Actions 附件，保留 1 天。可在没有稳定版时单独打包某一端，不创建标签、草稿或更新清单。 |
| `use_signing_mac` | 勾选后由专用 Mac 完成 macOS、Android 和更新清单的签名任务。只有仓库所有者可在受保护的 `main` 上发起和重跑。先确认该运行器已就绪。 |
| `increment` | 默认 `auto`。无版本标签且第一次运行时分配 0.8.9，构建 277。所有三段数字标签都占用版本号，包括未公开草稿的标签。仅打包也会消耗运行序号，构建号可能跳号。 |

只验证 Mac 安装包时选 `macos` 并勾选 `package_only`，无需 Android 和更新私钥。正式候选请取消 `package_only`。首个候选选择 `all`，有稳定版后才可沿用未重建平台的签名清单。没有变更时 `auto` 会跳过构建。

候选通过校验后生成预发布草稿，在运行摘要记录标签和 `QuietDesk-candidate.json` 的完整 `sha256:…` 摘要。独立保存这两项。检查源码、平台包、校验表、更新清单与中继附件。iOS 为待签名 IPA，Windows 未配置独立签名运行器时生成无 Authenticode 的安装包和便携包。只有原运行可以重试尚未公开的同一标签。

## 专用签名 Mac

使用隔离的 Apple 芯片 Mac 签名账户，注册标签为 `self-hosted`、`macOS`、`ARM64`、`quietdesk-release-signing` 的专用运行器。不要给通用 CI 机器加签名标签，也不要让不受信任的工作流或拉取请求使用该账户。运行器离线或标签不匹配时任务会排队。预装 Xcode、Rustup、Git、Python 3.9+、OpenSSL 3、`gh` 和 `jq`，确保运行器的 PATH 可以找到它们。Android 另需 JDK 21、Android SDK 平台 `android-37.0`、Build Tools `36.0.0` 及运行 x86_64 NDK 工具的环境。

签名账户的 `~/.config/QuietDesk/actions/` 必须位于检出目录之外，目录权限用 `0700`，文件权限用 `0600`，均归该账户所有，禁止符号链接。按需配置下表所列文件。不要把证书、私钥、密码或私有配置提交到仓库、上传为附件或填入手动参数。

| 任务 | 本机材料 |
| --- | --- |
| macOS | 钥匙串内已信任且可供 codesign 使用的固定自签代码签名身份。将对应证书的 SHA-1 指纹单独存入 `macos.sha1`。 |
| Android | `android.p12`、单行的 `android.password` 和证书指纹 `android.sha256`。默认别名 `quietdesk`，可用仓库变量 `QUIETDESK_ANDROID_KEY_ALIAS` 指定其他别名。 |
| 创建发布草稿 | `update.key` 是与 [update-feed.json](../Resources/update-feed.json) 公钥匹配的原更新签名种子，使用单行 Base64。与 Mac 证书分开保管。 |

Mac 构建验证证书有效期、自签名、代码签名用途和固定指纹，校验 Universal 主程序与两个辅助程序，生成 DMG、应用 ZIP、源码 ZIP 和校验表。自签包未经 Apple 公证。缺少身份或不匹配时任务会失败，禁止回退到 ad hoc。日常 CI 中的临时测试签名仅用于检查。

自签 DMG 随附纯文本安装说明。DMG 和 ZIP 中的应用共用[首次启动向导](usage.md#mac-首次打开与签名证书)。向导只接受 `SigningCertificate.swift` 中审核过的公开叶证书 SHA-256 指纹。轮换代码签名证书时，同时复核向导指纹和构建端的证书配置，在未信任该证书的测试 Mac 上验证首次打开、跳过以及系统确认后的状态。不要将证书或签名私钥放进仓库。

未勾选专用 Mac 时，工作流兼容已有的受控配置。Mac 使用 `QUIETDESK_SIGNING_LEAF_SHA1` 与预装的对应身份，或既有的 `QUIETDESK_CODESIGN_P12_BASE64`、`QUIETDESK_CODESIGN_P12_PASSWORD`。Android 使用既有的 `QUIETDESK_ANDROID_KEYSTORE_BASE64`、`QUIETDESK_ANDROID_KEYSTORE_PASS` 和变量 `QUIETDESK_ANDROID_SIGNING_CERT_SHA256`。创建草稿还需要 `QUIETDESK_UPDATE_SIGNING_KEY`。缺少配置时请使用已准备好的专用签名 Mac。

## 从草稿发布

1. 打开 [Publish reviewed release](https://github.com/nXiaoK/QuietDesk/actions/workflows/promote.yml)，填写上述 `tag` 和 `digest`。默认 `stage=prerelease`，保持 `confirm_latest` 关闭。经 `public-release` 审核和附件复核后，才公开为预发布。
2. 完成[五端全量策略验收](update-rollout.md)后，仓库所有者用同一标签和摘要再次手动运行，选择 `stage=stable` 并勾选 `confirm_latest`。工作流读取官方五端已签名的稳定策略，要求全部有效且放量 100%，核对附件、基线和标签后将原预发布设为 Latest。不会重建、替换附件或修改服务端策略。
3. 如需更新 GHCR，在 [Publish stable relay image](https://github.com/nXiaoK/QuietDesk/actions/workflows/relay-image.yml) 手动同步，正常发版保持 `bootstrap` 关闭。详见[中继镜像同步](local-release.md#中继镜像同步)。
