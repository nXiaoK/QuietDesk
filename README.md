# QuietDesk

[English](README.en.md) · [下载 QuietDesk](https://github.com/nXiaoK/QuietDesk/releases) · [使用指南](docs/usage.md)

QuietDesk 是原生跨平台远程桌面。Mac、Windows、Linux 和 Android 可以控制或共享桌面。iPhone、iPad 可作主控，也可在临时协助中经本人批准共享屏幕供观看。Mac 还支持通过浏览器配对观看和控制。局域网可直接连接，跨网可使用内置 Tailscale、Headscale 或自托管中继，具体取决于两端支持的线路。

<p align="center">
  <img src="docs/images/macos-devices.png" width="980" alt="QuietDesk macOS 主窗口，显示设备列表、设备详情、快捷操作和合成线路评估">
</p>

## 界面预览

所有截图均使用合成演示数据。移动端连接的是回环测试主机。

| macOS · 本机共享 | macOS · 网络与线路 |
| --- | --- |
| <img src="docs/images/macos-sharing.png" width="420" alt="本机地址、隐藏的配对码、连接二维码按钮与后台设置入口"> | <img src="docs/images/macos-network.png" width="420" alt="同时在线的官方 Tailscale 和自建 Headscale，以及中继、端口映射与线路实测入口"> |

| iOS · 操作面板 | iOS · 电脑键盘 |
| --- | --- |
| <img src="docs/images/ios-operations.png" width="240" alt="黑底远程画面、底部工具栏和窗内操作面板"> | <img src="docs/images/ios-keyboard.png" width="240" alt="双页电脑键盘的字母页及组合键模式开关"> |

| Android · 横屏指针控制 | Android · 系统快捷操作 |
| --- | --- |
| <img src="docs/images/android-landscape.png" width="480" alt="横屏画面、右侧工具栏、鼠标键和滚轮"> | <img src="docs/images/android-system-actions.png" width="210" alt="连接到演示主机时显示的锁定桌面、重启和关机操作"> |

## 平台与下载

先查看发行说明里对应平台的下载项。分平台发布时，未更新的平台会沿用先前版本。Linux 桌面包在 Ubuntu 24.04 上构建，其他发行版可从源码构建。[GitHub Releases](https://github.com/nXiaoK/QuietDesk/releases)

| 平台 | 角色 | 下载与安装 |
| --- | --- | --- |
| macOS 14+ · Apple 芯片与 Intel | 主控、被控 | Universal `-macOS-universal.dmg` 或 `-macOS-universal.zip`，把 QuietDesk 放入「应用程序」 |
| Windows 10 / 11 · x64 与 ARM64 | 主控、被控 | 原生 Rust / Win32，选对应架构的 `-Setup.exe` 或便携 ZIP。[Windows 指南](docs/windows.md) |
| Linux · Debian 系 amd64 / arm64 | 主控、有人值守的 X11 / Wayland 共享、无人值守的 X11 共享 | 下载对应架构的 `.deb`（Ubuntu 24.04），或从源码构建。[Linux 指南](linux/README.md) |
| iOS / iPadOS 17.0+ | 主控、临时协助只读共享 | 重签并安装 `-iOS-unsigned.ipa`。使用系统屏幕广播时，主应用和广播扩展须签入同一可用 App Group。[移动端指南](docs/mobile.md) |
| Android 10 / API 29+ | 主控、免 Root 被控 | 签名 `-Android-arm64-v8a.apk` 或包含 arm64-v8a、x86_64 的 `-Android-universal.apk`，支持应用内验签更新。[移动端指南](docs/mobile.md) |

macOS、Windows、iOS 和 Android 用 Ed25519 验证各自的发布清单。iOS 在应用内查验清单，IPA 由所选安装工具安装。[更新安全](docs/security.md#应用内更新)

## 快速开始

1. 在被控设备打开「本机共享」并开启共享。Mac 需要屏幕录制权限，远端键鼠另需辅助功能。Android 需要确认本次屏幕采集，允许远端控制时还需实际启用无障碍服务。[权限说明](docs/usage.md#permissions)
2. 两端在同一局域网时，在主控端新建连接，填写被控端地址、共享端口（Mac、Windows 和 Android 默认 `5908`，Linux 默认 `9999`）和配对码。也可粘贴 `quietdesk://` 邀请，或用 iOS / Android 的 QuietDesk 扫描被控端本地生成的连接二维码。
3. 用移动端连接支持审批的 Mac、Windows 或 Android 时，可以留空配对码。Android 被控端需先设置配对码并开启共享，再通过局域网或组网地址请求审批。比对两端显示的校验数字，在被控端选择同意并信任，再在手机或平板上确认。此后可使用该设备的独立授权连接。[连接审批](docs/security.md#连接审批与设备信任)

两端登录同一 QuietDesk 账号服务后，可从「我的设备」连接同账号设备，也可用「通过设备 ID 连接」输入对方的设备 ID 与验证码或固定密码。[设备 ID、验证与信任](docs/account.md#通过设备-id-连接)

可在个人中心开启两步验证、管理新设备批准及退出网页会话。Mac、Windows 和 Android 被控端还可管理跨账号来访名单和提交举报。[账号安全与设备批准](docs/account.md#账号安全与设备批准) · [来访名单与举报](docs/account.md#来访名单与举报)

## 连接线路

- **局域网直连。** Mac 可通过 Bonjour 广播共享，Mac、Windows、iOS 和 Android 可发现这类设备。支持的控制端可为已保存设备发送 Wake-on-LAN 唤醒包。[发现、直连与唤醒](docs/usage.md#发现直连与唤醒)
- **QuietDesk 账号。** 从「我的设备」连接同账号设备，应用会自动尝试可用的局域网、个人线路、公共网络和平台中继。可为账号添加个人 Headscale 和官方 Tailscale。跨账号设备 ID 会话使用部署者提供的临时公共网络授权或平台中继。[个人线路](docs/account.md#个人线路) · [服务部署](server/README.md)
- **Tailscale 和 Headscale。** Mac、Windows、iOS 和 Android 内置两个可同时在线的节点。使用 `tailscale:100.x.y.z` 或 `headscale:100.x.y.z`，QuietDesk 根据对端可见性选择网络，界面显示可取得的 P2P 或 DERP 路径状态。[双网指南](docs/tailscale.md)
- **自托管中继。** Mac、Windows、iOS / iPadOS 和 Android 可作为主控通过自托管节点连接。Windows 支持手动连接，并可在账号同步节点上登记本机共享。支持的组合可尝试 QDP1 UDP 打洞，Mac 可测量、比较并保存线路质量。[同步节点](docs/relay.md#账号同步的自托管中继) · [节点部署](relay/README.md)
- **TCP 端口映射。** Mac、Windows、iOS 和 Android 可通过本机回环端口访问远端批准的 TCP 服务。同账号映射支持共享中的 Mac、Windows 和 Android。[端口映射](docs/usage.md#tcp-端口映射)

## 会话功能

- **画面和声音。** 优先使用加密 UDP，支持 Cauchy RS 自适应纠错、发送积压刹车和 TCP 回退。H.264 作为兼容编码，支持的组合可使用 HEVC、HEVC 4:4:4 或经过两端能力探测的 AV1。Mac 对 Mac 的设置上限为 240 fps、100 Mbps，实际表现取决于两端硬件、屏幕和线路。支持时可限制编码到视口像素尺寸、精修静止画面、切换远端显示器，并回放 48 kHz Opus 系统音频。Windows 对 Windows 的音频端点布局匹配时可使用 5.1 或 7.1 环绕声。
- **控制与文件。** 首连协商独立光标，支持仅观看锁定、按需拉取剪贴板文字／图片、经接收端逐次确认的分片文件传输，以及按被控端能力使用模拟键入。iOS / iPadOS 与 Android 可在会话中请求锁屏、重启或关机，具体选项取决于被控端能力。[完整使用指南](docs/usage.md) · [安全模型](docs/security.md)
- **触控与实体键鼠。** 手机和平板使用无顶栏黑底画面、竖屏底栏或横屏右栏，以及窗内操作面板。可在屏幕触控与鼠标指针之间切换，使用输入法、双页电脑键盘和组合键。iPadOS 与 Android 支持外接键鼠，系统和对端允许时可锁定相对鼠标。[移动端操作](docs/mobile.md#远控会话)

## 指南

- [完整使用指南](docs/usage.md) · [Windows](docs/windows.md) · [Linux](linux/README.md) · [iOS / iPadOS 与 Android](docs/mobile.md) · [浏览器控制与电视观看](docs/guides/browser-access.md)
- [账号与设备 ID](docs/account.md) · [Tailscale / Headscale](docs/tailscale.md) · [平台与自托管中继](docs/relay.md) · [节点部署](relay/README.md) · [安全与隐私](docs/security.md)
- [开发文档](docs/development.md) · [MIT 许可证](LICENSE)
