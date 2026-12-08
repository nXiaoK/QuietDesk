# QuietDesk 开发与验证

在仓库根目录运行以下命令。macOS 14+ 使用 SwiftUI/AppKit。Windows 10/11 使用 Rust 与 Win32。iOS/iPadOS 17+ 使用 SwiftUI/UIKit，复用 Swift 协议核心。Android 10+（API 29）使用原生 Java View，通过 JNI 复用 Rust 协议核心。Linux 桌面客户端也复用 Rust 核心，在 Debian 系统上单独打包。各原生客户端按能力协商使用桌面协议。开发约束见 [AGENTS.md](../AGENTS.md)。

## 环境与代码入口

| 目标 | 入口与工具链 |
| --- | --- |
| macOS | [Package.swift](../Package.swift) 声明 Swift tools 5.9 与 macOS 14。应用在 [Sources/QuietDesk](../Sources/QuietDesk)，Swift 核心在 [Sources/QuietDeskCore](../Sources/QuietDeskCore)，需要 Xcode 的 Swift SDK、`xcrun`、Go 和 Python 3。 |
| Windows | [windows/Cargo.toml](../windows/Cargo.toml) 管理 `quietdesk-core`、Win32 `quietdesk-app`、`quietdesk-probe`、Windows 协助 SDK、Android JNI 和 Linux 客户端。Rust 版本由 [rust-toolchain.toml](../windows/rust-toolchain.toml) 固定。macOS 交叉构建需要 Rustup、Go 和脚本配置的 llvm-mingw、CMake、OpenSSL。 |
| iOS/iPadOS | [QuietDeskMobile.xcodeproj](../ios/QuietDeskMobile.xcodeproj/project.pbxproj) 使用本地 Swift Package，需要含 iPhoneOS 与 Simulator SDK 的完整 Xcode，以及 Go、Python 3。 |
| Android | [android/app](../android/app) 提供应用和资源，[android/rust-jni](../android/rust-jni) 提供原生桥。正式脚本使用 JDK 17、Android SDK platform/build-tools、NDK、Rustup、Go 与 Python 3，直接调用本地工具。 |
| Linux | 在与目标架构匹配的 Debian 系统安装桌面依赖，运行 `./scripts/build-linux-client.sh amd64` 或 `arm64`。默认在 `outputs/linux-client/` 生成桌面 DEB，设置 `QUIETDESK_LINUX_CLI_ONLY=1` 可构建仅命令行版本。[依赖与运行示例](../linux/README.md) |
| Go | [relay](../relay) 是 Linux 中继服务，[tailnet](../tailnet) 提供桌面内置节点与移动端进程内桥。各自的 `go.mod` 声明所需工具链。 |

## macOS Universal 应用、签名与安装包

```sh
python3 scripts/version.py current
./build-app.sh universal
xcrun lipo -archs dist/QuietDesk.app/Contents/MacOS/QuietDesk
xcrun lipo -archs dist/QuietDesk.app/Contents/Helpers/QuietDeskTailnet
xcrun lipo -archs dist/QuietDesk.app/Contents/Helpers/QuietDeskManagedMac
plutil -lint dist/QuietDesk.app/Contents/Info.plist
codesign --verify --deep --strict --verbose=2 dist/QuietDesk.app
./scripts/check-cert-pin.sh dist/QuietDesk.app
```

[build-app.sh](../build-app.sh) 也接受 `arm64`、`x86_64`。Universal 模式为 arm64 和 x86_64 分别构建主程序、内置组网辅助程序和受管 Mac 辅助程序，再将三个可执行文件各自合成 Universal。可通过 `QUIETDESK_BUILD_DIR` 和 `QUIETDESK_DIST_DIR` 隔离缓存与输出，缺省分别为 `.build/` 和 `dist/`。脚本生成 `local.quietdesk.app` 的 plist，版本从 [version.py](../scripts/version.py) 读取，干净工作树的有效 Git HEAD 会写入 `QuietDeskBuildRevision`。

