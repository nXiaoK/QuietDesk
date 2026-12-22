# QuietDesk 中继协议

节点的 TLS 信令负责登记设备并转发连接。自托管接入可使用节点接入码，账号平台中继使用短期票据。连接到中继之后，双方仍须进行桌面认证。节点转发控制和媒体通道的密文。本文描述 [Go 节点](../relay/server.go)、[Swift 中继核心](../Sources/QuietDeskCore/RelayProtocol.swift) 与 [Rust 中继核心](../windows/core/src/relay.rs) 共同遵循的 v1 协议。应用支持范围见[中继使用指南](relay.md)。

## 外层 TLS 与节点身份

服务在 TLS 1.2 或更高版本上收发信令。节点用证书证明身份，内层桌面配对密钥与节点接入密钥独立。使用 CA 信任时校验证书链和目标地址。自签名路径先不带接入凭据地探测叶证书，显示叶证书 DER 的 SHA-256 指纹供配置者核对和固定。后续连接将固定叶证书用于该节点的独立信任配置，检查有效期和 TLS 服务用途，按配置域名或 IP 做证书名称校验，最终核对对端叶证书的 DER。部署证书时应把实际使用的 DNS 名称或 IP 写进对应类型的 SAN。更换叶证书时重新核对指纹，再更新该节点的固定项。

macOS/iOS 使用 `SecTrust`。Rust 的固定证书与指纹模式用 OpenSSL 校验叶证书和目标地址。Windows 的系统信任模式使用 Windows 证书链和 SSL 策略，IP 地址还单独比对叶证书中的 IP。其他 Rust 平台的系统信任模式使用 OpenSSL 的系统信任路径。[Windows 系统信任实现](../windows/core/src/relay/windows_trust.rs)探测只取候选证书，不等于其身份已经可信。Swift 见 [RelayNodeCertificate.swift](../Sources/QuietDeskCore/RelayNodeCertificate.swift) 和 [RelayTLSChannel.swift](../Sources/QuietDeskCore/RelayTLSChannel.swift)。Go 帧和节点实现见 [protocol.go](../relay/protocol.go) 和 [server.go](../relay/server.go)。

## 信令与注册

v1 帧使用 4 字节网络序 JSON 长度加 1–8192 字节 JSON。JSON 带 `version: 1`、`op`，二进制字段用 Base64。连接的第一条服务请求提交 32 字节节点接入密钥或平台中继票据。需要寻址的操作还带设备 UUID。

| 操作 | 处理 |
| --- | --- |
| `info` → `nodeInfo` | 返回 `serverVersion` 与 `capabilities`。仅请求指定设备时返回该 UUID 的 `deviceOnline`。`version` 是线格式版本，与程序版本 `serverVersion` 分开。 |
| `register` → `registered` | 宿主提交设备 UUID 和 32 字节 owner key，节点发本次在线 `registration`。接入码模式保存 owner key 的 SHA-256 摘要，同一 UUID 后续以原 owner key 证明归属。两种模式的在线状态与令牌只在进程内。 |
| `connect` → `incoming` → `accept` → `ready` | 节点向已登记宿主分配随机单次 `circuitID`。宿主另开出站 TLS，携带当前注册令牌与 circuit ID 接管。双方收到 `ready` 后该节点连接转为原始双向字节流，可先承载账号握手，再用独立电路承载桌面 TLS。 |
| `datagram` → `incomingDatagram` → `datagramReady` | 节点生成 16 字节租约 ID 和两把各 32 字节角色密钥。宿主先收到 `side=1` 凭据，以通过认证的 UDP 包就绪。节点再给 Viewer `side=0` 的凭据。平台中继的 macOS、Windows 和 Android 被控端可按宿主角色登记与收发。 |
| `ping` / `pong`、`datagramClosed`、`error` | 登记与租约客户端定期保活（常规 15 秒）。过期或注册失效会释放关联电路和租约。宿主登记连接断开时，尚未接通的电路和未收到宿主首包的租约立即释放；已接通的电路和已建立的租约默认保留 30 秒，同一设备在此期间重新登记即接管它们，否则到期释放。支持此行为的节点在能力列表中声明 `retain`；宿主客户端只在节点声明后才在登记闪断期间保留本地转发，未声明时保持断开即释放的旧行为。节点返回协议错误码，客户端决定是否重试。 |

