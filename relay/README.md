# QuietDesk 自托管中继节点部署

QuietDesk 中继是独立的 Linux 服务。它让不能直接互访的设备通过同一个节点建立远控连接。Mac 和 Android 可以登记到自托管节点并作为共享端，也可作为主控端。Windows 可通过账号同步的节点进行主控或被控连接，还可手动填写节点进行一次主控连接。iOS / iPadOS 可在普通设备记录中选择节点连接共享端。

## 准备服务器

- 选择两端都可主动访问的 Linux amd64 或 arm64 服务器。一个节点即可开始使用。
- 在云安全组及主机防火墙开放主端口 `7443/TCP`、`7443/UDP` 和辅助端口 `7444/UDP`。辅助端口供中继观测另一条公网映射，主端口为 P 时使用 P+1。缺少辅助端口不影响正常中继，但可能降低部分网络的打洞成功率。TCP 承载服务鉴权、登记及可靠转发，UDP 承载加密媒体。两台客户端只需能出站到节点。
- 准备稳定的 IP 或域名。可由脚本为固定 IP 生成带 SAN 的自签证书，或提供匹配域名的现有证书链和私钥。普通 HTTP 反向代理无法承载该服务。使用网关时要能透传 TCP 字节流和 UDP 数据报。
- 从 [QuietDesk Releases](https://github.com/nXiaoK/QuietDesk/releases) 下载节点包，按同一发行版的 `SHA256SUMS.txt` 核对归档。选择适合你的部署方式。

| 方式 | 使用的包或文件 | 依赖 |
| --- | --- | --- |
| 一键脚本 | `QuietDesk-Relay-<版本>-Docker-Deploy.tar.gz` 中的 `quietdesk-relay.sh` 和 `compose.image.yaml` | Linux，Docker Engine，Docker Compose 插件 |
| Docker Compose | 同一部署包的 `deploy.sh` 与 `compose.image.yaml`，或含源码的 `QuietDesk-Relay-<版本>-Docker.tar.gz` | Docker Engine 与 Compose v2.20+，源码方式还需能构建容器镜像 |
| 独立程序 | `QuietDesk-Relay-<版本>-linux-amd64.tar.gz` 或 `-linux-arm64.tar.gz` | Linux，证书、状态目录和专用系统账户。用 systemd 时可采用包内服务模板 |

## 接入管理端自动更新

本节适用于登记到 QuietDesk 账号管理端的平台中继。Linux amd64 和 arm64 节点通过已有的票据与用量心跳凭据领取更新。更新时只访问管理端；首次部署前请让超级管理员将官方签名版本同步至「平台中继」。[管理端配置及版本检查](../server/README.md#平台中继集中更新)

- **后台一键登记的 Docker 节点**：新安装已带更新器。旧节点使用管理页面的迁移命令一次，保留原 TLS 地址、凭据和状态卷。迁移前需已配置用量密钥。
- **自行运行的 Docker / 1Panel 平台节点**：从管理页「旧节点首次启用托管更新」下载本架构的离线 Docker 镜像，传到节点后执行 `docker load -i <镜像文件>`。在原 Compose 项目或 1Panel 中选择导入的 `quietdesk-relay-bootstrap:<版本>-<架构>`，保留已有端口、授权参数和两个卷，使用本地镜像重建容器（Compose 可用 `docker compose up -d --pull never relay`）。保留已有的 `--usage-url` 和 `--usage-key-file`。采用镜像默认入口和参数时，可设置 `QUIETDESK_RELAY_USAGE_URL=https://管理域名/api/v1/relay/usage` 并把管理端为该节点签发的私有用量密钥挂载到 `/etc/quietdesk-relay/usage-key.txt`，仅允许容器服务用户读取。更新器在原状态卷的 `updates/` 保存已验证程序。
- **独立二进制 / systemd**：从同一页下载本架构中继程序，在维护窗口替换原可执行文件，沿用原有证书、票据公钥、节点 ID、用量地址和密钥参数。启动参数加上 `--update-dir /var/lib/quietdesk-relay/updates`，或设置 `QUIETDESK_RELAY_UPDATE_DIR`。目录应由服务用户独占读写（0700），所在文件系统应允许执行。可用 `quietdesk-relay --version` 查看指定文件版本，实际在跑的版本以管理端心跳为准。

### 管理端出站代理

在「平台中继」展开目标节点，超级管理员可以单独设置「管理端出站代理」。代理只承载节点到管理端的 HTTPS 心跳、用量上报和程序下载。客户端的 TCP、UDP 中继、管理端对节点的入站探测和 Docker 镜像仓库访问沿用各自的网络配置。

- 后台一键安装的节点无法直连管理端时，先保存代理，再点该节点的「生成迁移命令」，到原宿主机运行。新装节点可在「安装与迁移」直接填写代理。宿主机和容器都要能访问代理，HTTP 代理需允许 CONNECT 到管理端的 HTTPS 端口。
- 独立程序可用 `--management-proxy http://proxy.example.com:3128`，Docker Compose 可设置 `QUIETDESK_RELAY_MANAGEMENT_PROXY=http://proxy.example.com:3128` 后重建原服务。支持 HTTP、HTTPS、SOCKS5 和 SOCKS5H，地址必须带端口，不含账号、密码或路径。SOCKS5 通过代理解析管理域名。填 `direct` 可显式直连。未指定时遵循中继进程的 `HTTPS_PROXY` 和 `NO_PROXY`，宿主机 Docker 守护进程的代理设置不会传给中继。
- 节点会先通过新线路发送签名心跳，管理端确认后才切换。试连失败会保留原线路并重试。配置了 `--update-dir` 的节点会在该私有目录保存通过验证的线路，重启后优先恢复。更换启动代理或执行带代理设置的迁移可重新指定首次连接线路。没有更新目录时，重启先使用本机配置，再通过心跳取回管理端设置。
- 保存空地址会要求节点试连并切回直连。未设置过代理的节点保留本机设置。管理端显示的确认结果来自最近一次有效心跳，容器本地 `/healthz` 的 `managementReady` 为 true 表示最近 90 秒内管理端已响应。

只用接入码、未登记到管理端的私人中继可继续按以下方式安装和升级。

## 一键脚本

<a id="一键脚本推荐"></a>

在 `Docker-Deploy` 包的解压目录执行下列命令。将示例 IP 替换为服务器实际公网 IPv4 或 IPv6，IPv6 在 `--ip` 后直接填地址。

```sh
sudo sh quietdesk-relay.sh install --ip 203.0.113.10
```

省略 `--ip` 时，脚本会尝试通过公网 IP 查询服务或本机网卡识别地址，按提示确认。显式传入地址可跳过外部查询。默认目录为 `/opt/quietdesk-relay`，端口为 `7443`。首次安装可用 `--port` 选 TCP 和 UDP 端口，用 `--dir` 选专用空目录。升级沿用首次配置。使用新版 `quietdesk-relay.sh upgrade` 时，即使镜像版本相同，也会为空闲的旧节点补齐辅助端口映射。若有活动或待接通会话，脚本退出并保留原服务。重建会短暂中断节点注册，请在维护窗口执行。平台一键安装的 `quietdesk-enrolled-relay-…` 容器应使用管理端的「补齐辅助 UDP 映射」命令。

| 命令 | 操作 |
| --- | --- |
| `sudo sh quietdesk-relay.sh info` | 在终端显示服务地址、节点接入码、证书 SHA-256 指纹及状态 |
| `sudo sh quietdesk-relay.sh upgrade` | 备份身份数据，再升级镜像并验证服务健康。新镜像启动失败时尝试回退 |
| `sudo sh quietdesk-relay.sh rollback` | 回到最近一次升级前保留的镜像 |
| `sudo sh quietdesk-relay.sh uninstall` | 移除服务，默认保留原证书、接入码、登记和备份。交互式卸载会另行询问是否清除这些数据 |

`uninstall --purge` 会永久删除节点身份、登记和备份。仅在明确退役节点时按交互提示确认。安装或升级后，从可信渠道向使用者提供节点地址、接入码和完整证书指纹。接入码只应出现在管理员自己的私有终端与交付渠道。

## Docker Compose

### 使用已发布镜像

在轻量部署包解压目录运行。脚本拉取匹配架构的 `ghcr.io/nxiaok/quietdesk-relay`，准备节点证书和接入码，再等待健康检查。

```sh
sh deploy.sh --ip 203.0.113.10
```

自定义外部端口时，在部署及后续手工运维时沿用 `QUIETDESK_RELAY_PORT`。例如 `QUIETDESK_RELAY_PORT=443 sh deploy.sh --ip 203.0.113.10` 同时映射 `443/TCP`、`443/UDP` 和 `444/UDP`，容器内监听 `7443` 和 `7444/UDP`。直接运行 Compose 时须同时设置 `QUIETDESK_RELAY_PROBE_PORT=444`，脚本会自动计算。主端口为 65535 时，脚本只映射主端口。如果 GHCR 包为私有，部署账户需已有镜像读取权限。

默认拉取 `latest`。需要精确固定时，可将 `QUIETDESK_RELAY_IMAGE` 设为对应发行的 `sha-<完整提交号>` 标签或 `ghcr.io/nxiaok/quietdesk-relay@sha256:<镜像摘要>`，并使用与该镜像配套的部署文件。

### 使用源码包或已有证书

含 `compose.yaml` 的源码包默认构建本地镜像。解压后运行同一条 `sh deploy.sh --ip 203.0.113.10`。从源码目录改用已发布镜像时，在其后续参数前加入 `--pull`。

已有域名证书时，用证书链和私钥路径替代 `--ip` 参数。续期后用同样方法更新容器中的证书副本。证书私钥放在仅服务账户或部署者可读的目录。

```sh
sh deploy.sh /path/to/fullchain.pem /path/to/privkey.pem
```

默认项目名为 `quietdesk-relay`。状态卷 `quietdesk-relay_state` 保存接入码和 `devices.json`，证书卷 `quietdesk-relay_tls` 保存证书和私钥。容器以 `65532:65532` 运行。若使用自定义项目名，要在后续操作中沿用该项目名和卷。

轻量包部署后的管理员核对命令如下。源码包将文件名替换为 `compose.yaml`。指纹和公开证书可以私下交付，接入码只在私有终端查看。

```sh
docker compose -f compose.image.yaml exec -T relay openssl x509 -in /etc/quietdesk-relay/fullchain.pem -noout -fingerprint -sha256
docker compose -f compose.image.yaml exec -T relay openssl x509 -in /etc/quietdesk-relay/fullchain.pem -outform PEM > node-certificate.pem
docker compose -f compose.image.yaml exec -T relay cat /var/lib/quietdesk-relay/access.key
```

## 独立 Linux 程序和 systemd

解压与主机架构对应的包，内有 `quietdesk-relay`、`quietdesk-relay.service`、`manifest.json` 和部署说明。把程序安装到 `/opt/quietdesk-relay/quietdesk-relay`。创建无登录权限的专用系统账户和组 `quietdesk-relay`，将证书链和私钥放在 `/etc/quietdesk-relay/`，确保服务账户可读。准备服务账户所有的 `/var/lib/quietdesk-relay/`，目录权限设为 `0700`。

首次部署时，在该账户可写的状态目录生成 32 字节随机接入码，保存为 `access.key`，权限为 `0600`。下例只在文件缺失时生成接入码，需以目录所属账户运行。

```sh
cd /var/lib/quietdesk-relay
umask 077
test -e access.key || openssl rand -hex 32 > access.key
```

要直接前台运行，以服务账户执行以下命令。使用 systemd 时可把包内模板安装到 `/etc/systemd/system/quietdesk-relay.service`，按实际端口和路径调整 `ExecStart`，再执行 `sudo systemctl daemon-reload` 和 `sudo systemctl enable --now quietdesk-relay`。正式监听前，可在相同命令上加 `--check-config`，用服务账户校验证书、密钥和节点配置。两种启动方式择一运行。直接启动时请显式指定端口，程序本身的默认监听端口为 `443`，与容器和模板的 `7443` 不同。

```sh
/opt/quietdesk-relay/quietdesk-relay \
  --listen :7443 \
  --cert /etc/quietdesk-relay/fullchain.pem \
  --key /etc/quietdesk-relay/privkey.pem \
  --access-key-file /var/lib/quietdesk-relay/access.key \
  --state /var/lib/quietdesk-relay/devices.json
```

## 平台中继票据

在账号服务管理后台的「平台中继」复制公钥文件内容，并取得账号服务的 `serverID`。公钥文件每行由 `kid`、空格和无填充 base64url 编码的 Ed25519 公钥组成。可同时装入多把公钥，空行及以 `#` 开头的行会被忽略。签发私钥留在账号服务。

下方命令通过 Compose 部署票据专用节点。

```sh
sh deploy.sh --ticket-key-file /path/to/ticket-public-keys.txt \
  --ticket-issuer '<账号服务 serverID>' --node-id r1 --no-access-key \
  --ip 203.0.113.10
```

有正式证书时，用证书链和私钥路径替换最后一行。轻量部署包使用配套镜像，源码部署可加 `--pull` 改用镜像。若要兼容已用接入码的客户端，首次添加票据参数时可省略 `--no-access-key`，或明确使用 `--with-access-key`。续期证书和更新公钥时沿用已存的鉴权模式。票据专用模式会禁用现有接入码，同时保留原接入码和设备登记，以便将来明确启用双鉴权。这个模式使用支持票据部署的新镜像。

部署后，把对外可达的 `tls://地址:端口`、节点 ID、可选叶证书 SHA-256 指纹填入账号后台，并运行健康检查。部署源码也可将中继放入账号服务的可选 Compose 配置。 [账号服务部署](../server/README.md#可选平台中继)

下方命令使用独立 Linux 程序部署票据专用节点。

```sh
/opt/quietdesk-relay/quietdesk-relay \
  --listen :7443 \
  --cert /etc/quietdesk-relay/fullchain.pem \
  --key /etc/quietdesk-relay/privkey.pem \
  --ticket-key-file /etc/quietdesk-relay/ticket-public-keys.txt \
  --ticket-issuer '<账号服务 serverID>' \
  --node-id '<中继节点 ID>'
```

两种鉴权可在同一节点同时启用，并独立登记设备。票据登记仅驻留内存。启用接入码时继续通过 `--state` 保存接入码设备的归属登记。票据节点的健康响应增加 `acceptedTickets`、`rejectedTickets`，分别统计通过与未通过票据鉴权的请求。协议行为见 [中继协议](../docs/relay-protocol.md#平台中继票据)。

### 限速与用量上报

在账号后台登记中继时，页面显示一次该节点的用量密钥。已登记的节点可在「平台中继」补发用量密钥。把 64 个十六进制字符保存到仅运行中继的账号可读写的常规文件，权限使用 `0600`。在上面的独立程序命令中添加这两个参数。

```sh
--usage-url https://account.example.com/api/v1/relay/usage \
--usage-key-file /etc/quietdesk-relay/usage-key.txt
```

账号服务须提供中继系统信任的 HTTPS 证书。节点每分钟上报一次，网络故障时在内存中累积待确认的用量。退出前尝试上报一次。后台健康检查显示 `rate1` 能力时可以启用票据限速，显示 `usage1` 时可以启用每日流量上限。两项默认都是 0，表示不限。每日上限以 UTC 为界，达到上限后禁止签发新的主控票据，存续电路继续工作。启用用量上报的节点可以在后台查看当日用量。 [账号服务配额](../server/README.md#平台中继用量与配额)

用量上报的周期与票据签发各自生效。对照后台的节点健康与当天已上报字节检查上报中断，同时核对账号服务连通性、时钟及密钥文件权限。强制停止进程时，尚在内存的用量可能丢失。规划容量时，在目标部署环境分别测量限速和不限速电路的吞吐、错误和资源占用。[监控指标](../server/README.md#容量规划和监控)

### 更新票据公钥

在账号服务轮换票据签发密钥后，从管理后台重新导出有效的公钥列表。用原签发方、节点 ID、证书和部署方式重跑 `deploy.sh`，把更新后的公钥文件传给 `--ticket-key-file`。独立程序替换公钥文件后重启。更新时保留仍可能存在有效票据的旧公钥。被控票据最长有效 24 小时，可在确认旧票据到期后移除对应公钥。

账号服务在轮换命令完成后立即使用新签发密钥。在维护窗口内尽快更新各节点，并在后台确认节点可用且签发密钥提示已消失。重新创建中继容器会中断该节点上现有的连接。

## 端口与健康检查

- **主端口。** TCP 和 UDP 使用同一个对外数字端口。只有 TCP 可达时客户端仍可尝试可靠传输。
- **多核 UDP 转发。** Linux（amd64、arm64）上节点在主 UDP 端口按 CPU 核数（最多 8 个）打开共享端口的套接字，内核按来源地址把客户端分到各套接字，各由一个线程转发，同一客户端的包顺序不变。无需配置，对外端口不变；其他平台仍用单个套接字。
- **可选第二个 UDP 端口。** 节点可尝试在监听端口 `P+1` 观察第二个 NAT 映射。原生部署开放 `P+1/UDP` 即可。Docker 需额外发布容器内的 `7444/udp`，例如外部端口为 `443` 时添加 `"444:7444/udp"`，并放行 `444/UDP`。是否成功打洞还取决于网络和双方配置。
- **健康检查。** 默认只监听 `127.0.0.1:9091`。直接部署用 `curl --fail http://127.0.0.1:9091/healthz`，镜像部署在容器内执行命令如下。健康响应提供连接、登记、隧道、UDP 租约和流量计数。原生程序可用 `--health ''` 关闭健康检查。

```sh
docker compose -f compose.image.yaml ps
docker compose -f compose.image.yaml exec -T relay wget -qO- http://127.0.0.1:9091/healthz
docker compose -f compose.image.yaml logs --tail 100 relay
```

容量排查时，查看 `slotsUsed` 和 `slotCapacity`。每条物理 TLS 连接和每条复用逻辑流各占一个名额，同一桌面可同时占用多个名额。`pendingTunnels` 是待接通的通道数。`slotRejections`、`forwardedDatagramBytes`、`rateLimitedDatagrams` 分别累计本次启动以来因满载拒绝的请求数、成功转发的 UDP 负载字节和因限速丢弃的数据报数。

本机 `/healthz` 中的 `udpReaders` 表示仍在运行的主端口收包协程数，`udpProbeReader` 表示辅助端口收包协程是否在运行。主端口全部停止时不再声明 UDP 能力。观察一段时间内 `udpReadErrors`、`udpWriteErrors` 和 `rateLimitedDatagrams` 各自的增量，可以区分套接字错误与限速丢包。`lastUdpForwardUnix` 为最近一次向对端成功写入媒体数据报的 Unix 秒数，尚未转发时省略。它不能证明终端已经收到或解码。

启用用量心跳后，管理端可显示这些指标。名额使用超过 75% 时，服务端逐步降低新宿主分配权重。已有登记继续使用原节点。旧节点未报告容量，或心跳超过 90 秒未更新时，不使用这项权重。

systemd 部署可用 `systemctl status quietdesk-relay` 和 `journalctl -u quietdesk-relay`，结合健康状态核对是否在运行。若 TCP 正常而 UDP 打洞失败，检查防火墙和 NAT，尤其是会改写客户端来源地址的 rootless 网络或代理。

## 让客户端接入

1. 在 Mac 的「网络与线路 → 自托管中继」或移动端「设置 → 自建中继节点」添加 `tls://服务器地址:端口` 并输入接入码。IPv6 地址写成 `tls://[IPv6地址]:端口`。
2. IP / 自签节点需要固定其公开叶证书。客户端探测后，将完整 SHA-256 指纹与管理员核对，也可在支持的客户端导入公开叶证书。公共 CA 域名节点可用系统信任。更新已固定的证书后需在客户端重新核对并更新。
3. 开启 Mac 或 Android 共享，让它登记到同一节点，取得其「中继设备标识」。Windows 被控端须先在账号网页添加节点，在 Windows「账号中继」开启被控登记并设置本机配对码，再启动共享。Windows 主控可在「新建连接 → 手动中继…」单次填写节点，也可使用账号同步节点。主控端新建连接，选择此节点和中继策略，填入该设备标识和 QuietDesk 桌面配对码，或在受支持的桌面被控端走审批。节点接入码、设备标识和桌面配对是三项不同信息。
4. 检查会话线路。控制流经节点，UDP 媒体可通过节点，也可在双方同意且验证通过后直连。需要保持媒体也从节点转发时，关掉 UDP 打洞。

节点处理服务鉴权与转发，可见连接元数据。桌面内容、声音、按键和文件由客户端端到端加密。接入码和证书私钥属于节点敏感数据，设备登记和备份也需用同等的访问范围保管。

## 备份、证书轮换与回退

- 停止服务后备份状态目录和证书目录或两个命名卷，保留属主、权限和旧镜像摘要／程序版本。重启会中断活动中继会话。升级或重装应复用同一套接入码与登记。
- 管理脚本按默认目录备份，并保留升级前的镜像。手工 Compose 部署可使用已保留的镜像摘要重新部署。独立程序部署可在停止服务后换回已备份的二进制，再核对原状态格式能否由该版本读取。
- 续期证书后，重新运行带证书路径的部署命令，或替换独立服务的证书文件并重启。确认 SAN、有效期和新 SHA-256 指纹，将其与使用固定证书的客户端逐一核对。
- 使用 `docker compose down` 可停止并移除容器、保留数据卷。避免把 `down -v`、删除卷或清空登记用于排障。状态不兼容时根据版本说明迁移或从备份恢复。
- `--max-connections` 默认限制 1024 个连接，`--max-devices` 默认为 4096。`--max-devices` 分别限制接入码的归属登记和票据的在线登记。达到上限后节点会拒绝新的相应操作。可在确认主机资源后调整上限。
