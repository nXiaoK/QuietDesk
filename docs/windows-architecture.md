# Windows 客户端架构

[使用指南](windows.md) · [共享工作台](desktop-workspace.md) · [开机无人值守](windows-native-unattended.md) · [构建](development.md#windows-x64--arm64)

Windows x64 与 ARM64 共用 Rust 宿主、Tauri 工作台和 Win32 原生会话窗口。账号身份、DPAPI 保护的凭据、设备记录、授权决定和传输队列由宿主管理。关闭工作台后，可以从托盘重新打开它。活动会话和共享状态由宿主继续维护。

## 请求、事件与窗口

1. [宿主](../windows/app/src/win/ui/desktop.rs)启动工作台子进程，以匿名管道传递有长度限制的消息。正式构建嵌入工作台可执行文件和 WebView2 加载器。工作台无需开放本机 HTTP 端口。
2. 读写线程负责分帧和有界排队。[收件队列](../windows/app/src/native_inbox.rs)唤醒 Win32 窗口线程，由它核对请求身份和当前状态，再调用[对应的功能](../windows/app/src/win/ui/desktop/panels)。设备、邀请、文件和授权操作都须重新检查目标，失效操作不得落到当前选择的另一台设备上。
3. [领域协议](../desktop/protocol)定义请求、结果和事件。[React 界面](../desktop/src/App.tsx)按事件更新设备、来访者、会话、文件进度和流量。表单错误保留输入，失效的选择需刷新，用户主动返回时只退出当前层。
4. [托盘](../windows/app/src/win/tray.rs)和[后台窗口](../windows/app/src/win/ui/shell.rs)引用同一模型。停止共享、断开访客和退出是不同操作。桌面锁定、控制权变化和连接结束会使已有授权重新接受检查。

## 从请求到画面

| 阶段 | 边界与代码 |
| --- | --- |
| 识别目标 | [连接入口](../windows/app/src/win/ui/desktop/panels/launcher.rs)解析 ID、邀请和地址，账号身份交给[账号桥](../windows/app/src/win/account_helper.rs)。地址相同的设备仍需核对标识与凭据范围。 |
| 选路 | [账号路径](../windows/app/src/win/account_routes.rs)和[节点适配](../windows/app/src/win/account_synced_relay.rs)使用账号内核提供的候选和真实预算。文件和 TCP 映射需另行验证用途、目标、节点和确认版本。 |
| 共享 | [监听与批准](../windows/app/src/win/app/host/mod.rs)决定可用范围。[采集线程](../windows/app/src/win/pipeline/worker.rs)管理 DXGI 和 D3D11，区分静止桌面、切屏和目标丢失。[编码器](../windows/app/src/win/pipeline/encode.rs)按实测能力选择，失败时仅可回到仍有效的目标。 |
| 主控 | [连接线程](../windows/app/src/win/app/viewer/mod.rs)与[解码](../windows/app/src/win/app/viewer/decoder.rs)通过[有界帧队列](../windows/app/src/playback.rs)隔离。帧与确认绑定当前媒体代次，只有已提交的流可替换画面。重连时过期回执不得恢复已结束的会话。 |
| 显示和操作 | [顶栏](../windows/app/src/win/canvas/chrome.rs)在窗口和全屏共用布局。安全、当前线路、RTT、费用和媒体状态由会话驱动。未测得的指标不显示为健康。[工具抽屉](../windows/app/src/win/canvas/drawer.rs)和[画板](../windows/app/src/win/canvas/ink.rs)依据权限开放，并在会话变化时清理陈旧输入。 |
| 恢复 | [运行时](../windows/app/src/session_runtime.rs)与[重连策略](../windows/core/src/reliability.rs)区分可重试的网络错误、明确拒绝及用户取消。退出控制、失去焦点和切换会话时要释放按键状态。 |

### 主控端的 GPU 显示

交互会话在新流的首个关键帧上尝试 [D3D11 解码与显示](../windows/app/src/win/gpu_viewer.rs)。普通 BT.709 NV12 可从解码器的纹理数组直接转入 GPU 上的 BGRA 纹理，Direct2D 与视频处理器使用同一设备。已显示、正在绘制和等待发布的纹理各自保留引用。重绘、光标与标注仍走原窗口逻辑。截图和桌面预览只在原有条件允许时回读。

Main10 PQ、Display P3、旧协议及不支持该转换的设备保留兼容管线。开流失败时用原关键帧重试，播放中的设备失败会请求恢复并在当前连接停用 GPU 路径。可在启动前设置进程环境变量 `QUIETDESK_DISABLE_GPU_VIEWER=1` 做同机对照，退出并移除变量即可恢复自动选择。日志需要同时出现 `D3D11 decoded opening` 和 `DXGI presentation target` 才能确认两段都已初始化。绘制耗时统计只覆盖 CPU 调用和提交。

在有物理 GPU 的隔离 Windows 桌面，可在 `windows` 目录执行 `cargo test --locked -p quietdesk-app --lib gpu_decoder_preserves -- --ignored` 检查合成视频的颜色、在途纹理复用与读回。另需实际检查缩放、跨屏、全屏、设备丢失及重新连接。

只有解码能力的测试机也能验证同一窗口内的两次显示、清屏和输入授权。下面的 PowerShell 命令限独立测试桌面使用。合成样本由 320×192 的 8 位 YUV 4:2:0 单色帧编码而成，亮度分别为 32 和 208，两个色度分量均为 128。它们仅链接到测试程序。

```powershell
$env:QUIETDESK_WINDOWS_APP_ID = "QuietDesk.ViewerPreview.Checks"
$env:QUIETDESK_ISOLATED_DESKTOP_CHECK = "1"
cargo test --locked -p quietdesk-app --lib direct2d_preencoded -- --ignored --nocapture
```

每次绘制后检查 `texture` 和 `dxgi`。两项都为 `true` 才能确认硬件纹理链路。兼容回退也需通过像素、清屏和旧授权失效断言。使用 `direct2d_requires_two_successful_pictures` 过滤器可另外检查本机 Media Foundation 编码器实时生成关键帧的场景。

## 进程与权限

- 常规程序操作当前交互桌面。登录服务使用独立安装路径检查、账号状态和日志。启用前检查[安装归属](../windows/app/src/unattended_install.rs)，操作时再次核对。锁屏、UAC 和快速用户切换的验证需记录是普通程序还是登录服务。
- 独立的 [QuietDesk Assist](../windows/app/src/bin/assist.rs) 通过[协助 SDK](../windows/assist-sdk)处理临时邀请。单窗口共享仅观看。过期邀请、身份变化或不匹配的会话不能沿用原授权。
- Windows、Linux 和 Android 复用 [Rust 协议核心](../windows/core)。媒体、控制、批量数据、文件和端口通道各自校验范围。跨端变更先验证能力缺失、拒绝、撤权和断开路径。

## 验收

1. 用 [Windows 互通脚本](../scripts/run-windows-interop-checks.sh) 检查 Rust 与 Swift 双向媒体、文件、设备 ID 和中继。网络模拟覆盖直连、UDP 不可用和取消。单元测试可独立验证队列、策略及布局。
2. 两个架构分别检查普通目标与嵌入工作台的编译、依赖和归档。安装包再检查原始程序字节、许可文件、升级和卸载。保留安装前用户的记录与密钥。
3. 在隔离 Windows 桌面检查多 DPI、显示器移除、硬编解码回退、切屏、输入释放与会话工具。分别记录虚拟显卡、ARM 上的 x64 兼容运行和物理显卡结果。登录窗口、音频及真实网络质量需要对应环境单独验证。