节点默认给予 TLS 握手 5 秒、一般空闲 45 秒、待接通 10 秒。票据 TCP 电路默认空闲期限为 90 秒，可容纳验证码握手中最长 60 秒的现场确认。申请 UDP 租约等待宿主首包默认最多 6 秒。运行状态重启后需重新登记。持久状态文件只保存归属摘要等索引，损坏或版本无法识别时停止启动并保留现场。Android 入口见 [host_bridge.rs](../android/rust-jni/src/host_bridge.rs)。

## 多路复用与会话恢复（`mux1`）

节点在能力列表中声明 `mux1` 时，客户端可以把多个请求放在一条 TLS 连接上，并在这条连接断开后接回原会话。未声明的节点和不使用它的客户端保持每个请求一条连接的 v1 行为。[实现](../relay/mux.go)

1. 连接的第一条消息为 `mux`，携带接入码或任一对本节点有效的票据。节点回复 `muxReady`，带 64 位十六进制 `session` 和 32 字节 `resume` 密钥。此后该连接只收发下述二进制帧。
2. 每个流是一条独立的请求连接：客户端发 `open` 后，在流上发送与直连相同的首条消息（`register`、`connect`、`accept`、`datagram`、`info`），并各自携带凭据；节点按同样规则鉴权和处理。流内不能再开 `mux`。
3. 帧为 1 字节类型、4 字节流号、2 字节载荷长度（网络序），载荷最多 16384 字节。

| 类型 | 含义 |
| --- | --- |
| 1 `open` | 客户端开流，流号只增不减。每个会话最多 64 个流，超出时节点回 `reset`。 |
| 2 `data` | 流数据。 |
| 3 `ack` | 8 字节累计值：接收方应用已取走的字节数。发送方每个流最多保留 256 KiB 未确认数据，达到上限即暂停。 |
| 4 `close` | 发送方已写完并关闭；对方读完数据后也回 `close`，双方都发过才丢弃该流。 |
| 5 `reset` | 放弃该流，不需回应。 |
| 6 `ping` / 7 `pong` | 传输保活。 |
| 8 `sync` / 9 `syncEnd` | 仅用于恢复，见下。 |

**恢复**：传输断开后流不关闭，未确认的数据保留在发送方。客户端新建 TLS 连接，首条消息为带原 `session` 和 `resume` 的 `mux`；恢复密钥代替凭据，票据此时已过期也可以恢复。节点回 `muxReady` 后，客户端为每个仍存活的流发 `sync`（8 字节：该流已收到的累计字节数），以 `syncEnd` 结束；节点丢弃客户端未列出的流，对自己不认识的流回 `reset`（流号大于已见最大值且偏移为 0 的视为丢失的 `open`，照常开流），再用同样格式发回自己的列表。双方收到对方的 `syncEnd` 后，从对方报告的偏移重发数据并重发各流的 `ack`。客户端在收到节点的 `syncEnd` 前不得开新流。新传输接入时旧传输立即作废。

**大流量电路分会话**：同一会话的流共用一条 TCP，丢包时互相队头阻塞。客户端因此为一次登记或一个观看桥最多开两个会话：登记、租约信令和第一条电路在一个会话，已有电路存活时再开的电路（视频 TCP、bulk、映射）在另一个会话，并在 `connect` 里带可选布尔字段 `bulk: true`。节点把它原样放进给宿主的 `incoming`，宿主据此把对应的 `accept` 放到自己的第二个会话。字段缺失时按普通电路处理；旧节点不转发该字段，宿主的电路留在同一会话。第二个会话多占一条连接，票据模式多取一次票据。客户端在会话连续 30 秒没有任何流时关闭它，需要时再建。

会话失去传输后保留的时间与登记宽限期相同（默认 30 秒），到期后其全部流关闭，恢复请求返回 `expired`。没有任何流的会话在传输断开时立即结束。会话没有传输期间及恢复后的 10 秒内，流的空闲超时不计。违反窗口、确认未发送的数据等协议错误会结束整个会话。

## 平台中继票据