[sign.sh](../scripts/sign.sh) 先签两个辅助程序，再签 App。优先使用 `SIGNING_IDENTITY` 或仓库外配置 `QUIETDESK_SIGNING_CONFIG`（缺省 `~/.config/QuietDesk/signing.env`），也可识别既有本机 QuietDesk/RDesk 自签名身份。缺少证书时使用 ad-hoc，可用 `QUIETDESK_ADHOC_SIGNING=1` 显式选择隔离构建。要求证书时运行 `./scripts/sign.sh dist/QuietDesk.app --require-cert`。Developer ID 分支使用 hardened runtime、时间戳和 App 的 `com.apple.security.automation.apple-events` 权限声明。签名前核对身份、有效期和私钥配对。升级后 TCC 是否沿用需要核对 bundle ID、指定要求与实际权限，签名校验通过只说明包的签名完整。

明确准备本机证书、安装信任或配置 CI 签名时，入口分别为 [setup-cert.sh](../scripts/setup-cert.sh)、[trust-cert.sh](../scripts/trust-cert.sh)、[export-ci-cert.sh](../scripts/export-ci-cert.sh)、[import-ci-cert.sh](../scripts/import-ci-cert.sh) 与 [cleanup-ci-cert.sh](../scripts/cleanup-ci-cert.sh)。导入 CI 证书前可先运行 `./scripts/import-ci-cert.sh --preflight`。证书私钥、P12、口令和签名私有配置留在仓库外。

```sh
python3 scripts/package-app.py
```

[package-app.py](../scripts/package-app.py) 读取已经签名的 App，要求打源码包时工作树干净。默认输出 macOS DMG、应用 ZIP、源码 ZIP 和 `SHA256SUMS-<版本>.txt` 到构建产物目录。源码 ZIP 按 Git 跟踪文件组装，包内 `version.json` 与应用版本、构建号一致。验收时检查两个切片的最低系统（可用 `xcrun vtool -show-build`）、plist 版本与架构、严格代码签名、`hdiutil verify`、两个 ZIP 的 `unzip -tq` 与清单的 `shasum -a 256 -c`。验更新归档时运行 `./scripts/run-update-checks.sh --validate-archive <应用ZIP> <参考App>`，传入 ZIP 和同一构建的 App 的绝对路径。

## Windows x64 / ARM64

```sh
(cd windows && cargo fmt --check && cargo test --locked -p quietdesk-core)
./scripts/build-windows.sh all
./scripts/run-windows-interop-checks.sh
```

- [build-windows.sh](../scripts/build-windows.sh) 接受 `all`、`x64`、`arm64`、`--build-only` 和 `--with-managed-service`。目标分别为 `x86_64-pc-windows-gnullvm` 与 `aarch64-pc-windows-gnullvm`。[windows-toolchain.sh](../scripts/windows-toolchain.sh) 在仓库根目录通过 `source` 加载，校验固定的 llvm-mingw 下载并配置各目标链接器，调用 [windows-cmake.sh](../scripts/windows-cmake.sh) 与 [windows-openssl-arm64.sh](../scripts/windows-openssl-arm64.sh)。交叉 Clippy 可在同一 shell 加载工具链后，从 `windows/` 运行 `cargo clippy --locked --target x86_64-pc-windows-gnullvm -p quietdesk-app -- -D warnings`，ARM64 改用对应目标。
- 打包模式检查 PE32+ GUI 与机器架构，通过对应 `objdump` 核对 DLL 导入白名单，验证本架构 ZIP，输出 `QuietDesk-<版本>-Windows-x64.zip` 和 `QuietDesk-<版本>-Windows-arm64.zip` 及校验清单。默认输出 `outputs/windows/`，可用 `QUIETDESK_WINDOWS_DIST_DIR` 和 `QUIETDESK_WINDOWS_TARGET_DIR` 隔离输出与 Cargo 缓存。`--build-only` 只编译。
- [run-windows-interop-checks.sh](../scripts/run-windows-interop-checks.sh) 在 macOS 上运行原生 Rust 与 Swift 的双向回环。传 `--rust-only` 可只运行前置 Rust 检查及 probe 构建。[run-windows-wine-checks.sh](../scripts/run-windows-wine-checks.sh) 需要 Docker，运行 x64 Win32 程序、隔离剪贴板、虚拟音频、GDI/GStreamer 桌面与会话。Wine 结果只覆盖该运行环境。
- 在具有 Inno Setup 6 的 Windows 上，从便携 ZIP 生成两架构的 `*-Setup.exe`，例如 `python scripts/package-windows-installer.py --dist-dir outputs/windows --arch all`。可用 `--version`、`--build` 和 `--iscc` 明确指定版本与编译器。脚本、[安装器](../windows/installer/QuietDesk.iss) 和 [CI](../.github/workflows/ci.yml) 覆盖生成、校验与 Windows runner 上的 x64 静默安装/卸载。ARM64 包需要 ARM64 Windows 实机验收。受管版的安装、升级和服务验证步骤见 [Windows 受管安装](windows-managed-installation.md)。

