import { useEffect } from "react"
import { Activity, ArrowUpRight, Cloud, ExternalLink, Gauge, Plus, Server, ShieldCheck } from "lucide-react"
import { Button } from "./ui/button"
import { useDesktop, useDraft } from "@/lib/controller"
import type { RelayHub, TrafficState, RelayMode, RelayPreferences } from "@/lib/rpc"
import { percent, thresholdBytes, thresholdText, trafficSize } from "@/lib/traffic"
import { Card, Select, TextField, Toggle } from "./Controls"
import { Plaza } from "./Plaza"
import { CheckInStrip } from "./CheckInStrip"
import { NodeDeployment } from "./NodeDeployment"

function Wallet({ hub, locked }: { hub: RelayHub; locked: boolean }) {
  const { run, t } = useDesktop()
  const daily = Number(hub.platformDaily)
  const used = daily > 0 ? Math.min(100, Math.max(0, 100 - Number(hub.platformRemaining) / daily * 100)) : null
  return <section className="grid grid-cols-1 gap-3 min-[820px]:grid-cols-[1.1fr_1fr]">
    <div className="rounded-xl border border-primary/20 bg-selected p-5 text-selection-ink">
      <div className="flex items-center justify-between gap-3">
        <h2 className="text-sm font-medium">{t("互助流量余额", "Available traffic")}</h2>
        <Button size="sm" variant="ghost" disabled={locked} onClick={() => void run({ kind: "webTarget", data: { section: "billing" } })}>
          {t("流量账单", "Billing")}<ArrowUpRight />
        </Button>
      </div>
      <p className="my-2 text-[30px] leading-tight font-semibold tracking-tight tabular-nums wrap-anywhere">{trafficSize(hub.available)}</p>
      <p className="text-xs">{t("已预留", "Held")} {trafficSize(hub.held)} · {new Date(hub.updated * 1000).toLocaleTimeString()}</p>
    </div>
    <div className="panel space-y-4 p-5">
      <dl className="grid grid-cols-2 gap-2">
        {[[t("今日赚取", "Earned today"), hub.earned], [t("今日消耗", "Spent today"), hub.spent]].map(([title, value]) =>
          <div key={title}><dt className="hint">{title}</dt>
            <dd className="text-lg font-semibold tabular-nums wrap-anywhere">{trafficSize(value!)}</dd></div>)}
      </dl>
      <div>
        <div className="mb-1 flex flex-wrap justify-between gap-1 text-xs">
          <span>{t("平台日配额", "Platform quota")} · UTC</span>
          <span>{used == null ? t("不限额", "Unlimited") : t("剩余 ", "Left ") + trafficSize(hub.platformRemaining) + " / " + trafficSize(hub.platformDaily)}</span>
        </div>
        {used != null && <progress aria-label={t("平台配额占用", "Platform quota used")} className="h-1.5 w-full accent-primary" max={100} value={used} />}
        {!hub.platformReported && <p className="hint">{t("今日暂无平台流量回执。", "No platform receipts yet today.")}</p>}
      </div>
    </div>
  </section>
}

function Guard({ prefs, locked }: { prefs: RelayPreferences; locked: boolean }) {
  const { run, t } = useDesktop()
  const source = thresholdText(prefs.threshold)
  const { value, change, dirty, clear } = useDraft({ ...source, ownOnly: prefs.ownOnly })
  const bytes = value.amount === source.amount && value.unit === source.unit ? prefs.threshold : thresholdBytes(value.amount, value.unit)
  useEffect(() => {
    if (dirty && bytes === prefs.threshold && value.ownOnly === prefs.ownOnly) clear()
  }, [prefs.revision])
  const update = () => {
    if (bytes) void run({ kind: "changeGuard", data: { threshold: bytes, ownOnly: value.ownOnly, revision: prefs.revision } })
  }
  return <div className="space-y-3 border-t pt-4">
    <Toggle label={t("文件和端口映射仅用直连与自有节点", "Files and tunnels · direct or owned relays only")}
      hint={t("关闭后，走互助前会提示余额和预估用量，超过阈值时需二次确认。", "Otherwise you will see balance and estimated use before relaying, with a second confirmation above the threshold.")}
      checked={value.ownOnly} onChange={ownOnly => change({ ownOnly })} disabled={locked} />
    <div className="flex flex-wrap items-end gap-3">
      <div className="w-46">
        <TextField label={t("二次确认阈值", "Second confirmation")} field="threshold" inputMode="decimal"
          value={value.amount} onValue={amount => change({ amount })} disabled={locked || (value.ownOnly && !!bytes)}
          error={!bytes ? t("请设置不超过 1024 GB 的正数。", "Enter a positive size up to 1024 GB.") : undefined} />
      </div>
      <Select label={t("单位", "Unit")} field="unit" value={value.unit} onChange={unit => change({ unit })} disabled={locked || (value.ownOnly && !!bytes)}>
        <option>MB</option><option>GB</option>
      </Select>
      <Button variant="outline" disabled={locked || !bytes || !dirty} onClick={update}>{t("保存护栏", "Save limits")}</Button>
      {dirty && <Button variant="ghost" onClick={clear}>{t("撤销", "Undo")}</Button>}
    </div>
  </div>
}

