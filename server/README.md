# QuietDesk 账号服务部署

账号服务管理登录、设备目录和公共网络。桌面、输入、剪贴板和文件通过 QuietDesk 的连接传输。账号服务承担认证、授权、信令和管理操作。普通设备 ID 会话若另行启用会后留言，留言正文由账号服务暂存并交给指定设备。[会后留言与隐私](../docs/security.md#会话截图与会后留言)

## 准备服务器

- 使用 Linux amd64 或 arm64、Docker Engine 和支持 `up --wait` 的 Docker Compose 插件。使用独立部署账号和固定的 Compose 项目名。
- 准备账号服务及 Headscale 的公开 HTTPS 地址，例如 `https://desk.example.com` 和 `https://mesh.example.com`。两个证书都需要覆盖各自的域名。准备用于账号服务的完整 PEM 证书链及未加密 PEM 私钥。
- 为 Headscale 配置一个接入 Compose 网络的 HTTPS 反向代理。允许公网客户端到达代理的 TCP 端口和 Headscale 的 STUN UDP 端口（默认 `3478`）。
- 在首次创建超级管理员期间，仅让管理员访问账号服务的 `/setup`。Compose 默认将账号端口绑定在回环地址。

## 一键部署

### 方式一：使用 GitHub 预构建镜像（推荐，无需 Go 环境与完整源码）

`main` 的发布工作流选中账号服务目标并通过服务检查后，会构建 `linux/amd64` 与 `linux/arm64` 镜像。也可从 `main` 手动运行 **Publish account server image**。镜像以提交 SHA 发布并通过检测后，工作流才更新 `ghcr.io/nxiaok/quietdesk-server` 的 `latest`、`main`、`<版本号>` 和 `v<版本号>` 标签。

目标服务器只需保留 `server/deploy/` 目录（`deploy.sh`、`compose.image.yaml`、`compose.env.example` 与 `headscale/config.yaml`），复制 `compose.env.example` 为 `.env` 或设置环境变量后执行：

```sh
export QUIETDESK_SERVER_PUBLIC_URL=https://desk.example.com
export QUIETDESK_HEADSCALE_PUBLIC_URL=https://mesh.example.com
./server/deploy/deploy.sh --pull /path/to/desk-fullchain.pem /path/to/desk-privkey.pem
```

当目录内不存在本地 `Dockerfile` 时，直接运行 `./deploy.sh /path/to/desk-fullchain.pem /path/to/desk-privkey.pem` 也会自动切换到 `compose.image.yaml` 拉取远端镜像；在离线导入镜像的场景下可使用 `--no-build`。

### 方式二：从源码本地构建部署

在 QuietDesk 源码目录运行：

```sh
export QUIETDESK_SERVER_PUBLIC_URL=https://desk.example.com
export QUIETDESK_HEADSCALE_PUBLIC_URL=https://mesh.example.com
./server/deploy/deploy.sh /path/to/desk-fullchain.pem /path/to/desk-privkey.pem
```

脚本准备账号镜像，以 UID 65532 初始化账号数据及权限为 `0600` 的主密钥，并启动 `quietdesk-updater` 软升级容器。升级容器使用 `network_mode: none`，通过挂载的 Docker socket 请求宿主 Docker 引擎拉取镜像和替换账号服务容器。Headscale 就绪后，脚本会通过进程管道装载 API Key，将公共线路设置为显式账号隔离，并等待服务健康。新实例默认可分配 100 个账号、最多 1,000 个节点，可在后台调整。首次部署后打开脚本输出的 `/setup` 地址，创建超级管理员。在「公共网络」页面可以查看实例状态及运行自检。

部署脚本可重复执行。相同实例继续使用数据卷内的主密钥、服务身份和 Headscale API Key。将更新后的账号证书链和私钥传给同一脚本即可更新证书。首次引入服务前，建议在反向代理中限制 `/setup`，创建管理员后再开放普通登录入口。

| 环境变量 | 默认值及用途 |
| --- | --- |
| `QUIETDESK_SERVER_PUBLIC_URL` | 必填。账号服务的公开 HTTPS 地址 |
| `QUIETDESK_HEADSCALE_PUBLIC_URL` | 必填。节点使用的 Headscale 公开 HTTPS 地址 |
| `QUIETDESK_SERVER_BIND`、`QUIETDESK_SERVER_PORT` | `127.0.0.1`、`8443`。账号服务 TLS 入口 |
| `QUIETDESK_HEADSCALE_STUN_BIND`、`QUIETDESK_HEADSCALE_STUN_PORT` | `0.0.0.0`、`3478`。Headscale STUN 的 UDP 地址和端口 |
| `QUIETDESK_ACCOUNT_IMAGE` | 预构建模式默认 `ghcr.io/nxiaok/quietdesk-server:latest` |
| `QUIETDESK_UPDATE_REPO`、`QUIETDESK_UPDATE_TAG` | `ghcr.io/nxiaok/quietdesk-server`、`latest`。后台软升级检测的镜像仓库与通道 |
| `COMPOSE_PROJECT_NAME` | `quietdesk-account`。项目名决定数据卷和网络；升级时沿用原值 |

下列命令可以查看状态（预构建模式将 `compose.yaml` 替换为 `compose.image.yaml`）：

```sh
export COMPOSE_FILE="$PWD/server/deploy/compose.yaml"
docker compose ps
docker compose logs --tail 50 quietdesk-server quietdesk-updater headscale
```

## HTTPS 和反向代理

Headscale 管理服务位于 Compose 网络的 `http://headscale:8080`。公网代理容器加入 `quietdesk-account_default` 后，使用该上游转发控制与 DERP。保留 HTTP/1.1 升级头，并只允许节点需要的路径。以下 Nginx 配置中的域名及证书路径应换成实际值：

```nginx
map $http_upgrade $headscale_connection {
    default upgrade;
    '' close;
}

server {
    listen 443 ssl;
    server_name mesh.example.com;
    ssl_certificate /etc/tls/mesh-fullchain.pem;
    ssl_certificate_key /etc/tls/mesh-privkey.pem;

    location ~ ^/(key|ts2021|derp|derp/probe|derp/latency-check|bootstrap-dns|machine/ping-response)$ {
        proxy_pass http://headscale:8080;
        proxy_http_version 1.1;
        proxy_set_header Host $http_host;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $headscale_connection;
        proxy_read_timeout 3600s;
    }
    location / { return 404; }
}
```

在同一宿主机部署代理容器时，可在其 Compose 配置中引用外部网络 `quietdesk-account_default`。Headscale 的管理 API、Swagger、指标和 gRPC 保持在内部；STUN 端口要求单独放行 UDP。 [Headscale 反向代理说明](https://github.com/juanfont/headscale/blob/v0.29.8/docs/ref/integration/reverse-proxy.md)

账号服务可直接提供 TLS。已创建管理员且账号端口专用时，可用实际公网监听地址和端口重新部署。使用账号反向代理时，将外部域名的 HTTPS 路由转发到内部 TLS 服务 `quietdesk-server:8443`，并验证上游证书及域名。首次部署可对 `/setup` 单独设置管理网段限制。二者共用一个公网地址时，可用独立域名分流。使用源码程序的 `--behind-proxy` 模式时，在回环或私有 IP 上监听，并以 `--trusted-proxy` 配置可信代理网段。

代理访问日志应使用固定路由名或省略请求路径、查询串及来源页。重点核对包含一次性登录凭据的链接入口。保持请求体、Cookie、授权头和设备签名头在代理日志记录之外。账号服务自身的请求日志使用注册路由模板。

## 后台一键安装节点

超级管理员可以从「公共网络 → Docker 一键安装 Headscale」或「平台中继 → Docker 安装与迁移」生成并复制单行命令。账号服务需先配置可信的 HTTPS 公开地址（后台服务设置或 `QUIETDESK_SERVER_PUBLIC_URL`），不要用临时域名、代理请求头或跳过 TLS 证书校验。目标主机需要 Linux、可用的 Docker Engine、`curl` 和 `flock`。中继节点还使用 `sha256sum`，通过 HTTPS 从管理端获取离线镜像；Headscale 节点仍需能拉取其镜像。脚本不替你安装 Docker 或修改防火墙。

- **Headscale**：填入新节点的名称和公开 HTTPS 源地址。在该节点主机预先配置 HTTPS 反向代理，转发包含控制升级和 DERP 的请求到宿主机 `127.0.0.1:8080`，单独放行 UDP 3478。只允许账号服务的来源地址访问管理 API，不暴露指标和 gRPC。该主机上的一键安装使用固定端口，部署一个实例；需要其他端口、独立管理地址或已有实例时使用手动登记。脚本使用当前部署所用的固定版本 Headscale 镜像和数据库策略模式；账号服务验证版本、管理 API 和策略后才启用实例。管理密钥有效期为 90 天，请按后台提示提前轮换。
- **Relay**：填入名称及 `tls://IPv4:端口`、`tls://[IPv6]:端口` 或 `tls://域名:端口`（域名须小写）；节点标识可留空，由账号服务自动生成。允许账号服务和客户端访问该 TCP 端口；如需 UDP 中继也开放同一 UDP 端口。脚本从管理端下载对应架构的官方离线镜像，验证摘要并导入 Docker，生成节点 TLS 证书并固定其叶证书指纹，只启用平台票据认证。账号服务会通过真实 TLS 连接检查证书和票据支持，成功后才启用，并一次性下发用量密钥；脚本将其写入节点数据卷并以用量上报参数重建容器，无需再手动配置。写入失败时节点仍然在线，只是不上报用量。已有中继、自备域名证书和双鉴权部署继续使用手动路径。

将命令粘贴到目标主机的私密 root 终端；先关闭命令历史和跟踪，不要分享或录制命令。票据签发后 15 分钟有效，服务端原子地消耗票据，健康检查失败也不能重用。票据通过 HTTPS 请求正文发送，不放入 URL 或 Docker 配置；代理不要记录请求体。后台审计记录签发、领取及结果，不记录票据或管理密钥。

运行成功后可安全重复运行相同命令：脚本复用原容器、端口和数据卷，只检查本地健康，不重新登记。安装未完成时，先看后台是否已登记（例如响应中途断开），修正地址或防火墙后再签发新票据。不应借此覆盖其他已登记的节点。重跑和卸载前，如曾开启命令历史，请清除含票据的那一行。

### 卸载一键安装的节点

先在后台停用中继并删除，或排空 Headscale 实例、完成账号迁移后删除。然后在 Docker 主机移除对应容器和本地安装记录：

```sh
# Headscale
docker rm -f quietdesk-enrolled-headscale
rm -r /var/lib/quietdesk-node-enrollment/quietdesk-enrolled-headscale
# Relay（以节点 r1 为例）
docker rm -f quietdesk-enrolled-relay-r1
rm -r /var/lib/quietdesk-node-enrollment/quietdesk-enrolled-relay-r1
```

这些步骤保留 Docker 数据卷。确认不再需要数据后，可用 `docker volume rm` 永久删除 `quietdesk-enrolled-headscale-data`，或对应中继的 `quietdesk-enrolled-relay-r1-state` 和 `quietdesk-enrolled-relay-r1-tls`。

## 可选平台中继

账号 Compose 支持通过 `relay` profile 加入平台中继，账号和 Headscale 的常规部署命令独立运行。先完成账号部署，在管理后台的「平台中继」复制公钥文件内容并取得 `serverID`。在源码目录运行下方命令，沿用原来的账号 Compose 项目名和公开地址环境变量。

```sh
./relay/deploy.sh --account-compose --ticket-key-file /path/to/ticket-public-keys.txt \
  --ticket-issuer '<账号服务 serverID>' --node-id r1 --no-access-key \
  /path/to/relay-fullchain.pem /path/to/relay-privkey.pem
```

脚本安全地将节点证书和公钥交给一次性初始化容器，并启动中继服务。中继证书和鉴权配置保存在 `relay-tls` 卷，接入码方式的设备登记保存在 `relay-state` 卷。启用中继后，将这两个卷加入项目备份。可用 `QUIETDESK_RELAY_PORT` 修改对外 TCP 和 UDP 端口，默认均为 `7443`。为账号服务和各端选择均能到达的中继域名或地址，并按需放行相应端口。

部署后在「平台中继」添加相同节点 ID、可达的 `tls://地址:端口` 和所需的叶证书 SHA-256 指纹。执行健康检查，确认节点可用且支持票据。票据专用与双鉴权、独立部署和公钥更新的用法见中继说明。 [平台中继票据](../relay/README.md#平台中继票据)

### 平台中继集中更新

1. 升级管理端后，以超级管理员打开「平台中继 → 中继程序更新」，点击「检查并同步发布版本」。管理端启动时及每小时也会自动检查。看到「可下发版本」表示两种 Linux 架构的程序和 Docker 引导镜像都已缓存。管理端需要能访问官方 GitHub Release 及其资源下载域名。首次使用需要有包含 `QuietDesk-relay-update.json` 的正式签名发行版。
2. 新节点用页面生成的 Docker 命令安装。旧版后台一键登记的节点在「Docker 安装与迁移」选择迁移，使用原节点标识和 TLS 地址，在原主机执行一次生成的命令。脚本保留已登记的证书、状态卷和用量密钥。请在维护窗口迁移；脚本会先检查旧容器的活动传输和待接通通道。若新容器未通过健康检查，将恢复原容器。独立 Docker、1Panel 和 systemd 节点见[节点首次接入](../relay/README.md#接入管理端自动更新)。
3. 在节点行查看运行版本、来源与时间。「探测版本与能力」可检查旧节点；支持更新的节点还会在签名心跳中报告版本、架构和更新状态。每节点的自动下发默认开启，超级管理员可单独暂停或恢复。已停止上报的节点会保留最后一次数据及其时间。
4. 节点通过心跳领取签名更新清单，只向原管理端的 HTTPS 地址下载本架构程序，校验发行签名、大小、SHA-256 和 ELF 架构。已有传输结束后才切换，新程序需成功打开监听端口并报告预期版本。请以随后心跳显示的**运行版本**确认已升级；「等待空闲」表示仍在使用旧版本。新程序启动失败会回退并在一小时内避开同一失败制品。

已校验的发行文件保存在账号服务数据目录的 `relay-updates/` 下，随账号数据卷持久化。同步新版本失败时，仍可通过管理端分发已有完整缓存。节点安装和自动更新均可在无法连接 GitHub、GHCR 的网络中完成，节点本身须能访问管理端及提供中继服务所需的网络。

### 平台中继用量与配额

在部署原生中继节点时，使用「平台中继」显示的一次性密钥配置用量上报。需在「服务设置」保存默认票据限速和每日流量上限。账号详情支持单独覆盖，留空继承全局设置，填写 0 为不限。节点上线后先探测 `rate1` 和 `usage1` 能力，再启用对应限制。已登记的旧节点继续使用不限速、无配额的默认配置时可以照常连接。 [中继启动参数](../relay/README.md#限速与用量上报)

「平台中继」显示节点当日用量，账号详情显示最近 30 天内的用量，个人中心显示当日用量与上限。用量以 UTC 统计已转发的平台中继流量。上报按分钟更新，已有电路可以继续使用，因此实际用量可能超过每日上限。局域网和组网线路的可用性独立判断。

「管理后台 → 流量统计」可按用户或节点汇总今天、最近 7 天和最近 30 天的已上报用量，也可同时筛选用户名和节点。平台中继统计票据关联的实际 TCP、UDP 转发字节。公共节点按 Headscale 实例汇总已验证设备在该公共线路经 DERP 发送的字节，每个方向由发送端上报一次。局域网、P2P 直连和个人线路流量均排除在统计外。公共节点数据依赖支持此功能的客户端，用于运营统计，现有配额仍按平台票据中继的节点上报执行。

## 个人线路的出站设置

个人组网线路默认关闭。超级管理员可在「管理后台 → 服务设置 → 个人线路策略」勾选「开放个人线路」，再点「保存个人线路策略」。账号详情中的「配置个人线路」和「使用公共网络」可分别调整。「配置个人线路」也控制该账号使用同步的自托管中继配置。[个人线路使用指南](../docs/account.md#个人线路)

托管签发的个人 Headscale 使用用户填入的设备控制地址访问管理 API。这个 HTTPS 地址须同时能被账号服务和客户端访问。默认允许符合出站检查的公网地址。对于有意提供给账号服务访问的私网实例，可在「个人 Headscale 出站允许名单」中每行填一个具体 IP 地址或 CIDR 网段。优先使用满足部署需要的最小范围。地址由账号服务解析，采用内外不同 DNS 结果时，以账号服务的解析结果检查允许名单。默认留空。

- 控制地址使用 HTTPS 443 或 1024–65535 端口。服务校验域名解析出的每个地址，并向校验过的具体 IP 拨号，同时按原主机名校验证书。允许名单只调整 IP 范围限制。
- 服务禁止重定向，连接与读取的预算各为 10 秒，响应体上限为 1 MiB。官方 Tailscale 托管签发使用固定的 `api.tailscale.com`，个人 Headscale 允许名单只作用于个人 Headscale 的托管 API 请求。
- 共享密钥和仅同步地址由设备使用配置的控制地址入网。交互登录使用与控制地址相同的协议、主机名和端口。公共 Headscale 实例继续在「公共网络」页面独立配置管理地址与设备控制地址。[个人 Headscale 的控制与登录地址](../docs/tailscale.md#个人-headscale-的控制与登录地址)

## 升级、备份和恢复

升级前备份两个数据卷：`quietdesk-account_account-data` 和 `quietdesk-account_headscale-data`。前者包含主密钥、数据库、账号 TLS 文件和日志；后者包含 Headscale 数据库及节点身份。备份及其存放位置都应按密钥文件保管。丢失原主密钥会使账号服务无法解开原签名私钥和配置。

在维护窗口停机后保存两个卷。以下命令假定使用默认项目名，并已沿用部署时的环境：

```sh
umask 077
docker compose stop quietdesk-server headscale
docker compose run --rm --no-deps -T --entrypoint tar quietdesk-server \
  -C /var/lib/quietdesk-server -cf - . > account-state.tar
docker run --rm -v quietdesk-account_headscale-data:/backup:ro alpine:3.23 \
  tar -C /backup -cf - . > headscale-state.tar
docker compose start headscale quietdesk-server
```

恢复时，在目标项目中准备同名、空的数据卷并保持服务停止。以账号容器的 UID 65532 将账号卷归档解到独立的私有暂存目录，保留原文件模式及数据库同名的 WAL、SHM 或回滚日志。在暂存目录上运行当前版本的 `quietdesk-server backup --data-dir <暂存目录> --master-key-file <归档对应的密钥> --out <私有快照路径>`，生成一致的单文件快照。账号目标卷只从归档复制所需的密钥、TLS 文件和其他非数据库文件，确认主密钥仍为 `0600`。将单文件快照交给下文的 `restore` 命令写入账号目标卷。Headscale 归档仍通过可写入其目标卷的临时容器还原。确认项目名称、归档日期及账号恢复成功后，再按下文步骤启动服务。

升级支持两种方式：

1. **Web 管理后台一键软升级（推荐）**：超级管理员进入「管理后台 → 系统升级」，点击「检查 GitHub 新镜像」对比本地运行容器与 `ghcr.io` 最新发布的镜像摘要。当存在新版本镜像时，点击「立即软升级」即可由本地 `quietdesk-updater` 侧车按固定 `sha256` 摘要拉取镜像、平滑替换容器并记录 `admin.system.upgrade` 审计日志。切换时保留停止的旧容器，并让新容器使用原数据卷。若创建、启动或健康检查失败，守护进程会尝试重新启动旧容器。容器回滚不会还原数据库迁移，升级前应保存与旧版本匹配的数据快照。
2. **命令行脚本升级**：预构建部署执行 `./server/deploy/deploy.sh --pull /path/to/fullchain.pem /path/to/privkey.pem`，源码部署在新版本源码目录运行原部署命令。

账号数据库迁移由程序在打开数据目录时执行，迁移前会在同一目录保留带时间戳的 SQLite 备份。涉及跨数据库结构的旧版本回退时，使用带有恢复时令牌失效功能的当前版本 `restore` 命令安装对应的升级前账号快照，再启动兼容该架构版本的旧服务。Headscale 数据是否需要回退取决于对应版本及部署状态。

### 在线数据库备份和停机恢复

使用与服务相同的数据目录和密钥文件。容器部署时，输出与输入路径须位于对应容器可访问的私有目录。

```sh
quietdesk-server backup --out /path/to/account-backup.db
quietdesk-server restore --in /path/to/account-backup.db
```

服务可在备份期间运行。恢复前，停止使用目标数据目录的账号服务并准备该备份对应的主密钥。恢复命令在临时副本中校验快照并撤销其中的组织管理令牌（`audit:read` 和 `audit:export`），随后替换目标数据库。原始备份文件保持原样。对含相应数据表的快照，恢复还会清除组织集成密钥、通行密钥及挑战，关闭会后留言并清空正文，撤销 Webhook 订阅及部分组织会话授权。组织事件归档也会被清除。普通服务重启仍沿用既有令牌有效期和撤销状态。恢复中断或出错后保持服务停止，可从同一备份重试，无需逐个撤销令牌或清理上次中断的临时副本。

恢复成功后先在隔离环境启动。对照恢复点之后的记录重新处理账号及组织权限、成员、组、设备分配与策略的实际变更。单项策略回退按原流程从历史配置发布新版本。核实权限后，由仍有相应权限的组织所有者或管理员登录「组织 → 审计与管理令牌」，按所需范围和有效期重新签发并安全替换调用端凭据。重新登记需要的通行密钥，为集成签发新密钥，并按需重新建立 Webhook 订阅。恢复期间隔离出站网络并核对待发送邮件，验证新凭据及租户范围后再开放入口。[冷备切换与恢复](deploy/enterprise/recovery.md)完整恢复还需要分别保存并还原主密钥、账号 TLS 文件、Headscale 数据和可选中继数据。

在 Compose 中可向账号数据卷写入快照。将快照另外保存到受保护的位置。恢复示例假定已将备份放回账号数据卷。

```sh
docker compose exec -T quietdesk-server quietdesk-server backup --out /var/lib/quietdesk-server/account-backup.db
docker compose stop quietdesk-server
docker compose run --rm --no-deps quietdesk-server restore --in /var/lib/quietdesk-server/account-backup.db
```

恢复成功后，保持外部入口关闭，再运行 `docker compose up -d quietdesk-server`，进入隔离核验与凭据替换流程。

### 更换数据库主密钥

在维护窗口停止账号服务，先保留一份数据库备份和当前主密钥。准备含 32 字节随机数据的 64 位十六进制新密钥文件并设置权限 `0600`。

```sh
quietdesk-server keys rewrap --new-master-key-file /path/to/new-master.key
```

通过原有的 `--master-key-file` 或部署配置提供当前主密钥。若中途退出，使用相同参数重试。成功后更新部署引用，用新主密钥启动并生成新备份。此前的备份仍需搭配对应的旧主密钥。

私有部署、单写冷备切换、回切、队列核对及复跑命令见 [私有部署与冷备恢复手册](deploy/enterprise/recovery.md)。

## 公共网络扩容

在旧实例开启「停止分配」可保留它的现有账号和节点，同时把新账号分配给其他符合条件的实例。运营概览会提示达到 80% 账号或节点上限的实例。

迁移前为新实例配置不同的客户端控制地址并通过自检。在后台「公共网络」选择来源和目标，可迁移单个账号或批量处理来源上的账号。客户端收到变更后在新实例入网，仍能使用其他就绪的账号线路。页面显示核实进度及离线节点的清理期限。等待设备迁移时可回滚到原实例。离线旧节点最长保留 30 天。

## 指标和数据留存

直连 HTTPS 部署可从本机访问 `/metrics`。为远程采集或反向代理模式设置 `--metrics-token-file` 或 `QUIETDESK_SERVER_METRICS_TOKEN_FILE`，提供权限 `0600` 的令牌文件。令牌为 32–256 个无空格 ASCII 字符。容器部署可用 Compose 覆盖文件设置这个环境变量并将令牌文件只读挂载给账号容器，确保 UID 65532 可读。采集请求使用 `Authorization: Bearer <令牌>`，通过 HTTPS 发送。

超级管理员可在「服务设置」调整审计、连接记录、事件及已失效或用尽令牌的保留设置。最近清理时间和删除条数见「运营概览」。

### 容量规划和监控

根据同类部署的实测分位数、请求错误率、进程内存、处理器占用和数据库增长规划单机负载。公共网络使用独立的账号与节点上限，迁移预留也占账号容量。达到 80% 的实例可先停止新分配，再按进度完成迁移。每次提高上限后检查目录同步、策略写入和临时互通授权的时延。从源码复测公共网络容量时，运行 `./scripts/run-account-headscale-checks.sh --capacity`。[容量检查脚本](../scripts/run-account-headscale-checks.sh)

用 `qd_http_requests_total` 和 `qd_http_errors_total` 对比同一注册路由的请求量与错误比例。搭配 `qd_devices_online`、`qd_event_long_polls`、`qd_sessions_active` 和 `qd_headscale_grants_active` 查找活跃连接的变化。`qd_headscale_policy_writes_total` 与 `qd_headscale_policy_write_seconds_total` 可计算区间内策略写入的平均耗时。实例或中继健康指标长期为 0 时，查看管理后台的具体原因。单机 CPU、RSS、SQLite 与数据卷空间由宿主机监控。

### 备份演练

1. 在运行中的服务创建账号数据库快照并登记时间及版本。分开保存对应主密钥，另备份账号 TLS 文件、Headscale 数据和所用中继卷。
2. 在不同 Compose 项目名、数据卷和监听地址的隔离环境恢复。先核对文件权限，用快照对应的主密钥校验，启动后比对 serverID 与有效签名公钥，再用专用测试账号核对登录、目录和已有登记。验证快照中的组织管理令牌均被拒绝，重新签发的令牌仅能访问对应组织和范围。
3. 演练错钥恢复失败和停机换钥。用新主密钥启动成功后重新备份，并在记录里注明每份快照配对的密钥版本。记录恢复耗时、数据截止点及需要单独重建的 Headscale 或中继状态。[备份和恢复命令](#在线数据库备份和停机恢复) · [更换主密钥](#更换数据库主密钥)

## 滥用处置

1. 到「管理后台 → 滥用」查看举报队列、过去一小时触发验证失败的目标和已自动暂停的账号。核对举报目标、分类与时间，结合会话和审计记录判断来访情况。
2. 按部署规则选择标记处理、忽略、封禁设备或封禁账号。账号封禁可指定 UTC 到期时间。状态、处置与变更以审计和设备重新连接结果为准。误判时可解除封禁，已撤销的登记需重新登录。
3. IP 黑名单支持精确地址和 CIDR，配置前核对可信代理传入的真实来源以及共享出口影响。邮箱域名黑名单匹配完整域名，作用于公开注册。调整工作量证明或举报上限在超级管理员的「服务设置」完成。

## 轮换密钥

服务签名密钥和 Headscale API Key 各自轮换。轮换服务签名密钥：

```sh
docker compose exec -T quietdesk-server quietdesk-server keys rotate --kind cert
docker compose exec -T quietdesk-server quietdesk-server keys list
```

旧签名公钥会保留到已签发凭据的有效期结束。Headscale 管理密钥由脚本首次签发，有效期为 90 天。到期前为当前实例签发新管理密钥，在超级管理员的「公共网络」中更换密钥和到期日并执行自检，再撤销旧密钥。通过私密管理渠道传递新密钥。

轮换平台中继票据密钥时，执行 `docker compose exec -T quietdesk-server quietdesk-server keys rotate --kind ticket`。账号服务立即开始使用新密钥，随后从「平台中继」复制当前的公钥文件内容并更新每个节点。在旧票据有效期内保留对应的旧公钥。用后台的节点探测核对最新签发密钥已生效。 [公钥更新步骤](../relay/README.md#更新票据公钥)

## 常见故障

| 现象 | 检查 |
| --- | --- |
| 账号容器没有通过健康检查 | 检查证书链与私钥是否匹配、数据卷中主密钥是否可读，以及容器日志 |
| 提示 Headscale 已有策略 | 初次接入时会保留已有策略。请在已授权的管理后台确认由 QuietDesk 接管该实例 |
| 公共网络自检失败 | 检查管理地址、API Key 到期时间和 Headscale 的数据库策略模式 |
| 节点无法入网或使用 DERP | 检查公开控制域名、证书、HTTP/1.1 升级头以及 STUN UDP 端口 |
| 部署后向导已关闭 | 已存在超级管理员时使用登录页。账号密码可由本机管理员通过命令行重置 |

## 独立 Linux 程序

`./scripts/build-server.sh` 在 `outputs/server/` 生成 Linux amd64 和 arm64 二进制，默认采用仓库版本。再运行 `python3 scripts/package-server.py outputs/server` 可生成两种架构的发行归档及 Server 校验表。归档自带独立运行说明、systemd 单元和设置示例。[独立 Linux 部署](deploy/linux/README.md)

## 组织管理与企业登录

- [组织和成员](../docs/account/12-organizations.md) · [设备访问授权](../docs/account/13-organization-grants.md) · [会话策略](../docs/account/14-organization-session-policy.md)
- [审计与通知](../docs/account/15-organization-audit.md) · [Webhook 订阅](../docs/account/17-organization-webhooks.md)
- [SCIM 目录同步](../docs/account/18-scim-provisioning.md) · [OIDC](../docs/guides/enterprise-oidc.md) · [SAML](../docs/account/19-saml-login.md) · [LDAP](../docs/account/20-ldap-login.md)

## 服务台工单与预约

组织成员可从「我的组织」进入「组织服务台」。在「排班与预约」分配可预约设备后，管理员可从开放工单安排预约，技术员在预约列表认领席位。认领成功后仍需由参与者在临时协助流程中确认连接。排班页分别统计已确认会话的工时和设备席位占用时间。[服务台界面](web/templates/helpdesk.html) · [排班与预约界面](web/templates/booking.html)

## 组织事件归档

数据库迁移 `034_organization_event_archive.sql` 接续受管更新迁移 `033_managed_updates.sql`。

组织页面的「事件归档」支持受管桌面会话的「授权已领取」审计事件。控制端账号与被控端账号须是不同的活跃组织成员。两位参与者在当前授权有效时分别进入组织页面，核对会话授权编号及事件时间并同意。受端的会话放行或本地录制许可不会选择归档。待确认、拒绝和授权失效时不写入归档正文。本入口只处理服务器已有事件，不接收录制、缩略图、转写、附件或自由文本。

组织所有者和管理员可查阅摘录。管理令牌和站点管理员角色均不授予归档访问权。页面可按原始审计编号、时间和关联号核对事实。管理员人工确认后，可以将摘录关联到同一组织中由这两位参与者处理的开放工单。工单只显示带权限检查的引用，取消关联可纠正误关联。摘录在本机从事件生成，不调用模型。读取、同意、确认关联、撤回及删除均写入带来源编号的审计条目。

归档正文使用独立项密钥加密，项密钥由服务端主密钥包裹。密钥及正文绑定租户和来源编号。每个租户最多保留 100 项待确认或已归档记录。正文自事件发生起最多保留 30 天，受审计保留期约束。任一参与者撤回或管理员删除会立即清空正文、项密钥和工单引用。原始会话审计和归档操作审计仍按审计策略留存。

服务端数据库备份及迁移前快照排除归档，恢复亦清除意外随快照带入的材料，并拒绝从快照中的旧授权重新提交同意。工单和普通审计依照原备份规则恢复。直接复制 SQLite 数据库、WAL 或存储卷不受应用备份过滤控制，须由部署方按组织的数据保留策略管理。回退到不认识新迁移的旧版服务端时，使用升级前的数据库快照及对应主密钥，并计入快照之后的写入损失。
