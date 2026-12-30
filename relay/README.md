# 部署 QuietDesk 中继

选个人节点时从账号生成一行部署命令。完全离线的手动节点可以使用独立的接入码。两种用途使用同一个中继程序，凭据和运行目录各自管理。

[个人节点与流量规则](../docs/relay.md) · [转发协议](../docs/relay-protocol.md)

## 准备服务器

- 选择两端都可主动访问的 amd64 或 arm64 服务器。平台计量节点支持 Linux、macOS 和 Windows。下列独立 Linux 部署包仍可用于手动配置。
- 在云安全组及主机防火墙开放主端口 `7443/TCP`、`7443/UDP` 和辅助端口 `7444/UDP`。辅助端口供中继观测另一条公网映射，主端口为 P 时使用 P+1。缺少辅助端口不影响正常中继，但可能降低部分网络的打洞成功率。TCP 承载服务鉴权、登记及可靠转发，UDP 承载加密媒体。两台客户端只需能出站到节点。
- 准备稳定的 IP 或域名。可由脚本为固定 IP 生成带 SAN 的自签证书，或提供匹配域名的现有证书链和私钥。普通 HTTP 反向代理无法承载该服务。使用网关时要能透传 TCP 字节流和 UDP 数据报。
- 从 [QuietDesk Releases](https://github.com/nXiaoK/QuietDesk/releases) 下载节点包，按同一发行版的 `SHA256SUMS.txt` 核对归档。选择适合你的部署方式。

| 方式 | 使用的包或文件 | 依赖 |
| --- | --- | --- |
| 一键脚本 | `QuietDesk-Relay-<版本>-Docker-Deploy.tar.gz` 中的 `quietdesk-relay.sh` 和 `compose.image.yaml` | Linux，Docker Engine，Docker Compose 插件 |
| Docker Compose | 同一部署包的 `deploy.sh` 与 `compose.image.yaml`，或含源码的 `QuietDesk-Relay-<版本>-Docker.tar.gz` | Docker Engine 与 Compose v2.20+，源码方式还需能构建容器镜像 |
| 独立程序 | `QuietDesk-Relay-<版本>-linux-amd64.tar.gz` 或 `-linux-arm64.tar.gz` | Linux，证书、状态目录和专用系统账户。用 systemd 时可采用包内服务模板 |

## 个人节点一行部署

1. 在「流量与节点」或网页「节点与广场」点「添加我的节点」。填名称和可公开访问的地址，例如 `relay.example.com:7443`。可选的地区、运营商会随公开节点展示。不要写联系方式、内网主机或账号。
2. 选 Docker、systemd 或前台命令，生成并复制。15 分钟内在该节点主机的私密终端中执行，避免写入可共享的历史或日志。服务地址必须为节点信任的 HTTPS。请使用与账号服务配套的程序或镜像。
3. 账号登记仅连接 `https://desk.xiaok.eu.org`。旧命令中的其他服务地址会在读取令牌前被拒绝。独立接入码模式无需账号。命令通过标准输入把令牌交给 `quietdesk-relay enroll`。中继本地生成 TLS 证书、接入凭据和回执签名密钥，从服务端取得票据校验公钥。令牌只能成功兑换一次。为同一地址重新签发会使先前未用的命令失效。
4. 回到「我的节点」核对登记、TLS 连通和 UDP 支持。节点默认仅自用。通过探测后，可按需要打开公开互助、设置限速、时段和月上限，并完成站点要求的审核。

### Docker 方式

需要可运行 Docker 且能访问 `ghcr.io/nxiaok/quietdesk-relay:latest` 的主机。命令先用一次性容器登记并写入命名卷，成功后用独立的 `serve` 容器运行，重启策略为 `unless-stopped`。卷名和容器名都是 `quietdesk-节点ID`。主端口按所填地址同时映射 TCP 和 UDP。主端口低于 65535 时还映射下一 UDP 端口。

若已注册但启动时端口冲突，请保留卷，先检查同名容器和监听端口。已有容器可在修复后启动。仅完成登记且尚未创建容器时，用原命令中 `&&` 后的 `docker run … serve` 部分。不要在已登记的卷上重复兑换。更新或换机前记录精确镜像版本并备份卷。

### systemd 方式

在支持 systemd 和动态服务用户的 Linux 中，用发行包里的本机架构程序。首次安装到空位置时，以管理员身份将可执行文件放在 `/usr/local/bin/quietdesk-relay`，属主 root、权限 `0755`。已有文件时先核对版本和正在使用它的其他节点。然后在私密的管理员终端执行界面生成的整行命令。

生成的 `enroll --install-systemd 节点ID` 会在兑换前核对服务名，拒绝替换已有单元。新服务名为 `quietdesk-节点ID.service`，采用动态用户、专用状态目录和开机启动。systemd 在收到监听就绪通知后才报告启动完成。服务单元只保留 `serve --dir` 和运行选项，令牌不会写入单元。

把示例 `r123` 换成界面中登记的节点 ID。下面的命令只检查状态。

```sh
node=r123
systemctl is-enabled "quietdesk-$node.service"
systemctl is-active "quietdesk-$node.service"
systemctl show "quietdesk-$node.service" -p SubState -p NRestarts
journalctl -u "quietdesk-$node.service" -n 40 --no-pager
```

- 登记已完成、状态仍在 `/var/lib/quietdesk-节点ID` 且尚未安装单元时，可使用 `sudo /usr/local/bin/quietdesk-relay serve --install-systemd r123`。必须是原节点 ID 和原目录。若以前在这台机器使用临时服务，先检查它已停止并释放原端口。
- 单元已写入但启动失败时，查看日志，核对端口、二进制路径和目录权限。修复后用 `sudo systemctl daemon-reload` 和 `sudo systemctl enable --now quietdesk-r123.service`。避免把注册命令放进 `ExecStart`。
- 动态用户的状态目录可能由 systemd 链接到 `/var/lib/private`。备份时确保包含链接指向的真实数据。不要手动删除链接或把凭据改成所有用户可读。

### 前台方式和检查

已安装程序的终端可选前台命令。默认状态目录为当前目录下的 `relay-state`，可用 `--dir` 指定独立绝对路径。首次启动后沿用原路径。只验证登记结果可用 `quietdesk-relay serve --dir /完整路径 --check-config`。重启用 `quietdesk-relay serve --dir /完整路径`。检查时不要让多个进程同时写入同一份状态。

默认健康接口位于 `127.0.0.1:9091/healthz`。个人节点主端口本身为 9091 时，健康检查改用 9092。多个节点部署在同一台主机时还要避免回环监听冲突，可分别使用容器的独立网络空间。启动后先验证健康与登记，再考虑公开。

### 一行部署的证书到期预警

自签证书有效期一年。建议每天从节点本机或容器内读取 `/healthz`。`tlsDaysRemaining` 是正在提供服务的证书剩余天数，不足一天向上取整，0 表示已到期。剩余时间不超过 30 天时，`tlsExpiryWarning` 为 `true`，请安排维护窗口。只更换磁盘文件不会更新进程已加载的证书。

节点按叶证书指纹验证身份，重新签发会改变指纹。当前版本只预警，不自动换证。`serve` 复用原身份，`enroll` 拒绝覆盖已有的 `credentials`。不要删除原目录或单独替换证书。需要无中断迁移时，可提前用另一公网地址或端口和独立状态目录注册新节点，完成探测及必要的共享审核，确认客户端可用后再停接旧节点的新会话，等现有会话结束后退役旧节点。新节点有独立 ID，原节点的登记及历史账项不会迁到新 ID。

## 离线节点的一键脚本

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

## 手动配置独立 Linux 程序和 systemd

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

## 端口与健康检查

- **主端口。** TCP 和 UDP 使用同一个对外数字端口。只有 TCP 可达时客户端仍可尝试可靠传输。
- **多核 UDP 转发。** Linux（amd64、arm64）上节点在主 UDP 端口按 CPU 核数（最多 8 个）打开共享端口的套接字，内核按来源地址把客户端分到各套接字，各由一个线程转发，同一客户端的包顺序不变。无需配置，对外端口不变。其他平台仍用单个套接字。
- **可选第二个 UDP 端口。** 节点可尝试在监听端口 `P+1` 观察第二个 NAT 映射。原生部署开放 `P+1/UDP` 即可。Docker 需额外发布容器内的 `7444/udp`，例如外部端口为 `443` 时添加 `"444:7444/udp"`，并放行 `444/UDP`。是否成功打洞还取决于网络和双方配置。
- **健康检查。** 默认只监听 `127.0.0.1:9091`。直接部署用 `curl --fail http://127.0.0.1:9091/healthz`，下例检查使用 Compose 的容器。健康响应提供连接、登记、隧道、UDP 租约和流量计数。原生程序可用 `--health ''` 关闭健康检查。

```sh
docker compose -f compose.image.yaml ps
docker compose -f compose.image.yaml exec -T relay wget -qO- http://127.0.0.1:9091/healthz
docker compose -f compose.image.yaml logs --tail 100 relay
```

容量排查时，查看 `slotsUsed` 和 `slotCapacity`。每条物理 TLS 连接和每条复用逻辑流各占一个名额，同一桌面可同时占用多个名额。`pendingTunnels` 是待接通的通道数。`slotRejections`、`forwardedDatagramBytes`、`rateLimitedDatagrams` 分别累计本次启动以来因满载拒绝的请求数、成功转发的 UDP 负载字节和因限速丢弃的数据报数。

本机 `/healthz` 中的 `udpReaders` 表示仍在运行的主端口收包协程数，`udpProbeReader` 表示辅助端口收包协程是否在运行。主端口全部停止时不再声明 UDP 能力。观察一段时间内 `udpReadErrors`、`udpWriteErrors` 和 `rateLimitedDatagrams` 各自的增量，可以区分套接字错误与限速丢包。`lastUdpForwardUnix` 为最近一次向对端成功写入媒体数据报的 Unix 秒数，尚未转发时省略。它不能证明终端已经收到或解码。

systemd 部署可用 `systemctl status quietdesk-relay` 和 `journalctl -u quietdesk-relay`，结合健康状态核对是否在运行。若 TCP 正常而 UDP 打洞失败，检查防火墙和 NAT，尤其是会改写客户端来源地址的 rootless 网络或代理。

## 让客户端接入

1. 账号节点在桌面「流量与节点」管理。使用独立接入码时，从桌面「设置与账号 → 自建中继 → 添加中继」进入，手机打开「我的 → 自建中继」。登录前后都能操作。接入码只用于该中继，不会上传至账号服务、自动发布或参与平台计费。需要时填写 `tls://服务器地址:端口` 和节点接入码。IPv6 使用 `tls://[IPv6地址]:端口`。
2. IP 或自签节点应通过独立渠道核对完整的叶证书 SHA-256 指纹。使用公共 CA 时应与主机名匹配。更换已固定的证书后重新核对。
3. 共享端在对应节点完成登记。手动连接需要目标的中继设备标识、节点接入凭据和桌面配对方式。设备 ID 连接使用账号服务签发的目的受限票据。
4. 查看会话实际控制和视频路径。媒体可经中继，也可在双方支持且验证成功时打洞直连。节点能观察连接元数据，端点负责桌面内容加密。保护证书私钥、接入码、用量密钥和设备登记备份。

## 备份、证书轮换与回退

- 停止服务后备份状态目录和证书目录或两个命名卷，保留属主、权限和旧镜像摘要／程序版本。重启会中断活动中继会话。升级或重装应复用同一套接入码与登记。
- 管理脚本按默认目录备份，并保留升级前的镜像。手工 Compose 部署可使用已保留的镜像摘要重新部署。独立程序部署可在停止服务后换回已备份的二进制，再核对原状态格式能否由该版本读取。
- 续期证书后，重新运行带证书路径的部署命令，或替换独立服务的证书文件并重启。确认 SAN、有效期和新 SHA-256 指纹，将其与使用固定证书的客户端逐一核对。
- 使用 `docker compose down` 可停止并移除容器、保留数据卷。避免把 `down -v`、删除卷或清空登记用于排障。状态不兼容时根据版本说明迁移或从备份恢复。
- `--max-connections` 默认限制 1024 个连接，`--max-devices` 默认为 4096。`--max-devices` 分别限制接入码的归属登记和票据的在线登记。达到上限后节点会拒绝新的相应操作。可在确认主机资源后调整上限。
