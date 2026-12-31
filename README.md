# QuietDesk

[English](README.en.md) · [下载与校验文件](https://github.com/nXiaoK/QuietDesk/releases) · [第一次连接](docs/usage.md)

QuietDesk 用来远程操作自己的电脑、用 9 位设备 ID 协助他人，以及在设备之间传文件。局域网内可以直接配对，无需账号。跨网连接优先尝试直连和自有中继。你也可以向社区提供闲置中继带宽，赚取以后远控时能用的流量。

本仓库包含五端客户端、共享协议、账号客户端与辅助程序、独立中继。构建无需访问官方服务仓库。使用 [GitHub Actions 手动打包与发布](docs/actions-release.md)。另见[开发与构建](docs/development.md)、[本地预览](docs/local-package.md)和[贡献者](AUTHORS.md)。

![设备页支持输入设备 ID、邀请链接或地址，也可从附近设备发起连接](docs/images/workspace-devices.png)

## 升级前请确认

新版账号功能只连接 [QuietDesk 官方服务](https://desk.xiaok.eu.org)。使用过其他账号服务的用户，请先保留[原版安装包](https://github.com/nXiaoK/QuietDesk/releases)和本机资料。升级会隔离旧账号并要求重新登录。旧设备 ID、账本和节点归属不会自动迁移。局域网、连接历史与本机中继仍可用。[查看升级影响](docs/account.md#登录账号)

## 选安装包

| 设备 | 下载项 | 可以做什么 |
| --- | --- | --- |
| macOS 14+，Apple 芯片和 Intel | Universal DMG 或 ZIP | 主控、共享桌面、共享单个应用、演示和传文件 |
| [Windows 10 / 11](docs/windows.md) | x64 或 ARM64 安装程序、便携 ZIP | 主控、共享、文件传输。工作台需要 WebView2 |
| [Linux](linux/README.md) | amd64 或 arm64 的 `quietdesk-client` DEB | 主控、X11 或 Wayland 现场共享、X11 无人值守 |
| [iOS / iPadOS 17+](docs/mobile.md) | 需自行签名的 IPA | 主控、通过系统广播提供只读协助、后置摄像头 |
| [Android 10+](docs/mobile.md) | arm64-v8a 或含 x86_64 的通用 APK | 主控、经系统授权共享屏幕和控制、后置摄像头 |
| 临时求助 | [独立协助](docs/usage.md#无账号临时协助)的 Mac 公证包或 Windows 签名 ZIP，以该次发布的实际附件为准 | 核对技术员，选择共享范围，随时结束 |

## 开始连接

1. 在被控设备打开「本机共享」，允许屏幕采集。只需看画面时，可以保持远程控制关闭。
2. 在主控端「设备」填入对方地址和端口，如 `192.0.2.15:5908`，或使用对方发来的 `quietdesk://` 邀请。手机也可当面扫码。请把示例地址换成共享端实际显示的地址。
3. 协助他人时，在同一账号服务登录各自的账号，输入对方的 9 位设备 ID，按共享端设置完成验证和现场确认。[账号与授权](docs/account.md)
4. 连接后查看顶栏线路。用扬声器控制远端声音，打开右侧工具抽屉处理聊天、文件、截图和外设。手机点「操作」打开会话面板。[会话工具](docs/guides/desktop-tools.md)

## 流量与节点

直连不消费互助余额，自有节点自用也不获得奖励。社区中继按双方确认的成功转发量 1∶1 记账。平台线路另看平台日配额。**公开节点、允许互助消费、允许大流量任务使用计费线路是三项独立选择。**

已有独立中继时，桌面打开「设置与账号 → 自建中继 → 添加中继」，手机打开「我的 → 自建中继」。无需登录。本机节点的接入码不上传到账号服务，也不会自动加入互助或产生平台费用。[设置和连接](docs/relay.md#自建中继)

需要账号管理的节点时，在桌面「流量与节点」或网页「节点与广场」添加节点，复制一次性部署命令，在节点主机运行。通过探测后可保持仅自用，也可设置限制并申请公开。收藏和地区偏好会影响选路，节点不可用时仍可选其他健康线路。[选路与计费](docs/relay.md) · [中继部署](relay/README.md)

| 桌面文件中心 | 移动端互助 |
| --- | --- |
| <img src="docs/images/workspace-files.png" width="650" alt="双栏文件中心显示目标、计费提示和进行中的传输"> | <img src="docs/images/ios-balance.png" width="205" alt="iOS 余额、日配额和二次确认阈值"> |

以上截图来自隔离预览，设备、文件和账单均为示例。

## 深入使用

- [桌面工作台](docs/desktop-workspace.md) · [手机和平板](docs/mobile.md) · [权限与安全](docs/security.md)
- [匿名诊断](docs/client-diagnostics.md) · [画质与链路排查](docs/performance-diagnostics.md)
- [开发与构建](docs/development.md) · [协议](protocol/README.md) · [MIT 许可证](LICENSE)