function Strategy({ hub, locked, regions }: { hub: RelayHub; locked: boolean; regions: string[] }) {
  const { t, confirm, run } = useDesktop()
  async function toggle(enabled: boolean) {
    const question = enabled ? t("开启互助消费？", "Enable spending?") : t("关闭互助消费？", "Stop spending?")
    const detail = enabled ? t("直连和自用免费。借用他人节点按双方回执 1∶1 结算，连接会分段预留余额。", "Direct and owned routes are free. Community routes reserve traffic in segments and settle 1:1 using receipts from both sides.")
      : t("正在使用互助节点的连接可能中断，已用流量仍会结算。", "Existing relay connections may stop. Used traffic will still be settled.")
    if (await confirm(question, detail)) await run({ kind: "changeConsume", data: { enabled, consent: enabled, revision: hub.consumptionRevision } })
  }
  const pref = hub.preferences
  return <Card title={t("消费与选路", "Spending and routing")} hint={t("优先直连，再用自有节点。其他线路根据网络质量、负载与偏好自动选择。", "Direct first, then your own relays. Other routes use network quality, load and preferences.")}>
    <Toggle label={t("允许互助消费", "Allow community spending")} checked={hub.consume} onChange={value => void toggle(value)}
      disabled={locked || (!hub.consume && !hub.canConsume)} hint={!hub.enabled ? t("当前账号或服务器未开放互助。", "Community traffic is unavailable on this account or server.")
        : !hub.canConsume ? t("当前账号暂不能开启消费。", "Spending is restricted for this account.") : undefined} />
    {hub.priorityRevision != null && hub.qualityFirst != null && <Toggle
      label={t("质量优先", "Prefer connection quality")} checked={hub.qualityFirst} disabled={locked}
      hint={t("平台与互助线路之间优先选择质量更好的节点。此设置不会开启互助消费。", "Prefer better quality when choosing between platform and community relays. This does not enable spending.")}
      onChange={enabled => void run({ kind: "changePriority", data: { enabled, revision: hub.priorityRevision! } })} />}
    <Select label={t("优先地区", "Preferred region")} field="region" value={pref.region} disabled={locked}
      onChange={region => void run({ kind: "preferRegion", data: { region, revision: pref.revision } })}>
      <option value="">{t("自动选择", "Automatic")}</option>
      {pref.region && !regions.includes(pref.region) && <option value={pref.region} disabled>{pref.region} · {t("暂不可用", "Unavailable")}</option>}
      {regions.map(region => <option key={region}>{region}</option>)}
    </Select>
    <Guard prefs={pref} locked={locked} />
  </Card>
}

