import { useSensitive } from "./PrivateImage"
import { Copy, Eye, EyeOff, RefreshCw } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { CodeStep, IdentityBadge, IdentityRules, IdentityState, ReportReason, RosterMode, RosterName, Visit } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, FieldError, Select, TextField, Toggle } from "./Controls"

export function DeviceId({ badge }: { badge: IdentityBadge }) {
  const { pending, run, state, t } = useDesktop()
  const code = useSensitive(badge.code)
  const act = (step: CodeStep) => void run({ kind: "identityCode", data: { key: badge.key, step } })
  const busy = pending || badge.busy
  return <div className="space-y-3">
    <div className="flex flex-wrap items-center justify-between gap-3">
      <div>
        <p className="hint">{t("本机设备 ID", "This device ID")}</p>
        <p className="select-text text-[24px] font-semibold tracking-wide tabular-nums">{badge.nid}</p>
      </div>
      <Button variant="outline" size="sm" disabled={busy} onClick={() => act("copyId")}><Copy />{t("复制 ID", "Copy ID")}</Button>
    </div>
    {badge.canReveal && <div className="flex flex-wrap items-center gap-2">
      <div className="mr-auto">
        <p className="hint">{t("临时验证码", "Temporary code")}</p>
        <p className="select-text font-mono text-xl font-semibold tracking-widest">{code || "••••••"}</p>
      </div>
      <Button variant="outline" size="sm" disabled={pending || (!badge.code && busy)} onClick={() => act(badge.code ? "hide" : "show")}>
        {badge.code ? <EyeOff /> : <Eye />}{badge.code ? t("隐藏", "Hide") : t("显示", "Reveal")}
      </Button>
      <Button variant="outline" size="sm" disabled={busy} onClick={() => act("copyCode")}><Copy />{t("复制验证码", "Copy code")}</Button>
      <Button variant="outline" size="sm" disabled={busy} aria-label={t("刷新临时码", "Rotate code")} onClick={() => act("rotate")}><RefreshCw /></Button>
    </div>}
    {badge.lockedUntil > Date.now() / 1000 ? <p className="hint">{t("验证已锁定至 ", "Locked until ")}{new Date(badge.lockedUntil * 1000).toLocaleString(state.language)}</p> :
      badge.reason && <p className="hint">{badge.reason}</p>}
  </div>
}

function Policy({ data, source, badge }: { data: IdentityState; source: IdentityRules; badge: IdentityBadge }) {
  const { run, t, pending, state } = useDesktop()
  const { value, dirty, clear, change } = useDraft(source, badge.key)
  const busy = pending || badge.busy
  const choice = (field: keyof Omit<IdentityRules, "lockAfterSession">, label: string, options: Record<string, string>) => {
    const rules = data.restrictions.filter(rule => rule.field === field)
    return <div className="min-w-0 space-y-1">
      <Select label={label} field={field} value={value[field]} disabled={busy} onChange={next => change({ [field]: next })}>
        {Object.entries(options).map(([id, name]) => <option value={id} key={id} disabled={id !== source[field] && rules.some(rule => rule.value === id)}>{name}</option>)}
      </Select>
      {rules.map(rule => <p key={rule.value} className="hint">{rule.reason}</p>)}
    </div>
  }
  return <Card title={t("连接策略", "Connection policy")}>
    {choice("permission", t("谁可以连接", "Who can connect"), {
      all: state.platform === "linux" ? t("同账号或凭验证码申请", "My account or with a code") : t("同账号直连，其他人凭验证码", "My account directly, others with a code"),
      confirm: t("其他人验证后仍需本机同意", "Other accounts also need local approval"),
      accountOnly: t("仅同账号", "My account only"), none: t("全部禁止", "No one"),
    })}
    <div className="grid gap-4 md:grid-cols-3">
      {choice("verify", t("验证方式", "Verification"), {
        temp: t("仅临时验证码", "Temporary code"), fixed: t("仅固定密码", "Fixed password"), both: t("两者皆可", "Either"),
      })}
      {choice("codeStyle", t("验证码格式", "Code format"), {
        digits6: t("6 位数字", "6 digits"), alnum6: t("6 位字母数字", "6 alphanumeric"), alnum8: t("8 位字母数字", "8 alphanumeric"),
      })}
      {choice("rotate", t("验证码更新", "Rotation"), {
        manual: t("手动", "Manual"), afterSession: t("每次远控结束后", "After a session"), hourly: t("每小时", "Hourly"),
        "12h": t("每 12 小时", "Every 12 hours"), daily: t("每日", "Daily"),
      })}
    </div>
    {value.lockAfterSession != null && <Toggle label={t("非同账号会话结束后锁屏", "Lock after sessions from other accounts")}
      checked={value.lockAfterSession} disabled={busy} onChange={lockAfterSession => change({ lockAfterSession })} />}
    <Button disabled={!dirty || busy} onClick={async () => {
      if (await run({ kind: "updatePolicy", data: { key: badge.key, rules: value } })) clear()
    }}>{t("保存策略", "Save policy")}</Button>
  </Card>
}

