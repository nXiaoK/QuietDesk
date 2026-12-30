import { useState } from "react"
import { ChevronRight, Copy, ExternalLink, HandHelping, LogOut, Monitor, QrCode, RefreshCw, X } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { AccountDevice, AccountDirect, AccountProfile, AccountState, NoteStep, SessionNote, TelemetrySetting } from "@/lib/rpc"
import { BookEditor } from "./BookEditor"
import { Card, FieldError, TextField, Toggle } from "./Controls"
import { QR } from "./PrivateImage"
import { SignIn } from "./SignIn"
import { Button } from "./ui/button"

function Direct({ data, busy }: { data: AccountDirect; busy: boolean }) {
  const { t, run } = useDesktop()
  const { value, change, clear, dirty } = useDraft(data)
  return <Card title={t("同账号连接", "Account connections")}>
    <Toggle disabled={busy} label={t("允许同账号设备直连", "Allow direct connections from my devices")} checked={value.enabled} onChange={enabled => change({ enabled })} />
    <Toggle disabled={busy} label={t("每次连接都需要确认", "Require confirmation")} checked={value.confirm} onChange={confirm => change({ confirm })} />
    <Button disabled={!dirty || busy} onClick={async () => { if (await run({ kind: "setAccountDirect", data: value })) clear() }}>{t("保存", "Save")}</Button>
  </Card>
}

function Peer({ peer, busy }: { peer: AccountDevice; busy: boolean }) {
  const { t, confirm, run, send } = useDesktop()
  const [editing, edit] = useState(false)
  const { value, change, clear, dirty } = useDraft({ name: peer.name })
  const remove = async () => {
    if (await confirm(t("移除设备并断开其账号连接？", "Remove and disconnect this device?"), peer.name)) {
      await run({ kind: "accountDevice", data: { step: "remove", id: peer.id } })
    }
  }
  const done = () => { edit(false); clear() }
  return <div className="flex flex-wrap items-center gap-2 py-3">
    <Monitor size={18} className="me-1 text-muted-foreground" />
    {editing ? <form className="flex flex-1 flex-wrap items-end gap-2" onSubmit={async event => {
      event.preventDefault()
      if (!busy && dirty && await run({ kind: "accountDevice", data: { step: "rename", id: peer.id, name: value.name.trim() } })) done()
    }}>
      <div className="min-w-36 flex-1">
        <TextField field={"device-" + peer.id} label={t("设备名称", "Device name")} value={value.name} disabled={busy} onValue={name => change({ name })} />
      </div>
      <Button variant="outline" disabled={busy} type="button" onClick={done}>{t("取消", "Cancel")}</Button>
      <Button disabled={busy || !dirty} type="submit">{t("保存名称", "Save name")}</Button>
    </form> : <>
      <div className="min-w-36 flex-1 wrap-anywhere">
        <strong>{peer.name}</strong>{peer.local && <span className="ms-2 text-xs text-selection-ink">{t("本机", "This device")}</span>}
        <p className="hint">{peer.platform} · ID {peer.nid}</p>
      </div>
      {peer.inspect && <Button variant="outline" size="sm" disabled={busy} onClick={() => void send({ kind: "inspect", id: peer.inspect! })}>{t("详情", "Details")}</Button>}
      <Button size="sm" variant="outline" disabled={busy} onClick={() => edit(true)}>{t("改名", "Rename")}</Button>
      {!peer.local && <Button size="sm" variant="ghost" disabled={busy} className="text-destructive" onClick={() => void remove()}>{t("移除", "Remove")}</Button>}
    </>}
  </div>
}

