# QuietDesk 开发与验证

[跨端工作台](desktop-workspace.md) · [中继协议](relay-protocol.md) · [账号 API](account/04-server-api.md) · [安全边界](security.md)

## 环境与代码入口

日常使用[本地打包](local-package.md)生成预览包。推送不会发版。

工具版本以仓库内声明和构建工作流为准。在准备发布的提交上使用独立且干净的检出。源码包会检查构建修订和 Git 状态。中间文件、模拟器、测试数据和临时密钥放到任务的 `work/` 目录，保留的交付物放到 `outputs/`。清理前核对文件归属及运行中的进程。

| 组件 | 代码与依赖 | 重点 |
| --- | --- | --- |
| Mac 与 Apple 核心 | [Package.swift](../Package.swift) 声明 Swift tools 5.9、macOS 14、iOS 17。使用含对应 SDK 的 Xcode | [AppKit 宿主](../Sources/QuietDesk)、[共享核心](../Sources/QuietDeskCore)、[检查入口](../AppChecks) |
| 桌面工作台 | [React](../desktop/src)、[领域协议](../desktop/protocol)、[原生适配](../desktop/native)、[Tauri](../desktop/src-tauri) | Node.js 22 仅用于构建。应用启动离线工作台，宿主负责敏感状态和真实操作 |
| Rust | [工作区](../windows/Cargo.toml)与[固定工具链](../windows/rust-toolchain.toml)，当前为 1.100.0 | Windows、Linux、Android JNI 和桌面协议共用锁文件。保留 `--locked` 和目标架构 |
| 账号与中继 | [账号](../account/go.mod)及[中继](../relay/go.mod)使用 Go 1.25.0，[账号桥](../account-helper/go.mod)使用 1.27.4 | 采用能满足所有模块声明的工具链，分别运行各模块检查 |

## 桌面工作台

```sh
./scripts/build-workspace-ui.sh
npm --prefix desktop test
cargo test --manifest-path windows/Cargo.toml --locked -p quietdesk-workspace-protocol -p quietdesk-desktop-native
```

涉及工作台的操作要同时验证三个宿主。覆盖失效 ID、撤销后再提交、切换账号、双语导航、键盘返回、脏表单、窗口大小和事件顺序。原生会话的焦点、全屏、键鼠、采集及断线要单独检查。预览使用独立标识和临时配置。合成状态、演示凭据和真实发布包分开保存。

## macOS Universal 应用、签名与安装包

以下为隔离构建示例。先安装 Apple 芯片和 Intel 对应的 Rust 标准库。正式发布使用经过核对的签名身份。

```sh
python3 scripts/version.py current
(cd windows && rustup target add aarch64-apple-darwin x86_64-apple-darwin)
export QUIETDESK_BUILD_DIR="$PWD/work/build-macos"
export QUIETDESK_WORKSPACE_TARGET_DIR="$QUIETDESK_BUILD_DIR/desktop"
export QUIETDESK_DIST_DIR="$PWD/outputs/macos"
QUIETDESK_SIGNING_CONFIG=/dev/null QUIETDESK_ADHOC_SIGNING=1 ./build-app.sh universal
app="$QUIETDESK_DIST_DIR/QuietDesk.app"
for binary in MacOS/QuietDesk Helpers/QuietDeskAccountHelper Helpers/QuietDeskWorkspace
do
  xcrun lipo "$app/Contents/$binary" -verify_arch arm64 x86_64
done
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict --verbose=2 "$app"
./scripts/check-cert-pin.sh "$app"
python3 scripts/package-app.py
(cd "$QUIETDESK_DIST_DIR" && shasum -a 256 -c SHA256SUMS-*.txt)
```

[主构建](../build-app.sh)也支持单一架构。检查三个可执行文件的部署下限、`local.quietdesk.app` 标识、显示版本与构建号。[打包器](../scripts/package-app.py)从同一干净提交生成 DMG、应用 ZIP、源码 ZIP 和校验表。源码归档中的 `version.json` 对应构建后的实际版本。分别解压和挂载检查，比较应用内容、签名、源码清单和字节，排除缓存及签名私有配置。

[签名脚本](../scripts/sign.sh)先签辅助程序再签应用。使用仓库外 `QUIETDESK_SIGNING_CONFIG` 或已验证的签名身份。检查证书用途、期限、私钥配对、叶证书指纹和指定要求。临时签名仅用于测试。启用证书固定时，用 `QUIETDESK_SIGNING_LEAF_SHA1` 指定期望指纹。独立 Developer ID 下载包需由[公证流程](../scripts/package-notarized-macos.py)完成提交、装订和验证，再核对实际分发物。升级后的录屏、输入和辅助功能权限应重新实测。