function Password({ data, badge }: { data: IdentityState; badge: IdentityBadge }) {
  const { run, pending, t, confirm } = useDesktop()
  const { value, clear, change } = useDraft({ password: "" }, badge.key)
  const busy = pending || badge.busy
  const enough = [...value.password.trim()].length >= data.minimum
  return <Card title={t("固定密码", "Fixed password")} hint={data.passwordSet ? t("已设置", "Configured") : t("未设置", "Not set")}>
    <TextField type="password" field="password" autoComplete="new-password" maxLength={512} label={t("新密码", "New password")}
      value={value.password} onValue={password => change({ password })} disabled={!data.canSet || busy}
      hint={t("最少字符数", "Minimum characters") + " · " + data.minimum} />
    <div className="flex gap-2">
      <Button disabled={busy || !data.canSet || !enough} onClick={async () => {
        const password = value.password
        clear()
        await run({ kind: "setIdentityPassword", data: { key: badge.key, password } })
      }}>{t("保存密码", "Save password")}</Button>
      {data.passwordSet && <Button disabled={busy} variant="outline" className="text-destructive" onClick={async () => {
        if (await confirm(t("清除固定密码？", "Clear the fixed password?"))) {
          clear()
          await run({ kind: "clearIdentityPassword", data: { id: badge.key } })
        }
      }}>{t("清除密码", "Clear password")}</Button>}
    </div>
  </Card>
}

function PrincipalList({ list, badge, data }: { list: RosterName; badge: IdentityBadge; data: IdentityState }) {
  const { run, t, pending, confirm, state } = useDesktop()
  const busy = pending || badge.busy
  const { value, clear, change } = useDraft({ target: "", note: "" }, badge.key)
  const title = list === "blacklist" ? t("黑名单", "Block list") : t("白名单", "Allow list")
  return <Card title={title}>
    <TextField field="target" label={t("设备 ID 或账号 UUID", "Device ID or account UUID")} value={value.target} onValue={target => change({ target })} />
    <TextField field="note" label={t("备注", "Label")} value={value.note} onValue={note => change({ note })} maxLength={64} />
    <Button disabled={busy || !value.target.trim()} onClick={async () => {
      if (await run({ kind: "addPrincipal", data: { key: badge.key, list, ...value } })) clear()
    }}>{t("添加到", "Add to ") + title}</Button>
    {data.entries.filter(entry => entry.list === list).map(entry => <div key={entry.id} className="flex items-center gap-2 border-t pt-2">
      <div className="min-w-0 flex-1 select-text wrap-anywhere">{entry.name}<p className="hint">
        {entry.note} · {new Date(entry.addedAt * 1000).toLocaleDateString(state.language)}</p>
      </div>
      <Button disabled={busy} size="sm" variant="outline" onClick={async () => {
        if (await confirm(t("移除此条记录？", "Remove this entry?"), entry.name)) {
          await run({ kind: "removePrincipal", data: { key: badge.key, id: entry.id, list } })
        }
      }}>{t("移除", "Remove")}</Button>
    </div>)}
  </Card>
}

