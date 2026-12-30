import { useState } from "react"
import { Copy, QrCode, RefreshCw, ShieldCheck } from "lucide-react"
import type { ApplicationMode, DirectEndpoint, HostApplications, HostState, PairStep } from "@/lib/rpc"
import { useDesktop, useDraft } from "@/lib/controller"
import { portNumber } from "@/lib/target"
import { Button } from "./ui/button"
import { Card, FieldError, Select, TextField, Toggle } from "./Controls"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "./ui/dialog"
import { QR } from "./PrivateImage"

export function Invitations({ data }: { data: HostState }) {
  const { t, run, pending, confirm, state } = useDesktop()
  const [selected, choose] = useState("")
  const { pairing } = data
  const { value, change, clear } = useDraft({ secret: "" })
  const address = pairing.endpoints.some(item => item.address === selected) ? selected : pairing.endpoints[0]?.address
  const endpoint = pairing.endpoints.find(item => item.address === address)
  async function pair(step: PairStep) {
    if (step === "generate" && !await confirm(t("生成新的配对码？", "Generate a new pairing code?"),
      t("原配对码立即失效。请仅通过可信渠道传递新码。", "The old code will stop working. Share the new one only through a trusted channel."))) return
    if (step === "restore" && !await confirm(t("使用输入的原码替换当前配对码？", "Replace the current pairing code?"))) return
    if (step === "showQr" && !await confirm(t("显示连接二维码？", "Show the connection QR?"),
      t("二维码含有配对码，请只向可信人员展示。", "The QR includes your pairing code. Show it only to trusted people."))) return
    const secret = step === "restore" ? value.secret : undefined
    if (secret) clear()
    const invitation = step === "showQr" || step === "copyInvite"
    const target = step === "copyInvite" ? pairing.qrAddress ?? address : address
    await run({ kind: "setPairing", data: { step, secret, ...(invitation ? { address: target, port: data.settings.port } : {}) } })
  }
  return <>
    <Card title={t("本机地址", "Local addresses")} hint={!pairing.endpoints.length ? t("暂无可用地址。", "No address available.") : undefined}>
      {pairing.endpoints.length > 1 ? <Select field="address" label={t("选择地址", "Choose address")} value={address ?? ""} onChange={choose}>
        {pairing.endpoints.map(item => <option key={item.address} value={item.address}>{item.label}</option>)}
      </Select> : endpoint && <p className="select-text rounded-lg bg-surface p-3 font-mono wrap-anywhere">{endpoint.label}</p>}
      {pairing.available && <div className="flex flex-wrap gap-2">
        <Button variant="outline" size="sm" disabled={pending} onClick={() => void pair("copy")}><Copy />{t("复制配对码", "Copy pairing code")}</Button>
        {address && <>
          <Button variant="outline" size="sm" disabled={pending} onClick={() => void pair("copyInvite")}><Copy />{t("复制邀请", "Copy invite")}</Button>
          <Button size="sm" variant="outline" disabled={pending} onClick={() => void pair("showQr")}><QrCode />{t("二维码", "QR code")}</Button>
        </>}
      </div>}
      {!pairing.available && data.locked && <p className="hint">{t("当前共享没有可用的配对码。", "No pairing code is available for this session.")}</p>}
      {!data.desktopShare && <details open={!pairing.available && !data.locked && !state.signedIn} className="border-t pt-3">
        <summary className="cursor-pointer text-sm font-medium">{t("管理配对码", "Manage pairing code")}</summary>
        <div className="mt-3 space-y-3">
          <p className="hint">{t("仅与可信设备分享。更换配对码前请先停止共享和独立服务。",
            "Only share with trusted devices. Stop sharing and standalone services before replacing a code.")}</p>
          <Button variant="outline" disabled={pending || data.locked} onClick={() => void pair("generate")}>
            {pairing.available ? t("重新生成配对码", "Regenerate code") : t("生成配对码", "Generate pairing code")}
          </Button>
          {pairing.canRestore ? <>
            <TextField field="pairing" label={t("原配对码", "Previous pairing code")} type="password" autoComplete="new-password"
              disabled={pending || data.locked} value={value.secret} onValue={secret => change({ secret })} />
            <Button variant="outline" disabled={pending || data.locked || !value.secret.trim()} onClick={() => void pair("restore")}>{t("恢复原码", "Restore code")}</Button>
          </> : <FieldError field="pairing" />}
        </div>
      </details>}
    </Card>
    {pairing.qr && <Dialog open onOpenChange={open => { if (!open) void pair("hideQr") }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{t("连接二维码", "Connection QR")}</DialogTitle>
          <DialogDescription>{pairing.qrAddress} · {t("一分钟后或窗口失焦时隐藏。", "Hides after a minute or when this window loses focus.")}</DialogDescription>
        </DialogHeader>
        <QR label={t("连接二维码", "Connection QR")} bits={pairing.qr} />
        <DialogFooter>
          <Button variant="outline" onClick={() => void pair("hideQr")}>{t("隐藏二维码", "Hide QR")}</Button>
          <Button disabled={pending} onClick={() => void pair("copyInvite")}>{t("复制邀请", "Copy invite")}</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>}
  </>
}

export function Trusted({ data }: { data: HostState }) {
  const { run, t, pending, confirm, state } = useDesktop()
  return <Card title={t("已信任设备", "Trusted devices")} hint={t("撤销后该设备再次连接需要重新确认。", "Revoked devices will require approval the next time they connect.")}
    extra={<Button size="sm" variant="outline" disabled={pending} onClick={() => void run({ kind: "trustRefresh" })}><RefreshCw />{t("刷新", "Refresh")}</Button>}>
    {data.trusted.length ? data.trusted.map(device => <div key={device.id} className="flex items-center gap-3 border-t pt-3">
      <ShieldCheck size={16} className="text-online" />
      <div className="min-w-0 flex-1 truncate" dir="auto">{device.name}
        {device.approvedAt ? <p className="hint">{new Date(device.approvedAt * 1000).toLocaleString(state.language)}</p> : null}</div>
      <Button size="sm" variant="ghost" className="text-destructive" disabled={pending} onClick={async () => {
        if (await confirm(t("撤销对此设备的信任？", "Revoke trust for this device?"), device.name)) {
          await run({ kind: "trustRevoke", data: { id: device.id } })
        }
      }}>{t("撤销信任", "Revoke trust")}</Button>
    </div>) : <p className="hint">{t("暂无已信任设备。", "No trusted devices.")}</p>}
  </Card>
}

export function PublicEndpoint({ data }: { data: DirectEndpoint }) {
  const { t, run, pending } = useDesktop()
  const { value, change, clear, dirty } = useDraft({ ip: data.ip, port: data.port?.toString() || "", reverse: data.reverse })
  const port = portNumber(value.port)
  const invalid = (value.port || value.ip) && !port
  return <Card title={t("账号公网直连", "Public direct connection")}>
    <div className="grid grid-cols-[1fr_8rem] items-start gap-3">
      <TextField field="ip" label={t("公网 IP", "Public IP")} value={value.ip} onValue={ip => change({ ip })} />
      <TextField field="publicPort" label={t("公网端口", "Public port")} value={value.port} onValue={port => change({ port })}
        inputMode="numeric" error={invalid ? t("端口无效。", "Invalid port.") : undefined} />
    </div>
    <Toggle label={t("允许回拨直连", "Allow reverse direct connection")} checked={value.reverse} onChange={reverse => change({ reverse })} />
    <div className="flex gap-2">
      <Button disabled={!dirty || pending || !!invalid} onClick={async () => {
        if (await run({ kind: "setEndpoint", data: { ...value, port } })) clear()
      }}>{t("保存直连设置", "Save connection settings")}</Button>
      {data.port && <Button variant="outline" disabled={pending} onClick={async () => {
        if (await run({ kind: "clearEndpoint" })) clear()
      }}>{t("清除地址", "Clear address")}</Button>}
    </div>
  </Card>
}

export function Apps({ data }: { data: HostApplications }) {
  const { run, t, confirm, pending } = useDesktop()
  const { value, change, clear, dirty } = useDraft({ mode: data.mode, only: data.only })
  const busy = pending || data.busy
  const { revision } = data
  return <Card title={t("远程应用", "Remote applications")} hint={t(
    "已通过同账号无人值守验证的设备可选择打开的窗口。以下范围适用于其他个人连接。启用仅应用连接将断开现有个人连接。",
    "Verified unattended devices on your account can choose open windows. This scope applies to other personal connections. Application-only mode disconnects existing personal sessions.")}>
    <Select field="mode" label={t("可列出的应用", "Published applications")} value={value.mode} disabled={busy} onChange={mode => change({ mode: mode as ApplicationMode })}>
      <option value="off">{t("关闭", "Off")}</option><option value="openWindows">{t("已打开的应用", "Open windows")}</option>
      <option value="registered">{t("仅已登记", "Registered only")}</option>
    </Select>
    <Toggle label={t("仅允许应用连接", "Applications only")} checked={value.only} disabled={busy} onChange={only => change({ only })} />
    <div className="flex gap-2">
      <Button disabled={busy || !dirty} onClick={async () => {
        if (await run({ kind: "changeApplications", data: { revision, step: "save", ...value } })) clear()
      }}>{t("保存范围", "Save scope")}</Button>
      {data.canRegister && <Button disabled={busy} variant="outline" onClick={() => void run({ kind: "changeApplications", data: { revision, step: "register" } })}>{t("登记应用", "Register app")}</Button>}
    </div>
    {data.notice && <p className="hint" role="status">{data.notice}</p>}
    {data.pending && <div className="space-y-2 rounded-lg bg-surface p-3">
      <strong>{data.pending.name}</strong><p className="hint break-all">{data.pending.detail}</p>
      <div className="flex flex-wrap gap-2">{(["cancel", "approve"] as const).map(step =>
        <Button key={step} disabled={busy} variant={step === "cancel" ? "outline" : "default"} onClick={() =>
          void run({ kind: "changeApplications", data: { revision, step, id: data.pending!.id } })}>
          {step === "cancel" ? t("取消", "Cancel") : t("确认登记并允许启动", "Allow remote launch")}
        </Button>)}</div>
    </div>}
    {data.apps.map(app => <div key={app.id} className="flex items-center justify-between gap-2 border-t pt-3">
      <div>{app.name}<p className="hint break-all">{app.detail}</p></div>
      <Button size="sm" variant="outline" disabled={busy} onClick={async () => {
        if (await confirm(t("移除此应用的登记？", "Remove this registration?"), app.name)) {
          await run({ kind: "changeApplications", data: { revision, step: "remove", id: app.id } })
        }
      }}>{t("移除", "Remove")}</Button>
    </div>)}
  </Card>
}