function Enrollment({ profile, busy }: { profile: AccountProfile; busy: boolean }) {
  const { pending, t, run, confirm } = useDesktop()
  const { approval, enrollment } = profile
  const { value, change, clear } = useDraft({ code: "" })
  async function respond(approve: boolean) {
    if (!approval || (approve && !await confirm(t("允许此设备登录？", "Approve this sign-in?"), approval.name))) return
    await run({ kind: "authorizeEnrollment", data: { id: approval.id, approve } })
  }
  return <Card title={t("添加设备", "Add a device")} hint={t("只为你信任的设备生成登录凭据。", "Issue sign-in credentials only for devices you trust.")}>
    {enrollment ? <>
      <QR bits={enrollment.qr} label={t("登录二维码", "Sign-in QR")} />
      <p className="hint">{t("有效期至", "Expires")} {new Date(enrollment.expires * 1000).toLocaleString()}</p>
      <div className="flex gap-2">
        <Button disabled={busy} onClick={() => void run({ kind: "accountAction", data: { step: "copyEnrollment", id: enrollment.key } })}><Copy />{t("复制登录链接", "Copy sign-in link")}</Button>
        <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "accountAction", data: { step: "hideEnrollment" } })}>{t("隐藏", "Hide")}</Button>
      </div>
    </> : <Button variant="outline" disabled={busy} onClick={() => void run({ kind: "accountAction", data: { step: "createEnrollment" } })}><QrCode />{t("生成登录二维码", "Create sign-in QR")}</Button>}
    {approval ? <div className="space-y-3 rounded-lg bg-surface p-4">
      <strong>{t("设备登录请求", "Device sign-in request")}</strong>
      <p className="wrap-anywhere">{approval.name}</p>
      <div className="flex gap-2">
        <Button disabled={busy} variant="outline" onClick={() => void respond(false)}>{t("拒绝", "Reject")}</Button>
        <Button disabled={busy} onClick={() => void respond(true)}>{t("确认登录", "Approve")}</Button>
      </div>
    </div> : <form className="flex items-end gap-2" onSubmit={async e => {
      e.preventDefault()
      if (!busy && await run({ kind: "lookupEnrollment", data: value })) clear()
    }}>
      <div className="min-w-0 flex-1"><TextField field="code" label={t("待批准设备的设备码", "Device code to review")} disabled={busy}
        value={value.code} onValue={code => change({ code })} maxLength={32} type="password" /></div>
      <Button disabled={busy || !value.code.trim()} type="submit">{t("查询设备", "Look up")}</Button>
    </form>}
  </Card>
}

function Telemetry({ preference, server, busy }: { preference: TelemetrySetting; server: string; busy: boolean }) {
  const { t, run, confirm, state } = useDesktop()
  const { kind, enabled, canEnable } = preference
  const reports = kind === "connections"
  const title = reports ? t("发送本设备的连接诊断", "Send connection diagnostics") : t("发送本设备的故障统计", "Send incident statistics")
  const hint = reports ? t("记录连接和传输切换，管理员可查看和导出，最多保留 14 天。", "Connection and transport changes can be reviewed and exported by administrators for up to 14 days.") :
    t("按天汇总连接失败和本机异常，保留 14 天。", "Daily failure and incident counts are retained for 14 days.")
  return <Toggle label={title} hint={hint} disabled={busy || !enabled && !canEnable} checked={enabled} onChange={async next => {
    // Windows rechecks the secure desktop and obtains consent in the local UI.
    if (next && state.platform !== "windows" && !await confirm(title, server + "\n" + hint)) return
    await run({ kind: "setTelemetry", data: { kind, enabled: next } })
  }} />
}

function Note({ item, busy }: { item: SessionNote; busy: boolean }) {
  const { t, run, confirm } = useDesktop()
  const { value, change, clear, dirty } = useDraft({ body: "" })
  const id = item.id
  const delivered = item.status === "delivered"
  const compose = !item.incoming && item.status === "allowed"
  const receive = item.incoming && item.status === "pending"
  async function act(step: NoteStep) {
    if (step === "delete" && !await confirm(t("删除双方服务器记录？", "Delete the server record for both devices?"), item.device)) return
    if (step === "cancel" && dirty && !await confirm(t("撤销留言并放弃草稿？", "Cancel and discard the draft?"))) return
    if (await run({ kind: "sessionNote", data: { step, id, body: step === "send" ? value.body.trim() : undefined } })) clear()
  }
  return <div className="space-y-2 border-t pt-3">
    <strong className="wrap-anywhere">{item.device}</strong>
    <p className="hint">{delivered ? t("已打开", "Opened") : receive ? t("待接收", "Waiting to receive") : item.status === "pending" ?
      t("等待对方打开", "Waiting for the recipient") : compose ? t("可写留言", "You can leave a message") : t("已授权", "Allowed")}</p>
    {(!item.incoming || delivered) && item.message && <p className="select-text rounded-lg bg-surface p-3 whitespace-pre-wrap wrap-anywhere">{item.message}</p>}
    {compose && <>
      <textarea value={value.body} onChange={e => change({ body: e.currentTarget.value })} maxLength={2048} disabled={busy}
        aria-label={t("留言", "Message")} className="w-full rounded-md border bg-background p-3" />
      <FieldError field={"body-" + id} />
    </>}
    <div className="flex gap-2">
      {receive && <Button disabled={busy} onClick={() => void act("open")}>{t("接收", "Receive")}</Button>}
      {compose && <Button disabled={busy || !value.body.trim()} onClick={() => void act("send")}>{t("投递", "Send")}</Button>}
      <Button variant="outline" disabled={busy} onClick={() => void act(delivered ? "delete" : "cancel")}>{delivered ? t("删除", "Delete") : t("撤销", "Cancel")}</Button>
    </div>
  </div>
}

