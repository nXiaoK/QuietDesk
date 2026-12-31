# 从本机发布 QuietDesk

日常发布使用 [GitHub Actions 手动工作流](actions-release.md)。普通开发运行[本地打包](local-package.md)。下列本地发布流程将文件直接送到 GitHub Releases，不经 Actions 暂存。只有 `draft`、`publish` 和 `stable` 会改动远端，各自需要本次操作的授权。不要在本地发版期间同时启动远端候选。

## 准备同一份源码

在完整的公开仓库检出上使用干净的 `main`，先确认远端和提交。各构建机同步同一提交及完整标签。推送开发提交和打包是独立操作。首次无标签时，预览版仍是 0.8.0（构建 25），下一个正式候选为 0.8.9（构建 277）。已使用的版本从所有三段版本标签和注释中的构建号推算，不改写源码中的版本基值。

```sh
git fetch origin --tags
git status --short --branch
python3 scripts/local_release.py plan
```

`plan` 只读取本地标签。每台机器都应显示相同的版本、构建号和 40 位提交号。正式发布前还会核对仓库身份、受保护的远端主分支、Git 标签、已发布的稳定基线及当前 GitHub 账户。仅在受信的本机执行下列操作。提前完成[针对性检查](development.md)，不要把测试环境或密钥提交到仓库。

## 构建正式候选

使用 [各平台工具链](local-package.md)，按环境分别运行以下命令。每条命令都可单独执行。此路径每次构建五个客户端和中继的完整包，使用完整的 macOS ZIP。需要按平台增量选择或差分补丁时，请使用 [Actions 候选工作流](actions-release.md)。

```sh
python3 scripts/local_package.py --candidate macos windows ios
python3 scripts/local_package.py --candidate android
python3 scripts/local_package.py --candidate linux-amd64
python3 scripts/local_package.py --candidate linux-arm64
python3 scripts/local_package.py --candidate relay relay-images
```

- macOS 继续使用已核对的稳定签名身份和 `QUIETDESK_SIGNING_LEAF_SHA1`，允许符合现有策略的固定自签证书。不会自动启用 Developer ID 或公证。禁止将 ad hoc 测试包当候选。
- Windows 需要可调用的 Inno Setup 6 编译器。该入口生成普通便携包和安装包，不启用 Authenticode 或独立协助包。iOS 归档为待签名 IPA。
- Android 构建使用外部 `QUIETDESK_ANDROID_KEYSTORE`、`QUIETDESK_ANDROID_KEYSTORE_PASS`、可选的 `QUIETDESK_ANDROID_KEY_ALIAS` 和 `QUIETDESK_ANDROID_SIGNING_CERT_SHA256`。签名文件使用仓库外的绝对路径。密钥和密码仅通过受控环境提供。
- Linux 客户端分别在与架构匹配的 Debian 环境构建。中继离线镜像需要支持两种架构的本地 Docker 环境及可用的 Buildx 构建器。

将各机器生成的整个平台子目录复制到签名 Mac 上 `plan` 打印的目录。每个子目录保留原始 `package.json` 以核验来源。不要混入预览目录、旧版本文件、私有服务包、密钥或本机配置。

## 签名并核对本地候选

签名机需要 Xcode、Go、OpenSSL 3、Android Build Tools，已核对的 Mac 和 Android 证书指纹，以及与仓库公钥匹配的 `QUIETDESK_UPDATE_SIGNING_KEY`。只在本地签名时提供更新私钥，不要将私钥写入命令、日志或文件清单。首次无稳定版时使用第一条命令。后续改用第二条并将 `PREVIOUS` 设为 GitHub 上最新的稳定版标签。

```sh
python3 scripts/local_release.py seal
# 已有稳定版时改用
python3 scripts/local_release.py seal --previous "$PREVIOUS"
```

`seal` 在本地审计公开历史、所有附件、签名及文件摘要，生成单独的 `release/` 目录，打印其路径和 `QuietDesk-candidate.json` 的 SHA-256 摘要。请独立保存该摘要。清除签名环境变量后再进行远端操作。以下命令中的 `DIR` 为刚才的 `release/` 绝对路径，`TAG` 为带 v 的候选标签，`DIGEST` 为审核时保存的完整 `sha256:…`。不要从待上传目录重新取值替代已审核的摘要。

```sh
python3 scripts/local_release.py verify "$DIR" --tag "$TAG" --digest "$DIGEST"
```

## 单独授权后上传或发布

登录 GitHub CLI，Git origin 的拉取和推送地址均应为 `https://github.com/nXiaoK/QuietDesk.git`。每次只做当前已批准的步骤。

1. `python3 scripts/local_release.py draft "$DIR" --tag "$TAG" --digest "$DIGEST"` 创建并推送带构建号和审核摘要的注释标签，再创建预发布草稿并上传已核对附件。标签会公开且占用版本号。中途中断时，核实同一候选后重新执行只补齐缺失文件。遇到已改动的同名附件会停止，保留原始标签和草稿。
2. 复核 GitHub 草稿的版本说明、提交和附件后，`python3 scripts/local_release.py publish "$DIR" --tag "$TAG" --digest "$DIGEST"` 只将草稿公开为预发布，保留原来的 Latest。
3. 仅在完成[全量策略验收](update-rollout.md)且获单独授权后，`python3 scripts/local_release.py stable "$DIR" --tag "$TAG" --digest "$DIGEST" --policies "$POLICIES" --confirm-latest` 才会把公示的预发布转为 Latest。`POLICIES` 指向已签名的五端稳定策略目录。此步骤保留已核验的安装包、后台策略、官网和服务部署。需要同步中继镜像时，另行手动运行下方工作流。

每次远端写入前核实 GitHub 登录身份和授权。上传后按附件名、数量与服务端摘要逐项核对。若网络异常，先确认 GitHub 上实际的标签和 Release 状态，避免重复操作。

## 中继镜像同步

正式发布后，在 Actions 中选择 [Publish stable relay image](../.github/workflows/relay-image.yml)，从 `main` 手动运行，保持 `bootstrap` 关闭。首次迁移时，请在已有的 [quietdesk-relay 包](https://github.com/users/nXiaoK/packages/container/package/quietdesk-relay) 设置中确认公开读取，并在 Manage Actions access 中给新仓库 nXiaoK/QuietDesk 授予 Write 权限。保留原包即可。工作流使用临时的 GITHUB_TOKEN。

工作流读取当前 Latest 的中继版本指针和签名清单，从清单指定的正式版本取回 linux/amd64、linux/arm64 两份离线镜像，核对大小、摘要和平台。两种架构都推送成功，且多架构清单与两份摘要一致后，才更新 `ghcr.io/nxiaok/quietdesk-relay:main` 和 `:latest`。版本标签使用三段数字。若发布仅更新客户端，沿用原中继版本。同步失败时可从 main 手动重试该工作流，无需重建或重新发布。草稿和预发布不更新镜像。

首次迁移时，仓库所有者可在 main 手动勾选 `bootstrap`。仅在仓库还没有任何 Release 时可用。该选项从当前提交构建 0.8.7 的双架构中继，检查容器、版本、来源和摘要后发布提交标签及 `latest`，保留原 `main` 标签。常规发布和重试请保持该选项关闭，继续使用签名附件。