## Windows x64 / ARM64

在 macOS 使用 [llvm-mingw 配置](../scripts/windows-toolchain.sh)。在 Windows 使用 Inno Setup 6 生成匹配架构的安装程序。[架构说明](windows-architecture.md)列出渲染、输入、服务和安装的边界。

```sh
source scripts/windows-toolchain.sh
(cd windows && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings)
./scripts/run-windows-interop-checks.sh
./scripts/build-windows.sh all
for target in x86_64-pc-windows-gnullvm aarch64-pc-windows-gnullvm
do
  (cd windows && QUIETDESK_WORKSPACE_DIR="$CARGO_TARGET_DIR/$target/release" \
    cargo clippy --locked --target "$target" -p quietdesk-app --features desktop-workspace --all-targets -- -D warnings)
done
```

- 检查 PE 架构、GUI 子系统、允许的 DLL 导入、工作台加载器、ZIP 与摘要。安装包步骤在 Windows 上运行 `python scripts/package-windows-installer.py --dist-dir outputs/windows --arch all`，使用同版本的便携包。为所有用户安装、升级、取消、失败恢复与卸载须用独立测试环境。
- 硬件解码、窗口合成、穿透输入、UAC、登录桌面和打印机应另用支持对应能力的 Windows 系统测试。ARM 兼容执行 x64 时明确记录。
- 独立协助使用 `scripts/build-windows-assist.sh x64`、`scripts/build-windows-assist.sh arm64` 和 `scripts/build-mac-assist.sh`。同时检查邀请到期、身份不匹配、单窗口观看、整屏批准与关闭后的清理。发布工作流仅在独立 Mac 包通过公证、或 Windows 包通过 Authenticode 签名校验后，分别添加对应附件。本地默认生成的临时签名或未签名包仅供隔离测试。

## Linux