function Profile({ data, busy }: { data: AccountProfile; busy: boolean }) {
  const { t, state, send, run, confirm } = useDesktop()
  const { notes, book } = data
  async function logout() {
    if (await confirm(t("退出登录？", "Sign out?"), t("退出后本机会从账号移除，账号线路将停用。手动配对的记录仍会保留。", "This device will be removed and account routes disabled. Manual connections are kept."))) {
      await run({ kind: "accountAction", data: { step: "logout" } })
    }
  }
  return <>
    <Card title={data.name} hint={[data.server, data.device, data.nid && "ID " + data.nid].filter(Boolean).join(" · ")}>
      {(data.suspended || !data.online) && <p role="status">{data.suspended ? t("账号已停用", "Account suspended") : t("账号服务离线", "Account service offline")}</p>}
      <div className="flex flex-wrap gap-2">
        {data.nid && <Button variant="outline" disabled={busy} onClick={() => void run({ kind: "accountAction", data: { step: "copyId" } })}><Copy />{t("复制设备 ID", "Copy ID")}</Button>}
        <Button disabled={busy} variant="outline" onClick={() => void run({ kind: "accountAction", data: { step: "web" } })}><ExternalLink />{t("网页管理", "Web console")}</Button>
        {state.pages.includes("assistance") && <Button variant="outline" disabled={busy} onClick={() => void send({ kind: "open", page: "assistance" })}>
          <HandHelping />{t("临时协助", "Temporary assistance")}</Button>}
        <Button variant="ghost" className="ms-auto text-destructive" disabled={busy} onClick={() => void logout()}><LogOut />{t("退出登录", "Sign out")}</Button>
      </div>
    </Card>
    {data.direct && <Direct data={data.direct} busy={busy} />}
    {!data.suspended && <Enrollment profile={data} busy={busy} />}
    {!!data.devices.length && <Card title={t("我的设备", "My devices")}>
      <div className="divide-y">{data.devices.map(peer => <Peer key={peer.id} peer={peer} busy={busy || data.suspended} />)}</div>
    </Card>}
    {book && <Card title={t("地址簿与分组", "Address book and groups")} hint={book.issue ?? undefined}
      extra={<Button variant="outline" disabled={busy || book.busy} onClick={() => void run({ kind: "accountAction", data: { step: "syncBook" } })}><RefreshCw />{t("同步", "Sync")}</Button>}>
      <div className="divide-y">{book.entries.map(({ entry, id }) => <details className="group py-2" key={id}>
        <summary className="flex cursor-pointer items-center gap-2 py-1 font-medium"><ChevronRight size={16} className="shrink-0 group-open:rotate-90" />
          <span className="min-w-0 wrap-anywhere">{entry.title}</span>
          {entry.draft && <span className="hint">{entry.conflict ? t("待处理冲突", "Conflict") : t("待同步", "Pending")}</span>}
        </summary>
        <BookEditor entry={{ ...entry, busy: busy || entry.busy }} />
      </details>)}</div>
    </Card>}
    {notes && <Card title={t("会话留言", "Session notes")}>
      <Button variant="outline" disabled={busy} onClick={() => void run({ kind: "sessionNote", data: { step: "list" } })}>{t("读取留言", "Load notes")}</Button>
      {notes.map(item => <Note key={item.id} item={item} busy={busy} />)}
    </Card>}
    {!!data.telemetry.length && <Card title={t("诊断数据", "Diagnostics")} hint={data.server}>
      {data.telemetry.map(item => <Telemetry key={item.kind} preference={item} server={data.server} busy={busy} />)}
    </Card>}
  </>
}

export function Account({ data }: { data: AccountState }) {
  const { t, state, run, pending } = useDesktop()
  const busy = pending || data.busy
  return <div className="page" key={state.document?.scope} aria-busy={busy}>
    {data.error && <p role="alert" className="text-destructive wrap-anywhere">{data.error}</p>}
    {data.status && <p role="status" className="hint wrap-anywhere">{data.status}</p>}
    {data.unavailable ? <Card title={t("无法连接账号服务", "Account service unavailable")}>
      <Button disabled={busy} onClick={() => void run({ kind: "accountAction", data: { step: "retry" } })}>{t("重试", "Retry")}</Button>
    </Card> : data.profile ? <Profile data={data.profile} busy={busy} /> : data.login && <SignIn data={data.login} busy={busy} />}
    {data.notices.map(notice => <div className="flex items-center gap-2 rounded-lg border px-5 py-3" key={notice.id}>
      <p className="min-w-0 flex-1 wrap-anywhere">{notice.name}</p>
      <Button variant="ghost" aria-label={t("关闭提醒", "Dismiss")} disabled={busy} onClick={() => void run({ kind: "accountAction", data: { step: "dismissNotice", id: notice.id } })}><X /></Button>
    </div>)}
  </div>
}