## iOS / iPadOS

```sh
./scripts/build-ios.sh all
```

[build-ios.sh](../scripts/build-ios.sh) 接受 `simulator`、`ipa`、`all`。模拟器生成 Debug App 并检查可执行文件和 plist，设备构建采用 arm64 Release 与关闭代码签名的 Xcode 选项。结果是 `outputs/ios/QuietDesk-<版本>-iOS-unsigned.ipa` 和 SHA-256 清单，使用 `QUIETDESK_IOS_BUILD_DIR`、`QUIETDESK_IOS_DIST_DIR` 可更换路径。脚本在模拟器和设备包里检查 `PlugIns/QuietDeskBroadcast.appex` 的 ReplayKit 入口、扩展标识与版本。设备构建还检查主程序和扩展的 arm64 架构、plist、归档完整性，以及 plist 更新公钥与 [update-feed.json](../Resources/update-feed.json) 的一致性。

签名 entitlement 审计会检查主应用和广播扩展的可读取签名中是否出现 Network Extension、multicast、App Groups 和推送条目。无签名 IPA 没有签名可供读取，因此这一步只能与项目签名配置、[Info.plist](../ios/Info.plist) 一起作静态核对。真机安装仍依赖用户所用重签渠道，要在真机使用系统屏幕广播，须为主应用和扩展配置同一可用 App Group，使两端的签名、描述文件及 `QuietDeskBroadcastGroup` 对应同一容器。重签后分别核验两者，并在设备上验证广播启动、停止及画面接收。[移动端广播步骤](mobile.md#iphone-与-ipad-共享屏幕)

## Android APK

```sh
./scripts/build-android.sh all
```

[android-toolchain.sh](../scripts/android-toolchain.sh) 由构建脚本加载。它解析或下载并校验 NDK r27c，配置 API 29 的 Clang 与 Rust 的 `aarch64-linux-android`、`x86_64-linux-android` 目标。用 `ANDROID_HOME` 指定 SDK，可用 `QUIETDESK_ANDROID_PLATFORM`、`QUIETDESK_ANDROID_BUILD_TOOLS` 固定已安装的 SDK 包。Java 与资源通过 `javac`、`aapt2`、`d8` 直接打包，`android/rust-jni` 生成 `libquietdesk_mobile_jni.so`，Go 另生成 `libquietdesk_tailnet.so`。

[build-android.sh](../scripts/build-android.sh) 接受 `all`、`arm64`、`x86_64`。默认 `all` 输出 arm64-v8a 专用包和含 arm64-v8a、x86_64 的 universal 包到 `outputs/android/`，可用 `QUIETDESK_ANDROID_WORK_DIR` 和 `QUIETDESK_ANDROID_DIST_DIR` 隔离。APK 压缩 `.so` 以符合应用内更新的 64 MiB 上限，Android 在安装时解压原生库。原生库使用 16 KB ELF 页对齐，打包后执行 `zipalign -c -P 16 4` 与 `apksigner verify --print-certs`。设备上加载原生库需要 16 KB 页设备或对应测试环境验证。

本地开发默认用工作目录内的开发密钥。配置发布签名时使用仓库外密钥库和 `QUIETDESK_ANDROID_KEYSTORE`、`QUIETDESK_ANDROID_KEYSTORE_PASS`、`QUIETDESK_ANDROID_KEY_ALIAS`，可用 `QUIETDESK_ANDROID_SIGNING_CERT_SHA256` 固定预期签名者。脚本在临时目录验证本次全部 APK 的对齐、签名和配置的指纹，全部通过后才替换输出目录里的 APK。跨版本升级需要同包名与系统接受的签名身份。安装和升级步骤见[移动端使用指南](mobile.md)。

## Go 中继和内置网络节点

```sh
go -C relay test ./...
go -C tailnet test -mod=readonly -tags ts_omit_logtail ./...
./scripts/build-relay.sh
```

[build-relay.sh](../scripts/build-relay.sh) 为 Linux amd64/arm64 生成控制服务二进制，再由 [package-relay.py](../scripts/package-relay.py) 归档二进制、服务配置和部署文件。产物目录由 `QUIETDESK_RELAY_DIST_DIR` 控制，缺省为 `outputs/relay/`。容器普通 TLS 与自签名路径分别运行 `python3 scripts/check-relay-docker.py` 和 `python3 scripts/check-relay-docker.py --self-signed`。部署与通道分别见 [中继服务](../relay/README.md) 和 [中继协议](relay-protocol.md)。

桌面端通过 [tailnet/main.go](../tailnet/main.go) 的 Go 子进程使用 [共享节点](../tailnet/internal/node)，Windows 的 helper 随程序构建。移动端通过 [tailnet/mobile](../tailnet/mobile) 调用同一节点。[build-tailnet-mobile.sh](../scripts/build-tailnet-mobile.sh) 接受下表的构建目标。

| 参数 | 产物 |
| --- | --- |
| `ios-sim` | arm64 + x86_64 的 `libquietdesk_tailnet.a` |
| `ios-device` | arm64 的 `libquietdesk_tailnet.a` |
| `android [all|arm64|x86_64]` | 各 ABI 的 16 KB 对齐 `libquietdesk_tailnet.so` |
| `macos <输出目录>` | 回环测试用 `libquietdesk_tailnet.dylib` |

## 账号服务与客户端内核

[server/](../server) 包含 Go HTTPS 服务、SQLite 模式、管理后台和隔离部署夹具。[account/wire](../account/wire) 定义共用线格式，[account/kernel](../account/kernel) 实现登录、目录、账号线路和 QDAX。Mac 和 Windows 使用 `QuietDeskTailnet --account` 子进程。Linux 的 DEB 将同一 Go 入口安装为 `/usr/lib/quietdesk/quietdesk-account-bridge`。移动端在现有 Go 动态库或静态库中调用 `qd_account_*`。构建设置 `QUIETDESK_ACCOUNT_SERVER` 可填写默认 HTTPS 地址，空值保留首次配置流程。 [账号线格式](account/03-wire-formats.md) · [服务 API](account/04-server-api.md) · [部署和打包](../server/README.md)

```sh
./scripts/build-server.sh
./scripts/run-account-go-checks.sh
./scripts/run-account-headscale-checks.sh --connectivity
./scripts/run-account-exchange-checks.sh
./scripts/run-account-app-checks.sh
./scripts/run-account-interop-checks.sh
python3 scripts/check-server-docker.py
```

Headscale 检查使用固定版本，默认按发行校验值核验下载。已有核验过的本地二进制可通过 `QUIETDESK_HEADSCALE_BIN` 指定。互通检查使用短期测试账号、独立数据目录与回环服务。正式环境的权限、存储、部署和公网线路另行验收。

### 运维构建与检查

- Headscale 有默认 API 检查及 `--connectivity`、`--grants`、`--personal`、`--migrate`、`--capacity` 五项专项检查。可在一次调用中列出多项，由脚本依次运行。`--prepare` 仅准备环境，单独调用。中继客户端另有 `--ticket` 和 `--build-only`，真实票据和旧接入码场景均纳入回归。
- 发布源码的版本与构建号应在干净检出中核对。账号服务构建后运行 `python3 scripts/package-server.py outputs/server`，再校验 Linux 两种架构的清单与 SHA-256。检查服务器与中继的 Docker 部署时使用独立项目名和数据卷。
- 压测运行在隔离服务和专用数据库中。复测保留命令、运行时、配置、端到端延迟与过程日志，在输出记录中区分真实 Headscale、假节点和四端原生夹具。

企业部署可按需配置[组织与设备](account/12-organizations.md)、[OIDC 网页登录](guides/enterprise-oidc.md)和[外部系统集成](guides/integrations.md)。

## 更新签名与发布

系统代码签名、安装包校验与更新清单验签分别检查平台签名身份、下载字节和更新元数据。[QuietDeskUpdateTool](../Sources/QuietDeskUpdateTool/main.swift) 用 Ed25519 签发更新清单，并用版本、构建号、包大小和 SHA-256 等元数据核对归档。四个平台的签名上下文各自独立。

| 目标 | 生成与复验 | 清单 |
| --- | --- | --- |
| macOS | `sign` / `verify`，输入 `--app` 和 `--archive` | `QuietDesk-update.json` |
| Windows | `sign-windows` / `verify-windows`，按架构输入便携 ZIP 与安装程序 | `QuietDesk-windows-update.json` |
| iOS | `sign-ios` / `verify-ios`，输入 `--ipa` | `QuietDesk-ios-update.json` |
| Android | `sign-android` / `verify-android`，按 APK 变体输入归档 | `QuietDesk-android-update.json` |

macOS 发布会读取上一份已验签的 macOS 清单，以其指向的 Universal ZIP 为基准生成补丁。只有补丁比完整 ZIP 小，且实际还原的应用通过逐文件比对和代码签名校验时，发布流程才会上传补丁并将其写入清单的可选 `delta` 字段。完整 ZIP 仍写入 `archive`，旧客户端可以继续使用。

生成命令用 `--out` 写清单，复验命令用 `--manifest` 读取。[release.yml](../.github/workflows/release.yml) 提供各平台的完整参数。[configure-update-feed.py](../scripts/configure-update-feed.py) 管理发布源配置，公钥以 [Resources/update-feed.json](../Resources/update-feed.json) 为准。维护者可用 `QuietDeskUpdateTool generate-key --out <仓库外私钥路径>` 生成密钥。私钥以 `0600` 写到指定文件，命令仅输出公钥对象。发布通过私有环境变量 `QUIETDESK_UPDATE_SIGNING_KEY` 提供密钥内容，用 `QuietDeskUpdateTool check-key --config Resources/update-feed.json` 核对匹配。轮换时先让客户端通过原信任链获得含新公钥的版本，再用新私钥签名。独立测试使用临时密钥。

```sh
swift build --product QuietDeskUpdateTool
python3 scripts/check-update-tool.py \
  --tool "$(swift build --show-bin-path)/QuietDeskUpdateTool" \
  --work "$(mktemp -d)"
```

[ci.yml](../.github/workflows/ci.yml) 由 GitHub Actions 手动触发，跑桌面与中继检查、Windows 交叉和安装包检查。[release.yml](../.github/workflows/release.yml) 在 `main` 推送及其手动发布入口处理版本、macOS、Windows、iOS、Android、Linux、账号服务和中继这七个发布目标。工作流按变更范围选择要构建的目标，并校验沿用的客户端清单。Linux 桌面 DEB 在 Ubuntu 24.04 的 amd64 与 arm64 运行器上构建，没有应用内更新清单。中继 Docker 检查与镜像分别见 [relay-docker.yml](../.github/workflows/relay-docker.yml)、[relay-image.yml](../.github/workflows/relay-image.yml)。本地可用 `python3 scripts/version.py current` 检查版本，远端触发与发布权限以 [AGENTS.md](../AGENTS.md) 和本次任务范围为准。

### Native macOS Actions runner

1. In the public repository, open **Settings → Actions → General** and select **Require approval for all external contributors**. Review workflow and script changes before approving any fork run.
2. Use a dedicated standard macOS account on the Apple Silicon Mac. Confirm that Xcode and the iOS SDKs are ready and that Git, Python 3, Rustup, and GitHub CLI are on the runner account's PATH. Download the current macOS ARM64 runner through **Settings → Actions → Runners**. Add `--name quietdesk-mac-1 --labels quietdesk-mac-1` to the generated configuration command. Keep the default platform labels and give each runner instance a unique name and matching label.
3. Store a fine-grained GitHub token scoped to this repository with **Administration: Read** as the Actions secret `QUIETDESK_RUNNER_READ_TOKEN`. The router uses it to read the fork approval policy and runner availability. Run the agent with `./run.sh` or install its per-user service from the runner account.
4. To enable local Android packaging, add the `quietdesk-android` label once the account can use JDK 21, Android platform `android-37.0`, and Build Tools `36.0.0`. Add `quietdesk-macos-signing` only after the release identity can sign and verify under that account with its existing trust configuration.

From the **CI** workflow page, select **Run workflow** to start checks. Only `main` pushes and manual `main` runs can select a local runner. The router assigns one job per idle, compatible instance per parallel batch. Remaining jobs keep their existing hosted images or, for a configured Windows signer, its existing runner. The publishing job checks availability again after packaging. Remove the status secret to route future runs to the hosted defaults. If a disconnected runner or another workflow takes the selected slot and the job stays queued, cancel the run and use **Re-run all jobs** to refresh the selection.

## 检查入口

[run-all-checks.sh](../scripts/run-all-checks.sh) 在 macOS 上运行 Python、Go Tailnet、Swift `QuietDeskChecks`、独立应用与媒体检查，并执行中继服务、认证和多种回环线路组合。需要隔离目录时设置 `QUIETDESK_CHECK_BUILD_DIR`。可按改动范围单独运行以下检查，脚本路径均相对仓库根目录。

| 范围 | 脚本 |
| --- | --- |
| 工作台与生命周期 | `scripts/run-app-checks.sh`、`scripts/run-connection-entry-checks.sh`、`scripts/run-connection-recovery-checks.sh`、`scripts/run-connection-startup-checks.sh`、`scripts/run-capture-lifecycle-checks.sh`、`scripts/run-host-power-checks.sh`、`scripts/run-multi-session-checks.sh`、`scripts/run-session-termination-checks.sh` |
| 权限、输入与会话工具 | `scripts/run-permission-checks.sh`、`scripts/run-permission-next-step-checks.sh`、`scripts/run-caps-lock-checks.sh`、`scripts/run-input-checks.sh`、`scripts/run-remote-desktop-actions-checks.sh`、`scripts/run-session-tools-checks.sh`、`scripts/run-session-effects-checks.sh`、`scripts/run-unlock-checks.sh`、`scripts/run-text-typing-checks.sh` |
| 视频、光标与媒体 | `scripts/run-video-checks.sh`、`scripts/run-session-quality-checks.sh`、`scripts/run-cursor-checks.sh`、`scripts/run-privacy-cursor-checks.sh`、`scripts/run-media-transport-checks.sh`、`scripts/run-media-session-checks.sh`、`scripts/run-media-blackhole-checks.sh`、`scripts/run-media-impairment-checks.sh` |
| 文件、映射、诊断、凭据与更新 | `scripts/run-file-result-checks.sh`、`scripts/run-session-data-checks.sh`、`scripts/run-port-mapping-checks.sh`、`scripts/run-traffic-checks.sh`、`scripts/run-log-checks.sh`、`scripts/run-credential-checks.sh`、`scripts/run-update-checks.sh`、`scripts/run-update-controller-checks.sh` |
| 中继与证书 | `scripts/run-relay-server-checks.sh`、`scripts/run-relay-certificate-checks.sh`、`scripts/run-relay-connection-checks.sh`、`scripts/run-relay-client-checks.sh`。客户端检查支持 `--udp-blocked`、`--ipv6-udp`、`--private-udp-port`、`--mixed`、`--mixed-blocked`。 |
| 独立运行 | `scripts/run-connection-approval-checks.sh` 构建 Swift 审批专项，使用临时凭据和回环。 `scripts/run-mobile-interop-checks.sh` 构建并运行 Swift、Rust JNI 与 Go 的 macOS 测试夹具，接受 `--build-only` 或 `--run-only`。Windows 互通与 Wine 也在全量脚本之外。 |
| 工具与依赖 | `python3 -m unittest discover -s scripts/tests -p 'test_*.py' -v`。 `python3 scripts/check-cargo-lock-age.py` 检查 `windows/Cargo.lock` 中注册表版本的默认七天冷却期，需要访问注册表元数据。 `scripts/check-update-tool.py`、`scripts/check-relay-docker.py` 和 `scripts/check-cert-pin.sh` 的用法见上文。 |

涉及网络、权限、硬件媒体、安装和升级的交付记录要写明系统、架构、连接方向、包与提交。按实际运行环境记录静态检查、合成测试、本机回环、Wine、虚拟机、模拟器或物理真机。
