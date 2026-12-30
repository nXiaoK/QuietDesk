# 签名策略与分批更新

## 先交付兼容过渡版

1. 首次手动构建全部五端和中继，保留三段版本号及旧清单格式。空仓首轮运行序号为 1 时分配 0.8.5、构建 273。以实际分配为准。每次候选都占用新标签。单独记录原安装包、签名身份和下载地址，升级前展示[账号变更说明](upgrade-notice.md)。
2. 离线测试从更低版本读取原清单，验证公钥、包摘要和应用身份，再检查过渡版可以读取新策略。审核草稿的提交、版本、包和构建摘要。显式预发布只改变草稿状态，不能推动旧客户端升级。
3. 首次过渡版应先准备好官方签名策略服务，并为每端准备指向过渡版的 100% 稳定策略。核实所有入口与实际包，再做下文的 transition 验收。向旧端交付过渡版前需单独授权。过渡版安装覆盖充分后才开始后续分批推送。
4. 后续版本先测试 beta，稳定渠道按端依次签发 5%、25%、100%。每次变动均增加序号。观察并人工确认全量正常，执行 stable 离线验收。仅当全部条件仍成立并取得单独发布授权时，原预发布才可被指定为正式版和 latest。不得重建或替换附件。公开预发布仍可手动下载。
5. 未重建端沿用有实际安装附件的最近稳定标签及其已签名清单。未重建的清单可能随多个标签沿用。Mac 仅以实际稳定 ZIP 生成差分，测试渠道下载完整 ZIP。缺少可信差分时，只可使用同一已验证清单指定的完整包。

## 公共接口

客户端以 HTTPS GET 请求 `https://desk.xiaok.eu.org/api/v1/updates/{channel}/{platform}.json`。渠道为 stable 或 beta，平台为 macos、windows、ios、android、linux。服务直接返回 HTTP 200、JSON 原始签名外壳、Cache-Control no-store。禁止重定向。服务不要求登录、设备标识或种子。客户端不回传分组。服务中断时只有本机仍有效的可信策略可继续使用，其他情况停止检查。暂停对离线设备的生效速度受旧策略剩余有效期限制，分批推送时宜使用短有效期并预留续签时间。

外壳与更新清单共用 format 1、keyID、payload 和 signature。后两项使用标准 Base64。Ed25519 签名输入为 ASCII `QuietDesk-rollout-policy-v1\n` 和解码后的原始 JSON 字节，末尾的 `\n` 是单个换行字节。外壳最多 65536 字节。公钥见 [update-feed.json](../Resources/update-feed.json)。策略正文规则如下。

| 字段 | 约束 |
| --- | --- |
| schema、platform、channel | 1、精确平台和精确渠道 |
| sequence | 每个平台和渠道独立单调增加，1 至 9007199254740991。同序只接受相同正文 |
| issuedAt、expiresAt | Unix 秒整数，前闭后开，最长 31 天 |
| paused、blocked | 布尔值和最多 64 个三段版本字符串。暂停时不选任何包 |
| percent | 0 至 100 的整数 |
| candidate、fallback | 候选必填。没有备用时省略 fallback。两者均含 version、build、manifestSHA256。备用的版本和构建号都必须较低 |

version 的每个数字分量为 0 至 2147483647，无多余前导零。build 为 1 至 2147483647。manifestSHA256 是完整签名清单文件原始字节的 SHA-256 小写十六进制，保留任何末尾换行。清单地址从官方 GitHub 仓库、明确的 vX.Y.Z 和平台文件名推导。策略不能指定域名或任意下载链接。清单仍须通过独立的平台验签，且版本、构建、附件路径及摘要须与所选目标一致。

每次安装在本地生成并持久保存 32 个随机字节。计算 SHA-256，输入为 ASCII `QuietDesk-rollout-bucket-v1\n` 和种子。取前四个字节的大端无符号整数对 100 求余，小于 percent 且候选未屏蔽时选择候选。否则仅可选择未屏蔽的备用版。只有版本和构建号都比当前安装高才提供更新。下载或验签出错不会改用另一来源。出现故障时先用更高序号暂停，再屏蔽故障版本并发更高版本修复。复用未过期缓存时也要验签，不能回到旧 latest。不要让已安装的测试包自动降级。

## 签名和离线验收

后台可以生成待签名正文并登记清单摘要。签名在受控环境完成，签名种子通过原有私有环境配置提供。后台只需接收、验签并保留签名后的原始外壳。变更暂停、比例、备用、屏蔽或到期时间都要重新签署。发布策略时应保存平台、渠道、序号和正文摘要，原子拒绝回退和同序不同正文。上架前核对候选与备用清单及实际附件。无备用版时略去下例中的备用参数。

```sh
swift build --product QuietDeskUpdateTool
tool="$(swift build --show-bin-path)/QuietDeskUpdateTool"
"$tool" sign-policy --policy work/policy.json --candidate-manifest work/candidate.json \
  --fallback-manifest work/fallback.json --out work/stable/macos.json
"$tool" verify-policy --policy work/stable/macos.json
```

离线验收需要完整的候选附件目录（含 QuietDesk-candidate.json）、同一时刻的全部 Releases REST 分页合并数组、五个平台分别命名的已签名 stable 策略。传入原构建摘要中的 `sha256:…`，不能从待检附件临时取一个新值。

```sh
python3 scripts/check-rollout.py --stage transition --assets work/attachments \
  --policies work/stable --releases-json work/releases.json --digest "$REVIEW_DIGEST"
```

后续改用 `--stage stable`。命令只校验本地快照，不改变 Release、镜像或策略。若出现暂停、屏蔽、过期、部分比例、清单被替换、任一平台附件不符或基线已变化，须重新取得一致的证据。快照无法证明线上当前仍是这个序号，执行切换前还须与后台当前记录比对。稳定入口和镜像标签的远端切换均未启用。