平台中继节点用账号服务的 Ed25519 公钥核验可选字符串字段 `ticket`，同时检查签发方、目标节点、持票角色、设备绑定和有效期。票据格式、签名标签与签发字段见 [账号线格式 § 12](account/03-wire-formats.md#12-中继票据-qdt1-与中继协议扩展)。

- 启用票据的节点在 `capabilities` 里声明 `ticket`。配置了公钥且请求带票据时，仅按票据鉴权。票据无效或与本次操作不符时统一返回 `unauthorized`。配置了接入码时，未带票据的请求可以按 `accessKey` 鉴权。节点可以仅启用票据。
- `host` 票据可为其持票设备发起 `register` 和 `accept`。`register` 仍携带 32 字节 `ownerKey`，票据设备的登记仅保存在内存。接管电路仍需本次注册令牌。
- `viewer` 票据只能对签发时指定的目标设备发起 `connect` 和 `datagram`。两种票据都可请求 `info`，在线状态只对票据中的持票设备或目标设备返回。
- 同时启用两种鉴权时，接入码与票据使用各自的在线登记。票据请求寻址到账号设备，接入码请求寻址到自托管设备。
- 账号服务可在票据认证的 `info` 请求中询问 `rate1` 和 `usage1`。节点仅回报请求过的能力，启用用量上报后才回报 `usage1`。同一主控票据的多个 TCP 电路和 UDP 租约共用限速计量，两个方向分别限速。节点按 UTC 日累计实际转发的 TCP 和 UDP 字节，再向账号服务上报带 `usageID` 的用量。[节点计量](../relay/meter.go)
- 配置了用量上报的节点每 30 秒向账号服务的 `/api/v1/relay/heartbeat` 发送心跳，内容为在线设备数和通道数（活动 TCP 电路加 UDP 租约），使用用量密钥签名，签名标签与用量上报不同。账号服务据此在可用节点间按负载分配新宿主：64 个设备与通道使节点的份额减半。节点正常退出时发送 `draining` 心跳，账号服务立即停止分配它。心跳 90 秒内未更新即不再参考，只按账号服务的出站探测判断可用性。账号服务不支持该路径时节点每 5 分钟重试一次，其余行为不变。[心跳](../relay/usage_reporter.go)
- 受管节点在同一心跳中可附带 `relayVersion`（运行进程版本）、`platform`（`linux-amd64` 或 `linux-arm64`）、`managedUpdate`、`updateStatus`。管理端返回 `{"ok":true}`，仅对启用自动下发且有新版本的受管节点附加签名清单 `update`。
- `QuietDesk-relay-update.json` 使用已有更新信封（`format:1`、`keyID`、Base64 的 `payload` 与 `signature`）。Ed25519 签名覆盖 ASCII 前缀 `QuietDesk-relay-update-v1\n` 加原始 payload 字节。载荷包含 `version`，以及按 `amd64`、`arm64` 索引的 `artifacts`（原始程序）和 `images`（Docker 引导镜像），每项含 `size` 和 `sha256`。节点使用固定的管理端同源 `POST /api/v1/relay/update/download` 获取程序，请求体为 `{"sha256":"…"}`，沿用节点用量密钥、时间戳和一次性 nonce，独立 HMAC 标签为 `QuietDesk relay update download v1`。节点验签并匹配本机架构后才安装。[节点更新协议](../relay/usage_protocol.go)

- 每次建立连接或租约时检查票据到期时间。已建立的登记、电路和数据报租约继续使用自身的保活与超时规则。验证码模式通过中继电路传输 `QDAX1`，临时验证码或固定密码在两端的加密载荷内。桌面控制使用通过握手取得的凭据建立新的加密连接。

## QDR1 与重放控制

| 网络序位置 | 字段 |
| --- | --- |
| 0–3 | 魔数 `QDR1` |
| 4、5 | 角色（Viewer 0 / Host 1）与方向（向节点 0 / 节点发向端点 1） |
| 6–13、14–29、30–31 | 非零 u64 序号、16 字节租约 ID、u16 载荷长度 |
| 紧随头部 | 0–1152 字节载荷，其后为对头部与载荷计算的 32 字节 HMAC-SHA256 |

每包固定开销 64 字节。端点和节点先核对角色、方向、租约、长度与 HMAC，再以 **2,048 个序号**的滑动窗口拒绝重复、过期和零序号。认证成功的上行包才可更新节点观察到的 NAT 端点。空载荷可为保活或探测包。节点只把有效媒体载荷按接收方角色、下行计数与密钥重新封装，内层 DTLS 字节保持原样。探测端口使用独立重放状态。旧版 Rust 端只接受最近 512 个序号，不影响报文格式。三端共用 [重排与重复包用例](../relay/testdata/replay.json)。

## QDP1 辅助直连与线路探测

1. 宿主 `register` 与控制端 `datagram` 都要请求可选 `assist: true`。节点在租约返回同一能力，两端通过桌面 DTLS 认证后才发 `assist`。节点汇集每端最多四个 `host` 自报地址与认证数据报观测到的 `srflx` 候选，下发最多八个 `peerCandidates`。变化会合并，更新至多每秒一次。
2. Swift 支持用主 UDP 端口和可用的第二 `probeUDPPort` 观察 NAT 映射差异，处理 IPv6 候选，并在符合约束时尝试有限的端口预测。公网主端点由本机配置决定，第二端口按节点报告的端口差值计算。物理网卡套接字和受控的回退套接字可作为候选。Rust 使用自身的本地候选发现与中继提名实现，共用 v1 报文，候选策略不要求逐项相同。
3. Swift 的桌面媒体双方协商 `peerAssistV1` 后，还可在已认证的控制 TLS 中交换绑定当前媒体 `sessionID` 与 `peerDatagramID` 的 `peerCandidates`。地址是有效的 IP 字面量与非零端口。非法范围、作用域及无关会话数据会被拒绝，测试回环观察地址有独立限制。
4. `QDP1` 由端点做双向连通性探测。Viewer 选择并提名线路，Host 回确认后切换。控制类型包括探测/回复、提名/确认、释放与开始尝试，数据载荷为原 DTLS 记录。控制也可装在 `QDR1` 中比较中继路径 RTT。自动模式可保持较优的中继线路，直连失活时可退回保活中的中继，后续再探。可用路径取决于双方实际可达性。

**短数据报（`udp2`）**：`QDR1` 每包占 64 字节（32 字节头加 32 字节 HMAC）。节点在能力列表声明 `udp2` 时，客户端可改发 39 字节开销的短格式：1 字节 `0xA0 | side << 1 | downstream`，16 字节租约 ID，6 字节大端序号，载荷，再加 HMAC-SHA256 的前 16 字节（密钥与 `QDR1` 相同，覆盖标签之前的全部字节）。两种格式共用同一序号空间和重放窗口。节点两种都接受，并按每一侧最近一个通过认证的包的格式给该侧下发，所以两侧可以各用各的格式；没发过短格式的旧客户端始终收到 `QDR1`。新客户端两种都能读，只在节点声明 `udp2` 后才发短格式。序号超过 48 位时回到 `QDR1`。

`QDP1` 仍为 32 字节头加 32 字节 HMAC。头部偏移 4 为发送方角色，偏移 5 为消息类型，类型字段最高位表示走中继承载。两端先用媒体 `datagramKey`、媒体 `sessionID` 的大写 UUID 文本和上下文 `QuietDesk relay peer path v1` 派生 32 字节秘密。再以 16 字节租约 ID 为盐，使用 `QuietDesk peer path v1 viewer` / `QuietDesk peer path v1 host` 派生方向密钥。两步均用 HKDF-SHA256。直连与中继承载分别维护序号和 512 窗口。节点掌握的是外层租约密钥，`QDP1` 的密钥材料走两端控制 TLS。参考 [RelayPeerPath.swift](../Sources/QuietDeskCore/RelayPeerPath.swift)、[MediaSession.swift](../Sources/QuietDeskCore/MediaSession.swift) 与 [Rust relay.rs](../windows/core/src/relay.rs)。

## 控制和媒体分别选路

协议桥在本机回环接入桌面 TLS/DTLS。控制、独立视频 TCP、bulk 和映射可以各用独立中继电路。`QDP1` 成功只改变该 UDP 租约里的媒体路径，配对控制 TCP 可继续留在中继。禁用打洞或缺少协商时使用 `QDR1` 转发。无法稳定送达 UDP 时，桌面协议仍可回可靠 TCP。两端有可选 `relayRouting` 时才使用含 `mediaFailure` 的媒体恢复提示。当前 `Hello` 可带 `relayTransportV1` 和 `relayDeviceID`。手动自托管线路的节点地址和固定证书来自本机配置。平台节点地址及证书校验信息来自账号线路计划。验证码模式签发的端到端会话凭据限于桌面作用域。

未声明的可选字段保留 v1 的基础 TCP/UDP 转发，旧节点的缺省 `assist` 或 `probeUDPPort` 不阻断原有连接。只有启用了对应能力的双方才开始打洞、桌面候选交换或扩展恢复。

## 验证入口

中继 Go 测试、Swift 客户端回环和跨端移动互通涵盖节点鉴权、固定证书错误、租约、防重放、模拟线路变化和打洞。使用真实 Go 程序的本机回环仍属于回环证据。跨网络验证时，在客户端分别记录实际控制与媒体线路及首帧结果。[线路质量实测](performance-diagnostics.md#macos-线路质量实测) 部署见 [中继服务](../relay/README.md) 和 [平台中继票据](../relay/README.md#平台中继票据)。
