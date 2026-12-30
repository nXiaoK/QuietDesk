# 账号服务接口

[请求签名与会话格式](03-wire-formats.md) · [中继协议](../relay-protocol.md) · [设备端数据类型](../../account/wire/api.go)

本文列出设备和中继使用的接口。表内使用包含前缀的完整路径。网页会话不能作为设备凭据。

## 1. 通用约定

使用服务公开的 HTTPS 根地址。常规请求体为 UTF-8 JSON，内容类型为 `application/json`。普通 API 请求体上限 64 KiB。个别统计、回执、诊断和下载接口有独立的限制和响应类型。设备签名覆盖实际发送的方法、目标与请求体，构造签名后不要重新序列化。遵守[请求签名](03-wire-formats.md#4-请求签名)中的时间和随机值要求。

| 认证 | 调用者 |
| --- | --- |
| 公开 | 初次获取配置或申请工作量证明的客户端，仍受入口策略和限流约束 |
| 引导 | 正在登记的设备。使用本机密钥，服务端按登记数据或待批准记录验证 |
| 设备 | 已登记且状态有效的设备。服务端再按账号、目标和操作复核权限 |
| 访客 | 一次临时协助的求助端，使用独立访客凭据。不可借用普通账号设备身份 |
| 节点 | 按用途提交中继用量认证、节点签名或更新请求。不要使用设备令牌代替 |

时间戳以接口定义为准，通常为 UTC Unix 秒。互助字节计数等标注为 `,string` 的整数使用十进制字符串。读取时保证精度，避免用 JavaScript 浮点数保存账目。可选布尔字段缺失与明确的 `false` 含义可能不同。

## 2. 发现、登录和登记

| 方法与路径 | 认证 | 主要数据与结果 |
| --- | --- | --- |
| `GET /api/v1/server/info` | 公开 | 服务 ID、名称、版本、时间、登记政策、公开地址、能力、证书与票据公钥、服务策略 |
| `POST /api/v1/pow/challenge` | 公开 | 按用途申请挑战，按服务返回的范围和有效期完成 |
| `POST /api/v1/auth/login` | 引导 | 用户名、密码、设备登记，按需带动态码或恢复码及工作量证明 |
| `POST /api/v1/auth/enroll` | 引导 | 短期登录令牌和新设备登记。成功或进入等待批准 |
| `POST /api/v1/auth/device-code` | 引导 | 设备登记及可选证明，取得 `userCode`、`pollToken`、`expiresAt` 和 `interval` |
| `POST /api/v1/auth/device-code/poll` | 引导 | 以轮询令牌查询对应设备码的批准结果 |
| `POST /api/v1/auth/device-approval/poll` | 引导 | 查询本次新设备登录请求，须匹配申请设备密钥 |
| `POST /api/v1/device/cert` | 设备 | 更新当前设备证书并返回身份材料 |
| `POST /api/v1/enroll/tokens` | 设备 | 为同一账号的新设备签发短期登记链接 |
| `GET /api/v1/enroll/device-code/{userCode}` | 设备 | 取得待批准设备的信息，供本人核对 |
| `POST /api/v1/enroll/device-code/{userCode}/approve` | 设备 | 本人确认设备码，批准对应登记 |
| `GET /api/v1/enroll/approvals` | 设备 | 列出待处理的新设备申请 |
| `POST /api/v1/enroll/approvals/{id}` | 设备 | 对指定请求批准或拒绝 |
| `POST /api/v1/web/link` | 设备 | 签发短期网页入口。目的地受[允许列表](../../account/wire/web_link.go)约束 |

先检查 `serverID` 和 `webURL`，再按 `features` 中的 `idConnect`、`idRelaySwitch`、`platformRelay`、`platformRelayList`、`exchangeRelay`、`temporaryAssist`、`addressBook`、`sessionNotes` 等字段开放操作。登记政策为 `closed`、`invite` 或 `open`。要求批准时，新设备尚未取得正常设备权限。遵守响应中的下一次轮询时间，超时或撤销后重新发起。

## 3. 设备、在线状态和事件

以下均为设备认证。

| 方法与路径 | 用途 |
| --- | --- |
| `GET /api/v1/devices` | 获取当前账号可见的设备目录和版本 |
| `PATCH /api/v1/devices/{uuid}` | 按设备 UUID 更新名称，服务校验名称和归属 |
| `DELETE /api/v1/devices/{uuid}` | 撤销设备。调用方同步停用旧会话凭据和设备状态 |
| `POST /api/v1/presence` | 报告实际共享、端口、UDP、同账号直连、LAN、公网直连、在线中继、ID 访问、应用版本和能力 |
| `GET /api/v1/events` | 拉取事件，支持非负 `cursor` 与 `wait` 查询参数。各参数至多一次，最长等待 25 秒 |
| `POST /api/v1/address-book/pull` | 拉取同步地址簿和变更版本 |
| `POST /api/v1/address-book/write` | 提交版本化变更。遇到冲突先拉取，再由使用者选择保留内容 |
| `POST /api/v1/audit/sessions` | 报告同账号会话的结果和可用统计，与双方身份及时段关联 |

事件包含 `seq`、`type` 和对应的 `data`。以返回的 `cursor` 继续读取。收到 `reset` 时重建基线。目录中的在线状态和节点摘要都不能代替新连接时的身份验证。

| 事件 | 内核处理 |
| --- | --- |
| `directory.changed`、`lines.changed` | 按新版本刷新设备目录或中继配置 |
| `policy.changed` | 重新获取策略。`relayReset` 生效时使原登记失效 |
| `device.revoked`、`account.signedOut` | 核对目标设备，停止失效的账号工作并清理相关访问状态 |
| `relay.requested` | 按当前能力、目标、范围和发起请求执行附加中继登记 |
| `notice.newDevice`、`notice.deviceApproval` | 展示新设备通知或拉取待批准列表 |
| `session.incoming`、`session.ended` | 交给指定设备的会话逻辑，结束时废弃对应邀请和使用中的权限 |

## 4. 设备 ID、临时协助与记录

| 方法与路径 | 认证 | 用途 |
| --- | --- | --- |
| `POST /api/v1/sessions` | 设备 | 以 9 位 `target` 请求会话。可选 `exchange` 表明支持互助路径 |
| `POST /api/v1/sessions/{id}/heartbeat` | 设备 | 参与设备按会话状态续报，结束后不得继续使用该授权 |
| `POST /api/v1/sessions/{id}/end` | 设备 | 主动结束会话，释放相应授权 |
| `POST /api/v1/sessions/notes` | 设备 | 会后留言的授权、发送、读取、取消与删除 |
| `POST /api/v1/assist/device` | 设备 | 技术员操作当前邀请，按服务能力参与选路 |
| `POST /api/v1/assist/guest` | 访客 | 求助端创建或领取邀请、确认、请求交接、报告连接和关闭 |
| `POST /api/v1/reports` | 设备 | 在允许范围内报告可核对的来访及原因 |
| `POST /api/v1/diagnostics/connections` | 设备 | 提交有字段和大小限制的连接报告 |
| `POST /api/v1/diagnostics/incidents` | 设备 | 提交客户端事件，按事件规范去重和限制 |

`SessionOffer` 包含 `session`、`expiresAt`、`host` 和 `routes`。设备 ID 牵线返回的基础路径种类为 `relay`。协商后可返回 `exchangeTarget`，供内核按同一会话申请目标受限的中继。后续画面能否打洞取决于两端协商。同账号自身设备的局域网和公网直连由内核另行制定计划。设备 ID 或报价都不能替代 `QDAX1` 验证。

协助动作包括 `create`、`claim`、`status`、`decide`、`handoff`、`connected` 和 `close`。双方只可执行身份与当前状态允许的动作。领取时由码解析邀请，之后校验每个响应仍属于该邀请。仅在本机批准、授权租期有效时开放所选范围。结束或撤权后不得沿用交接凭据。详见[临时协助数据定义](../../account/wire/assist.go)。

会后留言动作为 `list`、`allow`、`send`、`open`、`cancel`、`delete`。允许后在成功结束的会话上发送一条最多 2,048 个 UTF-8 字节的文本。正文只在获准打开时返回。

## 5. 节点、调度与用量

| 方法与路径 | 认证 | 用途 |
| --- | --- | --- |
| `GET /api/v1/lines` | 设备 | 返回修订号和按策略可见的平台节点摘要。该目录不含可直接使用的认证凭据 |
| `GET /api/v1/relay-configs` | 设备 | 获取本账号可用的自有中继连接配置。请求体须为空，响应禁止缓存 |
| `POST /api/v1/relay/nodes` | 设备 | 按目标和已启用能力读取当前可选平台节点 |
| `POST /api/v1/relay/tickets` | 设备 | 申请限定角色和目标的主机或主控票据 |
| `POST /api/v1/relay/handoff` | 设备 | 主控申请一次换线，被控端领取同一桌面会话的换线许可 |
| `POST /api/v1/relay/enroll` | 设备 | 创建个人节点的一次性登记凭据 |
| `POST /api/v1/relay/hub` | 设备 | 读取或更新余额视图、个人节点、消费与用量保护、广场及收藏 |
| `POST /api/v1/relay/exchange` | 设备 | 取得候选、探测、准备、请求授权或提交质量数据 |
| `POST /api/v1/relay/receipts/device` | 设备 | 主控回执，核对使用方与发起设备 |
| `POST /api/v1/relay/receipts/node` | 节点 | 节点签名回执，核对租约、节点、代次与启动标识 |
| `POST /api/v1/relay/exchange/status` | 节点 | 查询批量租约的授权状态 |
| `POST /api/v1/relay/usage` | 节点 | 平台中继用量上报 |
| `POST /api/v1/relay/heartbeat` | 节点 | 汇报健康、在线与版本状态，按策略获取更新信息 |
| `POST /api/v1/relay/update/download` | 节点 | 依据获准的更新请求下载对应程序 |

### 跨账号设备 ID 会话换线

服务声明 `features.idRelaySwitch` 后，在线且支持切换的被控端才能上报 `relay.idSwitch`。主控端还要检查本次会话邀请的 `idSwitch`。缺少任一能力时沿用原连接流程。只有双方都已发送有效的 `active` 心跳（各自有效期 90 秒），且会话、设备代次、访问权限和被控端登记仍有效，才可换线。

1. 主控通过本地 `relay.nodes` 和 `relay.switch` 同时传入原会话 `session` 和被控设备 `uuid`。内核按会话和目标请求候选，界面只显示节点代号，不读取对方的设备目录。
2. 对传统平台节点，主控用 `/relay/nodes` 请求登记，轮询时带 `check: true`。登记成功后用 `/relay/tickets` 申请含 `session`、`node` 和 `switch: true` 的主控票据。对交易所节点，通过 `/relay/exchange` 在原会话内准备线路，保留节点代次和启动标识。消费仍归会话发起方。
3. 主控向 `/relay/handoff` 提交 `session` 和 `node`，交易所节点还需 `generation` 和 `boot`。服务复核节点授权和登记后签发 10 秒内有效的一次性许可。原传输断开时，被控端通过本地 `session.handoff` 领取许可。服务原子消费许可并复核原双方和目标节点，仅允许在获准节点上继续原桌面会话。过期、重复领取或撤权后均不能据此重连。

[内核换线流程](../../account/kernel/id_switch.go)

### 节点登记

设备提交 `name`、`address`、`region` 和 `carrier`。服务只返回 `node`、`token`、`expiresAt`。内核核对本次已连接的账号服务器来源，在本地生成 Docker、systemd 和前台命令，禁止执行服务端提供的任意文本。

节点进程通过 `POST /node-enrollment/personal/prepare` 读取公开计划，在本地生成身份，再用 `POST /node-enrollment/personal/redeem` 提交登记证明。一次性令牌在成功兑换时消耗。中断后检查已有凭据和服务状态，再决定恢复或重新签发。[部署流程](../../relay/README.md#个人节点一行部署)

### 互助概览与操作

以 `{"action":"read"}` 获取 [RelayHub](../../account/wire/relay_hub.go)。`available`、`held`、`earned`、`spent` 和平台配额以字节的十进制字符串表示。`platformReported` 区分没有回执和确实为零。`mine` 属于当前账号，`plaza` 与 `leaders` 仅包含允许公开的字段。缺失测量值保留空值。

所有变更都要提供非负 `revision`。写入成功后以最新返回为准。`device_conflict` 表示需要重读版本，避免用旧命令覆盖刚更新的规则。

| `action` | 版本与字段 |
| --- | --- |
| `check` | 当前节点的 `revision` 与 `node`。读取返回的探测状态，操作被接受不保证探测成功 |
| `share` | 节点版本、`node`、`enabled`。开启需本人确认，`consent` 与选择一致 |
| `consume` | `consumptionRevision`、`enabled`。开启必须显式同意消费 |
| `priority` | `priorityRevision`、`enabled`。只控制 `qualityFirst`，不授予消费权 |
| `favorite` | `preferences.revision`、`node`、`enabled`。收藏对象须是可供本账号收藏的节点 |
| `region` | `preferences.revision`、`region`。空值恢复自动选择 |
| `guard` | `preferences.revision`、`enabled` 与 `threshold`。开关代表仅免费路线，阈值为正整数字节字符串，最大 1 TiB |

例如，使用本次实际读取的偏好版本替换示例中的 7，设置文件和映射仅用直连与自有节点。

```json
{"action":"guard","revision":7,"enabled":true,"threshold":"524288000"}
```

### 调度和分段

`ExchangeRequest.operation` 包括 `inventory`、`list`、`quality`、`probe`、`prepare`、`host` 和 `viewer`。按发起角色、会话或协助邀请、目标、节点代次和进程实例检查。`sample` 的 RTT 和抖动单位为微秒，丢包和负载以千分比计。质量数据不构成授权。

文件与映射的许可还要检查 `purpose`、`estimate`、目标、节点、计量类型、设置版本及两次确认条件。[许可判定](../../account/wire/traffic_guard.go)与回执处理分别解决能否开始和应当结算多少。双端回执的具体边界见[中继计量协议](../relay-protocol.md#计量连接和回执)。

## 6. 错误与重试

```json
{"error":{"code":"rate_limited","message":"操作过于频繁，请稍后再试","retryAfter":30}}
```

按结构化 `error.code` 分支。`retryAfter` 为可选秒数。`serverTime` 和 `challenge` 在需要时由外层返回。不要从自然语言错误文本推断是否已经完成写入。

| HTTP | 错误码 | 处理 |
| --- | --- | --- |
| 400 | `bad_request`、`clock_skew` | 校验参数和时间，修正后重新构造请求 |
| 401 | `bad_signature`、`device_revoked`、`invalid_credentials`、`totp_required`、`totp_invalid` | 复核登记和当前验证步骤。已撤销时停止使用旧身份 |
| 403 | `account_disabled`、`email_unverified`、`not_allowed`、`denied`、`totp_setup_required` | 处理权限、邮箱和两步验证要求，尊重拒绝结果 |
| 404 | `not_found`、`target_unavailable` | 重新确认目标和可见范围 |
| 409 | `device_conflict`、`device_limit`、`no_route`、`capacity`、`replay` | 先重读状态，检查设备、版本、线路和请求唯一性 |
| 410 | `expired`、`token_invalid` | 放弃当前已失效凭据 |
| 426 | `client_too_old` | 升级客户端 |
| 428 | `pow_required`、`pow_invalid` | 按新的挑战和用途完成证明 |
| 429 | `rate_limited`、`quota_exceeded` | 遵守等待时间，检查当天配额与未释放预留 |
| 502、503 | `upstream_error`、`relay_unavailable`、`unavailable` | 检查服务或中继可用性，按条件退避或改选健康节点 |

网络中断后，查询和写入要区别处理。对于登记、权限变更、结束会话、扣费等可能已经产生结果的操作，先按对象和请求标识查询结果。仅对有幂等保证且允许重试的步骤重试。