function MyRelays({ hub, locked }: { hub: RelayHub; locked: boolean }) {
  const { t, run, confirm } = useDesktop()
  const names: Record<RelayMode, string> = {
    private: t("仅自用 · 免费", "Private · free"), ready: t("互助已准入", "Approved"), pending: t("等待探测或审核", "Awaiting probe or review"),
    blocked: t("已封禁", "Blocked"), offline: t("离线", "Offline"), paused: t("已暂停", "Paused"),
  }
  const clock = (v: number) => String(Math.floor(v / 60)).padStart(2, "0") + ":" + String(v % 60).padStart(2, "0")
  return <Card title={t("我的节点", "My relays")} hint={t("自用不扣费。公开互助后，按其他账号的实际用量赚取等量流量。", "Your own use is free. Sharing earns traffic equal to other accounts’ settled usage.")}
    extra={<Button size="sm" disabled={locked || !hub.canRegister} onClick={() => void run({ kind: "startDeployment" })}><Plus />{t("添加我的节点", "Add relay")}</Button>}>
    {!hub.canRegister && <p className="hint">{t("暂不能添加节点，请检查账号权限和节点上限。", "Check account permissions and the relay limit before adding a node.")}</p>}
    {!hub.mine.length && <p className="hint rounded-lg border border-dashed p-5 text-center">{t("还没有节点，可用一条命令部署。", "Set up your first relay with a single command.")}</p>}
    <div className="divide-y">{hub.mine.map(n => {
      const publish = async (enabled: boolean) => {
        const detail = enabled ? t("地区、运营商和运行指标会公开。授权设备可获公网地址和证书指纹。你承担转发消耗。未自定义时，全天限速 20 Mbps，每月 100 GB，并发 4 个。探测通过后按平台规则审核。", "Region, carrier and health become public. Approved devices can obtain the public endpoint and certificate pin. You pay for forwarding. Unless customized, limits are 20 Mbps, 100 GB/month and 4 concurrent sessions, all day. Publication requires probes and any platform review.")
          : t("撤销互助准入，保留自用。已经转发的流量仍按回执结算。", "Stop public routing and keep private use. Forwarded traffic will still be settled.")
        if (await confirm((enabled ? t("公开参与互助赚取流量", "Share to earn traffic") : t("转为仅自用", "Make private")) + " · " + n.name, detail))
          await run({ kind: "publishRelay", data: { id: n.id, revision: n.revision, enabled, consent: enabled } })
      }
      const health = n.checking ? t("探测中", "Checking") : n.verified ?
        [t("已验证", "Verified"), n.udp ? "TCP + UDP" : "TCP", n.rttUs != null && (n.rttUs / 1000).toFixed(1) + " ms", n.load != null && t("负载 ", "Load ") + percent(n.load)].filter(Boolean).join(" · ")
        : !n.registered ? t("仅支持自用", "Private use only") : n.checked ? t("尚未通过探测", "Unverified") : t("等待探测", "Waiting for probe")
      return <article key={n.id} className="flex flex-wrap items-center justify-between gap-3 py-3 first:pt-0">
        <div className="min-w-0 space-y-1 wrap-anywhere">
          <h3 className="flex flex-wrap items-center gap-2 font-semibold"><Server size={16} />{n.name}
            <span className="rounded-md bg-surface px-2 py-1 text-xs font-medium">{names[n.state]}</span></h3>
          <p className="hint">{[n.region, n.carrier, health].filter(Boolean).join(" · ")}</p>
          {n.shared && <p className="hint">{[
            trafficSize(n.committed) + " / " + (n.monthly === "0" ? t("不限", "Unlimited") : trafficSize(n.monthly)),
            n.kbps === "0" ? t("不限速", "Uncapped") : Number(n.kbps) / 1000 + " Mbps",
            n.concurrent ? t("并发 ", "Concurrency ") + n.concurrent : t("不限并发", "Unlimited concurrency"),
            n.startMinute === n.endMinute ? t("全天", "All day") : clock(n.startMinute) + "–" + clock(n.endMinute) + " UTC",
          ].join(" · ")}</p>}
        </div>
        {n.registered && <div className="flex flex-wrap items-center gap-3">
          <Button size="sm" variant="outline" disabled={locked || !n.canProbe} onClick={() => void run({ kind: "probeRelay", data: { id: n.id, revision: n.revision } })}>
            <Activity />{t("探测", "Probe")}</Button>
          <Toggle label={t("公开互助", "Share")} checked={n.shared} disabled={locked || (!n.shared && (!hub.canShare || n.state === "blocked"))}
            onChange={enabled => void publish(enabled)} />
        </div>}
      </article>
    })}</div>
    <Button size="sm" variant="outline" disabled={locked} onClick={() => void run({ kind: "webTarget", data: { section: "nodes" } })}><ExternalLink />
      {t("管理节点与限额", "Manage relays and limits")}</Button>
  </Card>
}