function Visitor({ item, badge, reports }: { item: Visit; badge: IdentityBadge; reports: boolean }) {
  const { run, t, pending, confirm, state } = useDesktop()
  const { value, change, clear } = useDraft<{ reason: ReportReason }>({ reason: "spam" }, badge.key)
  const busy = pending || badge.busy
  const names: Record<string, string> = { pending: t("等待确认", "Pending"), blocked: t("名单拒绝", "Blocked"), locked: t("已锁定", "Locked"),
    bad_secret: t("验证失败", "Verification failed"), approved: t("已通过", "Approved"), denied: t("已拒绝", "Denied"), expired: t("已过期", "Expired") }
  return <div className="space-y-2 border-t pt-3">
    <p className="select-text font-medium wrap-anywhere">{item.device} · {item.account} · {item.nid}</p>
    <p className="hint">{new Date(item.time * 1000).toLocaleString(state.language)} · {Object.hasOwn(names, item.result) ? names[item.result] : t("未知", "Unknown")}</p>
    <div className="flex flex-wrap items-end gap-2">
      <Button variant="outline" disabled={busy} onClick={async () => {
        if (await confirm(t("拉黑此来访者？", "Block this visitor?"), item.device)) await run({ kind: "blockVisitor", data: { key: badge.key, id: item.id } })
      }}>{t("拉黑", "Block")}</Button>
      {reports && <>
        <Select field="reason" label={t("举报理由", "Report reason")} value={value.reason} disabled={busy} onChange={reason => change({ reason: reason as ReportReason })}>
          <option value="spam">{t("垃圾信息", "Spam")}</option><option value="harassment">{t("骚扰", "Harassment")}</option>
          <option value="fraud">{t("诈骗", "Fraud")}</option><option value="other">{t("其他", "Other")}</option>
        </Select>
        <Button variant="outline" disabled={busy} onClick={async () => {
          if (await confirm(t("向账号服务提交举报？", "Report to the account service?"), item.device) &&
            await run({ kind: "reportVisitor", data: { key: badge.key, id: item.id, reason: value.reason } })) clear()
        }}>{t("举报", "Report")}</Button>
      </>}
    </div>
  </div>
}

export function Identity({ data }: { data: IdentityState }) {
  const { t, run, pending } = useDesktop()
  const { badge } = data
  const mode = useDraft({ value: data.mode }, badge?.key)
  if (!badge || !data.rules) return <p className="page">{data.status || t("账号或设备已变化，请重新打开。", "Account or device changed. Reopen this page.")}</p>
  const busy = pending || badge.busy
  return <div className="page">
    <section className="panel p-5"><DeviceId badge={badge} /></section>
    {data.status && <p role="status">{data.status}</p>}
    <Policy data={data} badge={badge} source={data.rules} />
    <Password data={data} badge={badge} />
    {data.mode && <>
      <Card title={t("访问名单", "Access lists")}>
        <Select field="mode" disabled={busy} label={t("名单模式", "List mode")} value={mode.value.value ?? data.mode} onChange={v => mode.change({ value: v as RosterMode })}>
          <option value="none">{t("不使用名单", "No list")}</option>
          <option value="blacklist">{t("仅黑名单", "Block list only")}</option>
          <option value="whitelist">{t("仅白名单", "Allow list only")}</option>
        </Select>
        <Button className="mr-2" disabled={busy || !mode.dirty} onClick={async () => {
          if (mode.value.value && await run({ kind: "setRosterMode", data: { key: badge.key, mode: mode.value.value } })) mode.clear()
        }}>{t("保存名单模式", "Save list mode")}</Button>
        <Button variant="outline" disabled={busy} onClick={() => void run({ kind: "loadRoster", data: { id: badge.key } })}>
          {data.loaded ? t("刷新名单", "Refresh lists") : t("查看名单", "Load lists")}
        </Button>
        <FieldError field="list" />
      </Card>
      {data.loaded && <div className="grid gap-4 lg:grid-cols-2">
        <PrincipalList list="blacklist" badge={badge} data={data} />
        <PrincipalList list="whitelist" badge={badge} data={data} />
      </div>}
      {data.visits.length > 0 && <Card title={t("最近来访", "Recent visitors")}>
        {data.visits.map(item => <Visitor key={item.id} item={item} badge={badge} reports={data.reports} />)}
      </Card>}
    </>}
  </div>
}