在匹配架构的 Linux 主机参照 [Linux 构建及安装](../linux/README.md#build-a-debian-package)安装 WebKitGTK、系统托盘、SDL2、FFmpeg、X11、PipeWire 等开发库，运行 `./scripts/build-linux-client.sh amd64` 或 `arm64`。检查 DEB 的版本、依赖、账号桥、工作台、图标及许可文件。

- `scripts/run-linux-workspace-checks.sh` 接受已安装或解包后的 `quietdesk` 路径。在独立的图形、账号和网络目录下运行。需要真实 systemd 的检查只放在可恢复的专用系统里。
- 区分 X11、Wayland 现场授权、X11 开机分享以及 CLI 精简构建。桌面默认监听 `5908`，验证桌面打开时设备和账号事件仍然刷新，退出后停止对应进程。

## iOS / iPadOS

[应用项目](../ios/QuietDeskMobile.xcodeproj/project.pbxproj)使用本地 Swift 核心和[移动账号桥](../scripts/build-account-helper-mobile.sh)。运行 `./scripts/build-ios.sh all`，或只运行 `simulator`、`ipa`。同时核对主应用、广播扩展的架构、版本及归档。工作流产生的 `-iOS-unsigned.ipa` 安装前需要合适的签名。

```sh
group=group.com.example.quietdesk
QUIETDESK_REQUIRE_BROADCAST=1 QUIETDESK_BROADCAST_GROUP="$group" ./scripts/build-ios.sh ipa
QUIETDESK_BROADCAST_GROUP="$group" ./scripts/build-ios.sh verify-broadcast /path/to/resigned/Payload/QuietDeskMobile.app
```

`QUIETDESK_REQUIRE_BROADCAST=1` 禁止空组名；指定组名时，`simulator` 和 `ipa` 都校验格式及两份成品 plist 与请求值完全一致。构建仍不签名，须另行给主应用及扩展分别签入该组并嵌入各自的描述文件，权限可参考 [Broadcast.entitlements](../ios/Broadcast.entitlements)。`verify-broadcast` 只读核验两端的签名、团队、App ID、描述文件有效期及签名与描述文件中的组授权，不会构建、签名或安装。最后仍须在真机上按[移动端广播步骤](mobile.md#iphone-与-ipad-共享屏幕)验证容器可用、广播启动、对端收帧和停止。

## Android APK

发布环境使用 JDK 21、平台 `android-37.0`、Build Tools `36.0.0` 和[脚本声明的 NDK](../scripts/android-toolchain.sh)。Java 应用位于 [android/app](../android/app)，Rust 桥位于 [android/rust-jni](../android/rust-jni)。运行 `./scripts/build-android.sh all`，检查 arm64 和通用 APK 的包名、版本、目标 ABI、JNI、账号桥、签名身份及校验表。通用包包含 arm64-v8a 和 x86_64。开发机的本地测试密钥无法保证覆盖正式安装。

用独立包名和测试用户检查四页导航、键盘弹起搜索、旋转、深浅色、文件二次确认、录屏中断、输入与系统动作撤权。对 iPhone 和 iPad 覆盖对应流程。模拟器可验证结构和交互，实际采集、广播授权、后台恢复以及签名后升级需另测。

## 账号客户端与中继

```sh
./scripts/run-account-go-checks.sh
go -C account-helper test -mod=readonly ./...
go -C relay test -mod=readonly ./...
./scripts/run-account-exchange-checks.sh
```

### 运维构建与检查

```sh
./scripts/build-relay.sh
python3 scripts/package-relay.py outputs/relay
```

- [中继运维](../relay/README.md)包括一次性登记与 systemd 服务。用独立网络和测试服务端核对单次消费、节点归属、重启恢复和回执。主辅 UDP 端口与 TLS 探测分别验证。进入广场的节点只公开允许的字段。
- Docker 检查使用 `scripts/check-relay-docker.py`。隔离项目名、端口、数据卷与密钥，结束后只清理本次资源。

## 更新签名与发布

系统代码签名、安装包校验与更新清单验签分别检查平台签名身份、下载字节和更新元数据。[QuietDeskUpdateTool](../Sources/QuietDeskUpdateTool/main.swift) 用 Ed25519 签发更新清单，并用版本、构建号、包大小和 SHA-256 等元数据核对归档。五个平台的签名上下文各自独立。渠道策略签发、兼容过渡版及全量验收见[分批更新](update-rollout.md)。

| 目标 | 生成与复验 | 清单 |
| --- | --- | --- |
| macOS | `sign` / `verify`，输入 `--app` 和 `--archive` | `QuietDesk-update.json` |
| Windows | `sign-windows` / `verify-windows`，按架构输入便携 ZIP 与安装程序 | `QuietDesk-windows-update.json` |
| iOS | `sign-ios` / `verify-ios`，输入 `--ipa` | `QuietDesk-ios-update.json` |
| Android | `sign-android` / `verify-android`，按 APK 变体输入归档 | `QuietDesk-android-update.json` |
| Linux | `sign-linux` / `verify-linux`，输入 `--amd64-deb` 和 `--arm64-deb` | `QuietDesk-linux-update.json` |

macOS 发布会读取上一份已验签的 macOS 清单，以其指向的 Universal ZIP 为基准生成补丁。只有补丁比完整 ZIP 小，且实际还原的应用通过逐文件比对和代码签名校验时，发布流程才会上传补丁并将其写入清单的可选 `delta` 字段。完整 ZIP 仍写入 `archive`，旧客户端可以继续使用。

生成命令用 `--out` 写清单，复验命令用 `--manifest` 读取。[configure-update-feed.py](../scripts/configure-update-feed.py) 管理发布源配置，公钥以 [Resources/update-feed.json](../Resources/update-feed.json) 为准。维护者可用 `QuietDeskUpdateTool generate-key --out <仓库外私钥路径>` 生成密钥。私钥以 `0600` 写到指定文件，命令仅输出公钥对象。发布通过私有环境变量 `QUIETDESK_UPDATE_SIGNING_KEY` 提供密钥内容，用 `QuietDeskUpdateTool check-key --config Resources/update-feed.json` 核对匹配。轮换时先让客户端通过原信任链获得含新公钥的版本，再用新私钥签名。独立测试使用临时密钥。

```sh
swift build --product QuietDeskUpdateTool
python3 scripts/check-update-tool.py \
  --tool "$(swift build --show-bin-path)/QuietDeskUpdateTool" \
  --work "$(mktemp -d)"
```

## 检查入口

推送、标签和拉取请求均不自动启动 Actions。日常在本地运行下表的检查。需要远端复验时，在 Actions 中手动运行[契约检查](../.github/workflows/checks.yml)或[跨平台 CI](../.github/workflows/ci.yml)。两个自托管选项默认关闭，仓库所有者在受保护的 main 上可按在线情况分别选择 Mac 和 Linux。Mac 依次执行 Apple 检查和 Windows 交叉构建，Linux 负责桌面界面测试。不要批准来源不明的工作流使用自托管设备。跨任务传递的临时附件保留 1 天。账号模块使用本地测试服务和共享协议向量。

完整 Mac 回归运行 `./scripts/run-all-checks.sh`。在专用环境中运行，使用临时数据、独立预览标识、命名测试剪贴板和合成输入。不能授予真实权限时保留受限记录。补充检查覆盖下表。

| 范围 | 脚本 |
| --- | --- |
| 工作台与生命周期 | `scripts/run-app-checks.sh`、`scripts/run-connection-entry-checks.sh`、`scripts/run-connection-recovery-checks.sh`、`scripts/run-connection-startup-checks.sh`、`scripts/run-capture-lifecycle-checks.sh`、`scripts/run-host-power-checks.sh`、`scripts/run-multi-session-checks.sh`、`scripts/run-session-termination-checks.sh` |
| 权限、输入与会话工具 | `scripts/run-permission-checks.sh`、`scripts/run-permission-next-step-checks.sh`、`scripts/run-caps-lock-checks.sh`、`scripts/run-input-checks.sh`、`scripts/run-remote-desktop-actions-checks.sh`、`scripts/run-session-tools-checks.sh`、`scripts/run-session-effects-checks.sh`、`scripts/run-unlock-checks.sh`、`scripts/run-text-typing-checks.sh` |
| 视频、光标与媒体 | `scripts/run-video-checks.sh`、`scripts/run-session-quality-checks.sh`、`scripts/run-cursor-checks.sh`、`scripts/run-privacy-cursor-checks.sh`、`scripts/run-media-transport-checks.sh`、`scripts/run-media-session-checks.sh`、`scripts/run-media-blackhole-checks.sh`、`scripts/run-media-impairment-checks.sh` |
| 文件、映射、诊断、凭据与更新 | `scripts/run-file-result-checks.sh`、`scripts/run-session-data-checks.sh`、`scripts/run-port-mapping-checks.sh`、`scripts/run-traffic-checks.sh`、`scripts/run-log-checks.sh`、`scripts/run-credential-checks.sh`、`scripts/run-update-checks.sh`、`scripts/run-update-controller-checks.sh` |
| 中继与证书 | `scripts/run-relay-server-checks.sh`、`scripts/run-relay-certificate-checks.sh`、`scripts/run-relay-connection-checks.sh`、`scripts/run-relay-client-checks.sh`。客户端检查支持 `--udp-blocked`、`--ipv6-udp`、`--private-udp-port`、`--mixed`、`--mixed-blocked`。 |
| 工具与依赖 | `python3 -m unittest discover -s scripts/tests -p 'test_*.py' -v`。 `python3 scripts/check-cargo-lock-age.py` 检查 `windows/Cargo.lock` 中注册表版本的默认七天冷却期，需要访问注册表元数据。 `scripts/check-update-tool.py`、`scripts/check-relay-docker.py` 和 `scripts/check-cert-pin.sh` 的用法见上文。 |

涉及网络、权限、硬件媒体、安装和升级的交付记录要写明系统、架构、连接方向、包与提交。按实际运行环境记录静态检查、合成测试、本机回环、Wine、虚拟机、模拟器或物理真机。

## 本地发布与手动备用工作流

发布以[本机签名、核验和直接上传 GitHub Releases](local-release.md)为主。下面是保留的手动备用工作流。请勿与本地发布同时运行。

仅在 main 显式启动 [Build verified public candidate](../.github/workflows/release.yml)。首次选 all，以后 auto 按各端上次稳定附件对应提交选端。版本基值保留 0.8.0 和 25，分配下限为已在本地使用的 0.8.8 和 276。包含草稿和预发布的全部三段数字标签占号。失败后仅原运行可重用其尚未公开的标签，保留标签供追溯。正式构建沿用已有签名，macOS 保持 Universal，自签名身份与更新验签公钥独立。

候选仅生成预发布草稿。核对运行摘要中的 QuietDesk-candidate.json 摘要、源码、安装包、更新清单和中继离线镜像。沿用清单指向原稳定附件，不复制旧包。完整历史和手工归档的公开边界检查需要非浅克隆的干净检出。中继构建只使用 relay 目录，离线镜像逐架构加载并核对二进制版本。评审前不得把草稿直接转为 latest。

候选构建需提供既有 macOS 签名身份及匹配的 QUIETDESK_SIGNING_LEAF_SHA1、Android 签名密钥及 QUIETDESK_ANDROID_SIGNING_CERT_SHA256 和更新私钥。缺失时停止候选构建。日常 CI 仅使用临时身份。通过受保护的 public-release 环境人工确认版本标签和构建摘要后，[手动预发布](../.github/workflows/promote.yml) 会重新核对原始附件、标签提交和稳定基线。预发布保留双架构离线附件。转为正式版后，[镜像同步工作流](local-release.md#中继镜像同步)会将已验签的离线镜像发布到 GHCR。