function LocalRelays({ data, locked }: { data: TrafficState; locked: boolean }) {
  const { state, send, t, run, confirm } = useDesktop()
  const platform = data.options.filter(n => n.catalog === "platform")
  return <Card title={t("线路实测与本机选用", "Route tests and local access")}
    hint={t("本机停用只影响这台设备，不会修改节点的公开状态。", "Local changes only affect this device. They do not change public sharing.")}>
    <div className="flex flex-wrap gap-2">
      {state.pages.includes("benchmark") && <Button variant="outline" onClick={() => void send({ kind: "open", page: "benchmark" })}><Gauge />{t("线路实测", "Run benchmark")}</Button>}
      {state.pages.includes("relay") && <Button variant="outline" onClick={() => void send({ kind: "open", page: "relay" })}><Cloud />{t("自建中继", "Self-hosted relays")}</Button>}
      {state.pages.includes("history") && <Button variant="ghost" onClick={() => void send({ kind: "open", page: "history" })}>{t("统计与诊断", "Statistics and diagnostics")}</Button>}
    </div>
    {data.proxy && <p className="hint">{t("当前要求中继使用代理，互助线路已暂停。", "Community routes are suspended while a relay proxy is required.")}</p>}
    {!!platform.length && !platform.some(n => n.enabled && n.state === "ready") &&
      <p role="alert" className="text-destructive">{t("本机没有已启用且可用的平台节点。", "No enabled platform relay is available.")}</p>}
    <div className="space-y-4">{data.options.map(n => {
      const toggle = async (enabled: boolean) => {
        if (!enabled && !await confirm(t("本机停用此节点？", "Disable this relay locally?"), n.name + " · " + t("经该节点连接的会话可能中断。", "Sessions using this relay may disconnect."))) return
        await run({ kind: "localRelay", data: { id: n.id, catalog: n.catalog, enabled } })
      }
      return <Toggle key={n.catalog + n.id} label={n.name} checked={n.enabled} disabled={locked} onChange={value => void toggle(value)}
        hint={[n.region, n.platform ? t("平台日配额", "Daily platform quota") : t("互助 1∶1", "Community 1:1"),
          n.state && (n.state === "ready" ? t("可用", "Ready") : t("暂不可用", "Unavailable")), n.registered && t("本机已登记", "Registered"),
          n.peers.join(" · ")].filter(Boolean).join(" · ")} />
    })}</div>
  </Card>
}

export function Traffic({ data }: { data: TrafficState }) {
  const { send, t, pending, state } = useDesktop()
  const locked = pending || data.loading
  const hub = data.hub
  const group = hub?.checkIn?.group || data.group
  const regions = [...new Set(hub?.plaza.map(n => n.region).filter(Boolean))].sort()
  return <div className="mx-auto max-w-5xl space-y-5 px-5 py-6 lg:px-8" aria-busy={data.loading}>
    {data.caution && <p role="alert" className="rounded-lg border p-3 text-sm text-destructive wrap-anywhere">{data.caution}</p>}
    {!data.connected ? <Card title={t("登录查看账号流量与节点", "Sign in for account usage and relays")} hint={t("无需登录即可使用局域网和本机中继。", "LAN and local relays work without signing in.")}>
      <div className="flex flex-wrap gap-2">
        <Button onClick={() => void send({ kind: "open", page: "account" })}>{t("登录账号", "Sign in")}</Button>
        {state.pages.includes("relay") && <Button variant="outline" onClick={() => void send({ kind: "open", page: "relay" })}>
          {t("自建中继", "Self-hosted relays")}</Button>}
      </div>
    </Card> : data.deploying ? <NodeDeployment key={state.document?.scope} data={data} /> : <>
      {hub ? <>
        <Wallet hub={hub} locked={locked} />
        {hub.checkIn?.enabled && <CheckInStrip summary={hub.checkIn} locked={locked} />}
        <div className="flex flex-wrap items-center gap-3 text-xs text-muted-foreground">
          <ShieldCheck size={15} />{group && <span>{t("等级 ", "Tier ") + group} · </span>}
          {(hub.qualityFirst ?? data.cached?.qualityFirst) ? t("平台与互助之间优先质量", "Prefer quality between platform and community routes") : t("自有中继优先 · 自用免费", "Own relays first · free for private use")}
          {data.loading && <span role="status">{t("正在更新…", "Updating…")}</span>}
        </div>
        <Strategy hub={hub} locked={locked} regions={regions} />
        <MyRelays hub={hub} locked={locked} />
        <Plaza hub={hub} locked={locked} regions={regions} />
      </> : data.cached ? <Card title={t("最近同步的互助余额", "Last synced balance")} hint={new Date(data.cached.updated * 1000).toLocaleString()}>
        <strong>{trafficSize(data.cached.available)}</strong> · {t("已预留 ", "Held ") + trafficSize(data.cached.held)}
      </Card> : data.loading && <p role="status">{t("正在读取节点…", "Loading relays…")}</p>}
      <LocalRelays data={data} locked={locked} />
    </>}
  </div>
}
