# 性能诊断与线路质量

[会话操作](usage.md) · [连接报告](client-diagnostics.md) · [中继协议](relay-protocol.md)

## 先定位哪一段变慢

| 现象 | 最先核对 | 进一步取证 |
| --- | --- | --- |
| 已验证但一直没有画面 | 被控端是否允许采集，是否刚换屏、锁屏或切应用 | 比较连接完成、首帧、解码与画面提交时间 |
| 输入已到达，画面晚更新 | 远端实际响应和主控画面是否一致 | 对照采集唤醒、编码、队列积压、网络与绘制耗时 |
| 拖动窗口后线路切换 | 当前连接的线路卡、控制与媒体各走哪条路 | 检查打洞观测、已确认画面和恢复时间线 |
| 已用流量与实时速率不相符 | 时间范围、收发方向、自有节点和当前预留 | 对照[账单与双端结算](relay.md#读懂预留与结算)，速率采样不能当作账本 |
| 没有可比数据 | 是否在复现前已开启相应诊断、两端是否支持 | 标注未测量项目，不将缺失、暂停和采样不足写成零 |

打开会话顶栏的线路卡查看当前测量。卡片显示的 RTT 需要区分实际媒体路径与控制连接，切换过程中的候选测量不能代替已生效的路径。排查时固定目标、画质和同一组操作，再改变一项条件。

macOS 可以按连接记录应用阶段计时，也可在独立测速会话中比较几条线路。阶段计时用于定位编码、排队、交付和显示环节，线路测速比较实际建连与收到的媒体。Windows 的 [`host video stats`](../windows/app/src/win/video_stats.rs) 记录在 Win32 文本日志中，下面的 Python 工具读取 macOS 导出的诊断 JSONL。移动端可查看会话、节点验活或线路状态，物理设备的画面与网络仍需单独取证。

Windows 日志中，`target_fps` 是当前流的目标帧率，`wake_calls` 统计采集线程请求等待时间大于零且因超时返回的次数，包括命令队列等待和独占 DXGI 桌面复制等待。提前收到画面或光标通知不计入超时。`wake_late_avg_ms` 和 `wake_late_max_ms` 分别是实际等待超出请求时长的平均值和最大值（毫秒，无样本时为 `na`）。主控或被控会话期间，进程请求 1 ms 定时器精度，窗口最小化或隐藏时也会尝试保持，最后一个会话结束后释放。

独占 DXGI 采集在目标时刻等待下一帧，单次最多等待一个帧间隔且不超过 50 ms。硬件编码有待取输出时上限为 2 ms。超时不消耗帧配额，只有独立光标更新时至少间隔 2 ms 再试。因此静止时的 `capture_calls` 包含重试次数，不能用来推断实际帧率。隔离检查的 `QD_CADENCE` 汇总中，`coalesced_per_s` 是各统计窗口的 `dxgi_coalesced` 总和除以总秒数，`cpu_ms_per_s` 是可用的 `process_cpu_ms_per_s` 样本均值。

仅需回看一次 Mac 主控连接时，打开「会话与工具 → 统计与诊断」，在「连接诊断报告」点记录旁的「详情」。本机最多保留最近 100 条。报告支持按时间选择采样区间、复制摘要及导出 JSON。下方的 JSONL 性能日志适合逐阶段排查。如要提交最近一次连接的匿名摘要，使用[匿名报告导出入口](guides/desktop-tools.md#导出最近一次连接的匿名报告)。

## 中继与直连诊断

如需复盘同一次连接的双端时间线，可先在两端[开启逐次连接诊断](client-diagnostics.md#逐次连接诊断)。管理端保留的事件上限与下文的手动匿名报告不同。

先区分控制连接、视频传输和 UDP 的外层线路。控制 TCP 可以长期保留，同一时刻视频可以由节点通过 UDP 转发，也可以走已验证的直连。要确认回退，请先找已提交的 UDP 视频，再找同一连接随后提交的 TCP 视频。初次打开的 TCP、回测和同路径的关键帧恢复都不单算一次回退。

支持该扩展的 Apple 和 Android 主控匿名报告保留最近 12 条 `mediaTransitions` 和 6 条 `peerObservations`，旧版及没有采样的会话可能缺字段。记录截断后无法据此还原长会话的全部时长。两端可按本次媒体连接的 `connectionID` 和同一租约的 `peerTrace` 分别对照。两个编号用途不同，只用于短期关联，不能标识设备。重新建租约可产生新编号。结合相对时刻、方向和代次排除碰撞，勿按编号统计唯一用户。

| 观测字段 | 取值与判断 |
|---|---|
| `phase` | 1 请求，2 提交，3 中止，4 开始探测，5 探测失败，6 安排重试，7 已选 UDP 外层线路改变。2 表示确认关键帧，7 只说明目的地变化 |
| `path` | 1 UDP，2 独立视频 TCP，3 共享可靠通道。Apple 报告还提供 `relayedUDP` 和 `directPeer`，其他端可结合直连事件与已提交线路判断 |
| `cause` | 1 首次，2 恢复，3 重试，4 辅助通道关闭，5 中继握手超时，6 数据报无效。10 初始探测，11 恢复探测，12 探测超时，13 探测失败，14 保活无应答，15 媒体超时，16 网络退化或播放中断，17 代次耗尽 |
| `failure` | 1 取消，2 对端中止，3 交付失败，4 超时，5 解码失败，6 不可用，7 拒绝。它描述本次切换失败，与触发切换的原因分开读取 |
| `retryMs`、各项 `AgeMs` | 预计等待时间，以及距上次有效应答、视频、解码、反馈、修复或过期的毫秒数。缺失表示未观测，不能代入零 |
| `reason` | 1 尚未开始，2 策略关闭，3 等待授权，4 未协商，5 没有候选，6 发送失败，7 没有回复，8 只收到对方检查，9 未提名，10 提名未确认，11 已直连，12 中继更快，13 本地网络受限，14 直连失活，15 P2P 视频大小数据报验证失败，16 画面恢复时缺少近期中继探测应答 |
| `statusOnly` | 为真时是状态通知，不计入探测轮次。检查 `targetsIPv6`、`checksSent`、`checksReceived`、`directReplies` 和 `relayReplies` 时区分本地方向 |

**如何缩小排查范围**

- 打洞观测的 `reason=15` 表示直连小包有回应，但恢复前未通过视频大小的回包验证。媒体事件的 `cause=15` 表示画面恢复超时，`cause=16` 表示连续交付中断。两类编号含义不同。
- 打洞观测的 `reason=16` 是主控的状态通知。检查直连失活后的恢复条件时，最近 3 秒内没有经中继返回且通过验证的探测应答。它不定位丢包方向。一般心跳、早期探测轮次的回复次数和建连时的中继 UDP 确认都不能代替这次检查。
- 原因 14 时对照两端的应答年龄与进度。若持续有小包应答，关键帧却未解码，结合修复、过期和节点限速记录检查大包或单向交付。
- 直连原因为 7 或 8 时，对照同一租约双方是否发出了检查、收到对方检查和回包，以及是否有双方都能使用的地址族。单端无回包不能推断对端的 NAT 类型。
- 统计直连成功率时，按具备打洞条件的独立会话去重，以实际直连载荷交付为成功。另记 60 秒保持率。关闭、未协商、未获授权和强制代理应单列。记录媒体时长占比、每小时回退次数及恢复耗时时，使用连续日志并剔除暂停时间。仅看到候选、提名或一次 RTT 不足以证明持续送达。

探测节点主辅端口、核对权限和比较回退时，参见[控制和媒体分别选路](relay-protocol.md#控制和媒体分别选路)、[中继 UDP 回测](relay-protocol.md#中继-udp-的回测和切换)。

## 采集和解析日志

1. 两端 macOS 的菜单栏 QuietDesk 菜单打开「后台与诊断偏好 → 性能诊断」。默认关闭，状态不跨进程，能够在现有会话开启。导出、切到设置等操作可能释放本地画布控制，恢复输入按原焦点规则操作。
2. 记录两端系统、硬件、路径、应用版本和画质上限/实际值。先静止约 15 秒，再用同一段内容持续复现约两分钟，记下开始、停顿与路径切换时间。静止画面间歇 0 fps 是可能的正常状态。
3. 分别选择「导出日志…」，标清 Viewer 与 Host。导出前应用会排空尚未写出的诊断时间窗口，默认文件名 `QuietDesk-logs-<时间>.txt`，内容为 JSONL。结束后可关闭计时。

从仓库根目录运行 [analyze-performance.py](../scripts/analyze-performance.py)，输入一个或多个 JSONL 或导出 TXT。下方第二条命令可验证报告解析。

```sh
python3 scripts/analyze-performance.py viewer.jsonl host.jsonl --output report.md
python3 -m unittest discover -s scripts/tests -p test_performance_report.py -v
```

省略 `--output` 会把 Markdown 写到终端。脚本对文件、角色、本地启动段、`connectionID`、指标和 `messageKind` 分组，`applicationStarted` 开新段。它跳过不合法的行并计数，缺失样本与真实零值分别显示。两端的 `connectionID` 各自分配，核对复现时间和帧序号后再对照。

## 日志字段

`performanceWindow` 的 `performance` 对象含 `metric`、`unit`、`count`、`minimum`、`maximum`、`mean`、`p95UpperBound` 和 `windowMilliseconds`，可能带 `messageKind`、`worstIdentifier`。通常每五秒聚合一次。脚本按样本数加权得近似均值，P95 列取**各窗口 P95 上界中的最大值**。关闭开关会使旧计时 token 失效。时间为微秒，脚本显示毫秒，字节显示 KiB，事件/状态用 count。

| 字段 | 范围 |
| --- | --- |
| `sendQueue` / `sendCompletion` / `pendingSendBytes` | 发送调用到开始提交的等待、首次提交至最终 `contentProcessed` 回调、尚未处理的本地字节。匀速提交也会等待，系统回调提供的是本地边界。 |
| `receiveHeaderWait` / `receiveBody` / `messageHandler` | 读 4 字节头的等待、已获长度后的读体与解析、处理器到允许再读的等待。读头包含空闲期，读体还受发送节奏和本机调度影响。 |
| `roundTrip` | 应用控制心跳往返，包含两端应用调度。 |
| `tcpSmoothedRTT` / `tcpMinimumRTT` / `tcpRTTVariance` / `tcpReportDuration` | Network.framework 的单段 TCP 传输报告所含平滑 RTT、最小 RTT、RTT 变化估计与报告时长，按微秒保存。`tcpRTTVariance` 是系统的时间估计。 |
| `tcpRetransmittedBytes` / `tcpOutOfOrderBytes` / `tcpSentBytes` / `tcpReceivedBytes` | 同一 TCP 报告区间的重传、乱序和双向字节数。结合时长和实际路径读，无法换算成精确丢包个数。可能没有可用系统报告。 |
| `captureAge` / `captureInterval` / `captureReplaced` | 新画面待编码时间、有效采集回调间隔、旧待处理画面被更新画面替换的计数。 |
| `encodeSubmit` / `encode` / `encodeCallbackQueue` / `encoderDropped` | 编码提交、提交到输出、输出回调排队，以及编码器正常丢弃的记录。编码阶段含 CoreMedia/AVCC 准备与调度。 |
| `encodedBytes` / `keyframeBytes` / `videoOutstanding` / `videoAck` | 压缩载荷、其中关键帧载荷、有界在途帧采样、从编码结果到宿主收到解码确认的等待。 |
| `decodeQueue` / `decodePrepare` / `decode` | 解码排队、组装样本/格式/解码会话到提交、提交到结果回调。 |
| `decodeToDisplay` / `displayEnqueue` / `displayReplaced` | 解码结果暂存到显示层入队、入队本身的耗时、待显示帧被替换的次数。未覆盖屏幕光学呈现。 |
| `encoderHardware` / `decoderHardware` | 查询成功时 1 为硬件、0 为软件。查询失败时没有样本。 |
| `mediaRoundTrip` / `mediaReassembly` / `mediaSwitch` / `mediaDecodeInterval` | UDP 媒体往返、接收侧的组帧等待、媒体事务切换耗时、解码帧间隔。 |
| `mediaDatagramSentBytes` / `mediaDatagramReceivedBytes` / `mediaRepairBytes` | 应用层 UDP 媒体记录发送、接收、修复字节的采样。节点、DTLS 和系统额外开销有各自口径。 |
| `mediaExpired` / `mediaRecovery` / `mediaTransport` | 到期与恢复事件，传输切换指标值 1 表示 UDP、2 表示 TCP、3 表示 shared。 |

事件、指标和单位以 [PerformanceDiagnostics.swift](../Sources/QuietDeskCore/PerformanceDiagnostics.swift)、[DiagnosticLog.swift](../Sources/QuietDesk/DiagnosticLog.swift) 和脚本为准。日志使用枚举事件、数值、可选的已校验构建标识与匿名连接/帧标识。性能窗口不记录画面内容、原始输入、剪贴板载荷或配对码。诊断启用会产生计时和写盘开销。

## 窄带启动和恢复

运行 `bash scripts/run-media-impairment-checks.sh --startup-matrix`。本机回环把 12 Mbps 的合成视频送入 4 Mbps 的限速队列。每个场景持续 3.2 秒，按单向延迟 5、15、35、60 毫秒和 12 种开始运动的时刻组合。加 `--only 'startup delay 15ms warm 31' --trace` 可单独观察一组。用同样顺序反复对照，记录首个降档时刻、恢复次数、交付 P95、最长间隔和成功核对的帧数。每次恢复都会重新播放小帧序列。通过表示会话无错误、收到运动帧并归还额度，时延仍需单独比较。

已协商分片时间信息的非局域网 UDP 会话中，排队可能先于丢片结算出现。Swift 观看端仅在多帧待组装或仍有修复请求、实际吞吐偏低且缺少明确降档依据时，将同一统计窗口从 1 秒延至最多约 1.4 秒。已确认的拥塞和持续压力信号仍立即送交策略。发包、重传、切线和键鼠计时独立运行。传输测试中的“解码”是逐帧核对模拟编码数据，未包含实际编解码、屏幕刷新或物理输入回显。

## Windows 物理与虚拟显示器切换

显示器热插拔后，Windows 可能沿用相同的桌面位置和分辨率。被控端在校验画面映射时同时核对[系统提供的监视器接口名](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-enumdisplaydevicesw)。设备或模式通知会令缓存失效，未收到通知时最多复用 250 ms。输入仍每次检查位置及当前方向和缩放。接口不同的输出不能沿用旧共享纹理。系统始终未提供接口名的输出仍沿用原有桌面标识和几何检查。

验证时使用隔离桌面和已配置好的输出，检查替换成同尺寸显示器、主屏移动、分辨率变化和上一个观看端断开。临时设备仍由本机显式管理。普通会话不安装驱动或创建输出。

## Windows 声音输出切换

USB、蓝牙或已有的虚拟输出切换时，[查询默认设备](https://learn.microsoft.com/en-us/windows/win32/api/mmdeviceapi/nf-mmdeviceapi-immdeviceenumerator-getdefaultaudioendpoint)可能暂时没有结果，正在使用的 [WASAPI 客户端也可能失效](https://learn.microsoft.com/en-us/windows/win32/coreaudio/recovering-from-an-invalid-device-error)。已经启动的回环与播放线程会重新打开当前默认输出。仅在设备暂时缺失或失效时每 20 ms 重试一次，最多 50 次。恢复时丢弃等待期间的旧声音，暂停和断开会取消重试。首次启动、权限错误、格式不支持及麦克风采集保留原处理。

在 Windows 上进入 `windows/`，执行 `cargo test --locked -p quietdesk-app --lib output_hotplug` 检查失败、取消和恢复。真实设备还需测试输出移除、另一默认设备接管、环绕声降级与会话结束，确认没有回放旧声音。验证不要求安装驱动。

## 跨端键鼠路径复测

在 Mac 上运行 `bash scripts/run-windows-interop-checks.sh --input-paths`。Swift 与 Rust 测试端互换主控和被控，使用合成画面及隔离的输入接收器。分别测试直连、控制连接经代理而 UDP 不加延迟、全 TCP 代理。两组代理都只在客户端到服务端的 TCP 方向加入 25 ms 延迟。

每组在首帧提交后立即移动，检查从第一轮开始的事件顺序与次数。先进行两轮预热，再按移动、按下、松开、键盘按下、键盘松开和滚轮各记录 30 个样本。结果从提交合成指令计到测试接收回调，包含探针与测试程序之间的本机通信。真实点击到画面响应的时间仍需用同一相机记录。

## Windows 主控回显

Mac 实屏已经响应、Windows 窗口稍后才更新时，先看 Windows「会话与工具 → 统计与诊断 → 预览 → 导出 JSON…」。在持续滚动或拖动时复现，结束后先导出再重新连接。`drawP50P95Ms` 是最近完成的一组绘制统计。要看连续变化，在本机 `%LOCALAPPDATA%\QuietDesk\logs` 查 `viewer draw stats` 的 `p50_p95_ms`，无需发送完整日志。以下字段不是 macOS JSONL 脚本的输入。

每次成功绘出新画面后检查窗口是否已经满一秒，静止期不会定时造样本。`windowMs` 是实际跨度，`submitted` 为绘制提交数，`superseded` 为跳过的已发布画面数，不是网络丢包数。仅成功提交的新画面进入计时，未上屏的中间帧不计。每项最多取窗口内前 240 个样本，按最近秩输出 `[P50,P95]` 毫秒；`null` 表示未观测到，尚无完整窗口时不导出该字段。转色、上传和绘制可与别帧重叠，不要累加各段分位数。

| 字段 | 含义 |
| --- | --- |
| `matchedFrames` / `queuePeakFrames` | 匹配解码输出时间戳的样本数、这些帧提交时队列内视频帧数峰值（含自身，不含已取出的帧和流切换命令）。旧协议没有匹配时不估算队列与解码耗时。 |
| `queue` / `decode` | 解码排队至取出、取出至匹配的 Media Foundation 输出。后者含准备、解码器内部缓冲和可能的开流操作。 |
| `convert` / `publish` | 转为 BGRA、转色结束至交换可见帧。发布含等待交换锁，首帧还可能等待对端提交，并非纯锁耗时。 |
| `waitForUpload` / `upload` | 发布至界面开始上传、位图创建或更新。前者高时关注 UI 线程、遮挡或最小化。 |
| `draw` / `endDraw` | 本次绘制准备和命令提交、Direct2D `EndDraw` 调用耗时。 |
| `queueToSubmit` | 同一帧进入解码队列至 `EndDraw` 返回，不含采集、网络、组帧以及桌面合成和屏幕扫描。不能当作点击到显示的耗时。 |
| `buttonSamples` / `buttonDispatch` | 转发的鼠标按下与抬起样本数、系统消息生成至派发的粗粒度耗时。不是等待视频帧的时间。 |

`viewer input send stats` 在有可靠输入时按控制链路心跳（默认约五秒）汇总 `count`、排队和写入的平均/峰值毫秒。只统计成功写入，不含 UDP 移动、对端接收或处理。上述计时不记录输入内容、坐标、画面或账号。`decoder low latency unconfirmed` 表示无法确认解码器低延迟选项，不能单凭它确定有缓存。

两端都更新后，Windows 桌面观看 Mac 的普通会话可请求 `decodeWindowV1`。在低 RTT、近期 UDP 应答有效且连续出现重组完成后解码积压时，Mac 暂时把采集在途额度收紧到三帧，恢复流畅或失去进展时放开。它不跳过参考帧，也不提前确认解码；旧端不参与。若本地 `queueToSubmit` 很短但仍能看到延迟，再对照 Mac 的 `captureInterval`、`encode`、`videoOutstanding`、`videoAck` 和媒体 RTT。用同一相机拍两块屏幕的变化核实体验，不直接相减两台机器的时钟。

## macOS 线路质量实测

对已保存的设备发起线路测速，按 15、30 或 60 秒测量选定候选。它建立测量用的配对连接，收集真实媒体，而已支持 `qualityProbeV1` 的宿主可在测量期间提供动态探针画面。检测记录来自 [RouteQualityBenchmarkRunner.swift](../Sources/QuietDesk/RouteQualityBenchmarkRunner.swift) 与 [RouteQualityBenchmark.swift](../Sources/QuietDeskCore/RouteQualityBenchmark.swift)。

| 项目 | 实际字段 |
| --- | --- |
| 建连与画面 | `connectMilliseconds`、`firstFrameMilliseconds`、`measuredSeconds`、`appliedQualitySummary`、`hostSupportsQualityProbe` |
| 路径 | `finalRoute`、`finalRouteLabel`、`punchedDirect`、`fellBackToTCP`。结果结合有效媒体驻留时间及实际打洞。主动只测 TCP 的路线没有 UDP 回退样本。 |
| 应用往返 | `controlRTTMeanMilliseconds`、`controlRTTMaxMilliseconds`、`udpRTTMeanMilliseconds`、`udpRTTMaxMilliseconds` |
| 原片损失 | `udpLossMeanPercent`、`udpLossMaxPercent`、`settledFragments`、`lostFragments`。分母是已结算的 UDP 分片，修复结果和收到的应用帧率分开看。无有效 UDP 样本时不把丢片当成 0%。 |
| 流量与解码 | `averageMegabits`、`peakMegabits`、`averageFPS`、`peakFPS`、`decodedFrames`。流量按会话观测，峰值按采样窗口。 |

历史结果按设备与候选线路归属，结合多次测量评估稳定性。节点「测速验活」测节点可达性、TLS/鉴权和可用的服务信息，仅覆盖节点这一段。它无法代替配对媒体会话。

## 阅读结果与证据边界

固定画面与设置做同一路线的重复对照。视频体读取变慢时看 `sendQueue`、`pendingSendBytes`、RTT、丢片和目标码率。随后比较 `encode`、`decode` 和 `decodeToDisplay`。同一观察可能包含几段重叠时间，两端单调时钟无共同原点，不能直接相减或把摘要串接成屏幕到屏幕延迟。实际可见延迟需独立观测，例如录下输入事件和屏幕响应。

排查快速滚动或切换窗口的延迟时，固定两端显示设置、画质和动态内容，对照关键帧大小（`keyframeBytes`）、发送积压（`pendingSendBytes`）与接收侧组帧、解码时间。再用「仅使用 TCP」新建同一线路的会话，记录实际选用的独立视频或兼容控制连接，对照 `receiveBody`、`videoAck` 和 TCP 重传字节数。

### macOS 显示对照

默认在刷新时从邮箱取最新的已解码帧，由系统显示层呈现。以环境变量 `QUIETDESK_METAL_VIEWER=1` 启动独立预览可比较 Metal 转色。该路径仅处理有明确矩阵、原色、传递函数的 8 位双平面 4:2:0 画面。Metal 读取 IOSurface，在独立队列写入有上限的 BGRA 缓冲池，继续由系统显示层提供已显示像素。P3、PQ、4:4:4、未知色彩和不支持的裁剪走原路径。资源耗尽或 GPU 超时会停用该画布的转色并重试最新保留帧。取消环境变量并重新打开预览即可恢复默认行为。

在有图形会话的 Apple 芯片 Mac 上运行 `bash scripts/run-metal-viewer-checks.sh --compare-renderers`。离屏部分检查颜色、矩阵、方向和 GPU 命令耗时。窗口部分在 macOS 14.4 及以上用相同的合成源交替三轮，每轮预热 3 帧，再测 24 帧。从模拟解码回调开始，每约 1 ms 查询一次系统已显示像素，确认与新画面共用同一表面。测试同时覆盖缓冲不足、重置、重新绑定标注和 P3 回退。报告中应注明源尺寸与 480 × 270 点的预览尺寸。仪器化结果包含查询和刷新等待，不能换算为输入到物理屏幕的延迟。

### Windows HDR 被控端

已协商 HEVC Main10 PQ、独立光标、采集与编码使用同一设备且 DXGI 提供线性 FP16 纹理时，硬编可尝试 GPU 缩放及 P010 转换。每个转换器首次使用前先用 16 × 16 合成色块比较亮度、色度和低六位，允许与原 CPU 参考相差最多两个 10 位码值。系统编译器不可用、平面视图创建失败或颜色自检失败时，沿用原 CPU 转换。可用环境变量 `QUIETDESK_DISABLE_GPU_P010=1` 禁用新路径。

原生检查在 Windows 的 `windows/` 目录运行 `cargo test --locked -p quietdesk-app --lib gpu_p010 -- --include-ignored`。其中硬件检查需要支持 P010 写入的 D3D11 设备。应额外在真实 HDR 显示器上交替测试同一片段和分辨率，核对字幕颜色、亮部细节、独立光标切换、静止首帧和从硬编降级后的画面。

### Windows 多人观看

同一桌面代次、同一显示器的多个普通会话，在独立光标和硬编均可用时尝试共享只读采集纹理。每个采集池最多保存三张 GPU 快照，观看端在自己的设备上完成复制和缩放。共享句柄只在进程内部使用。慢端占满槽位、跨显卡、混合光标、格式不一致或同步失败时，恢复原 CPU 共享画面，至少 5 秒后才重试。临时协助与登录桌面不启用该共享路径。设置 `QUIETDESK_DISABLE_GPU_SHARING=1` 可关闭共享纹理。

在支持 D3D11 共享句柄的 Windows 主机进入 `windows/`，运行 `cargo test --locked -p quietdesk-app --lib shared_capture -- --include-ignored` 检查跨设备快照。双观看端验收还需覆盖不同输出尺寸、切屏、暂退独立光标、最慢端断开和本地标注预览。任一观看端都不应出现不属于当前授权桌面的旧图。
