import { useState } from "react"
import { AlertTriangle, ChevronRight, MonitorUp, Settings2, Unplug, UserRound } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { HostState, LiveVisitor, ViewerStep } from "@/lib/rpc"
import type { Page } from "@/lib/workspace"
import { portNumber } from "@/lib/target"
import { Button } from "./ui/button"
import { Switch } from "./ui/switch"
import { Card, Select, TextField, Toggle } from "./Controls"
import { Apps, Invitations, PublicEndpoint, Trusted } from "./SharingControls"
import { LocalPairing } from "./VisitRequest"
import { DeviceId } from "./Identity"
import { IncomingTools } from "./IncomingTools"

function Viewers({ data }: { data: HostState }) {
  const { t, pending, run, confirm } = useDesktop()
  const expectedOwner = data.visitors.find(item => item.controls)?.id
  const perform = async (item: LiveVisitor, step: ViewerStep) => {
    const label = step === "disconnect" ? t("断开此设备？", "Disconnect this device?") :
      step === "withdraw" ? t("收回键鼠控制？", "Revoke input?") : step === "grant" ? t("允许此设备控制键鼠？", "Grant input to this device?") : ""
    if (label && !await confirm(label, item.name)) return
    await run({ kind: "changeViewer", data: { step, id: item.id, expectedOwner } })
  }
  return <Card title={t("当前来访", "Current visitors") + " · " + data.visitors.length}>
    {data.visitors.map(item => <div key={item.id} className="flex flex-wrap items-center gap-2 border-t pt-3">
      <span className="symbol"><UserRound size={18} /></span>
      <div className="min-w-36 flex-1">
        <strong dir="auto" className="block truncate">{item.name}</strong>
        <p className="hint">{item.status}</p>
      </div>
      {item.tools && <Button size="sm" variant="outline" disabled={pending} onClick={() => void perform(item, "tools")}>{t("会话工具", "Session tools")}</Button>}
      {item.display && <Button size="sm" variant="outline" disabled={pending} onClick={() => void perform(item, "display")}>{t("匹配或恢复显示", "Match or restore display")}</Button>}
      {item.note && <Button size="sm" variant="outline" disabled={pending} onClick={() => void perform(item, "note")}>{t("会后留言", "Session note")}</Button>}
      <Button size="sm" variant="outline" disabled={pending || !item.canChange} onClick={() => void perform(item, item.controls ? "withdraw" : "grant")}>
        {item.controls ? t("收回控制", "Revoke control") : t("允许控制", "Grant control")}
      </Button>
      <Button size="sm" variant="ghost" disabled={pending} className="text-destructive" onClick={() => void perform(item, "disconnect")}><Unplug />{t("断开", "Disconnect")}</Button>
    </div>)}
  </Card>
}

function SettingsLinks() {
  const { state, send, t, pending } = useDesktop()
  const link = (page: Page, label: string) => state.pages.includes(page) && <button
    onClick={() => void send({ kind: "open", page })} disabled={pending} className="item w-full text-left hover:bg-surface">
    <span className="min-w-0 flex-1">{label}</span><ChevronRight size={16} />
  </button>
  return <div className="panel divide-y empty:hidden">
    {link("identity", t("设备 ID 访问与名单", "Device ID policy and lists"))}
    {link("access", t("无人值守授权", "Unattended access"))}
    {link("quality", t("共享画质与后台运行", "Quality and background operation"))}
    {link("permissions", t("权限自检", "Check permissions"))}
  </div>
}

export function Sharing({ data }: { data: HostState }) {
  const { state, t, pending, run, send, confirm } = useDesktop()
  const [expanded, setExpanded] = useState(false)
  const { active, working, capture, control } = state.sharing
  const { value, dirty, change, clear } = useDraft({ ...data.settings, port: String(data.settings.port) })
  const port = portNumber(value.port)
  const missing = capture === false ? "screenRecording" : data.settings.control && control === false ? "accessibility" : undefined
  const start = async (enable: boolean) => {
    if (!port) { setExpanded(true); return }
    if (enable && data.passwordNeeded) {
      await send({ kind: "open", page: "access" })
      return
    }
    if (await run({ kind: "configureHost", data: { settings: { ...value, port }, start: enable } })) clear()
  }
  const stop = async () => {
    if (await confirm(data.presenting ? t("结束演示？", "End presentation?") : t("停止共享？", "Stop sharing?"),
      t("所有连接本机的远程会话将结束。", "All remote sessions connected to this computer will end."))) await run({ kind: "endHost" })
  }
  return <div className="page">
    {missing && <div role="alert" className="flex items-center gap-3 rounded-lg border border-amber-600/40 bg-amber-500/10 p-3">
      <AlertTriangle size={18} className="text-amber-600" />
      <p className="flex-1">{missing === "screenRecording" ? t("屏幕录制未生效，无法传送画面。", "Screen recording is inactive. Video cannot start.") :
        t("辅助功能未生效，来访者目前只能观看。", "Accessibility is inactive. Visitors can only view.")}</p>
      <Button variant="outline" size="sm" disabled={pending} onClick={() => void run({ kind: "checkPermission", data: { action: missing } })}>{t("打开系统设置", "System Settings")}</Button>
      <Button variant="ghost" size="sm" disabled={pending} onClick={() => void run({ kind: "checkPermission", data: { action: "recheck" } })}>{t("重新检测", "Check again")}</Button>
    </div>}
    <section className="panel">
      <div className={"flex items-center gap-4 p-5 " + (active ? "bg-emerald-500/10" : "bg-surface")}>
        <div className={"grid size-12 shrink-0 place-items-center rounded-xl " + (active ? "bg-online text-background" : "bg-background text-muted-foreground")}><MonitorUp /></div>
        <div className="min-w-0 flex-1">
          <h2 className="truncate text-lg font-semibold">{state.computer} · {data.presenting ? t("演示中", "Presenting") : active ? t("共享中", "Sharing") :
            working ? t("正在准备", "Preparing") : t("未共享", "Not sharing")}</h2>
          <p className="hint mt-1 break-words">{data.status}</p>
          {data.passwordNeeded && <p className="hint mt-1">{t("开启前需要设置六位无人值守密码。", "Set a six-digit PIN before sharing.")}</p>}
        </div>
        <button className="icon-button" onClick={() => setExpanded(!expanded)} aria-expanded={expanded} aria-label={t("共享选项", "Sharing options")}><Settings2 size={18} /></button>
        <Switch className="mx-2 scale-150" aria-label={data.canStop ? t("停止共享", "Stop sharing") : t("开启共享", "Start sharing")}
          checked={active || data.presenting} disabled={pending || (!data.canStop && capture === false)}
          onCheckedChange={() => void (data.canStop ? stop() : start(true))} />
      </div>
      {data.alert && <p role="alert" className="border-t p-4 text-destructive">{data.alert}</p>}
      {data.presenting && <p className="border-t p-4">{t("听众", "Audience")} · {data.audience} / {data.maximum}</p>}
      {data.lockArmed && <div className="item border-t"><span className="flex-1">{t("已设置下次断开后锁屏", "Lock on next disconnect is armed")}</span>
        <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "clearLock" })}>{t("取消锁屏", "Cancel lock")}</Button></div>}
      {expanded && <div className="space-y-4 border-t p-5">
        <div className="grid items-start gap-4 md:grid-cols-2">
          <TextField field="port" label={t("监听端口", "Listening port")} value={value.port} disabled={data.locked || pending} inputMode="numeric"
            onValue={port => change({ port })} error={!port ? t("端口范围为 1–65535。", "Use a port from 1 to 65535.") : undefined} />
          {value.bind != null && <TextField field="bind" label={t("监听地址", "Listen address")} value={value.bind}
            disabled={data.locked || pending} onValue={bind => change({ bind })} placeholder="0.0.0.0" />}
          {!!data.displays.length && <Select label={t("共享显示器", "Display")} field="display" value={value.display ?? ""}
            onChange={display => change({ display })} disabled={pending || data.changingDisplay}>
            {value.display == null && <option value="" disabled>{t("请选择显示器", "Select display")}</option>}
            {data.displays.map(screen => <option value={screen.id} key={screen.id}>{screen.name}</option>)}
          </Select>}
        </div>
        <Toggle label={state.platform === "mac" ? t("允许远端操作键鼠与自动解锁", "Allow remote input and automatic unlock") :
          t("允许远端操作键鼠", "Allow remote input")} checked={value.control} onChange={control => change({ control })} />
        {value.sessionMic != null && <Toggle label={t("允许请求会话麦克风", "Allow microphone requests")}
          hint={t("每次使用前都需要你单独批准。", "Each use requires separate approval.")} checked={value.sessionMic}
          disabled={data.locked || pending} onChange={sessionMic => change({ sessionMic })} />}
        {value.lockNext != null && <Toggle label={t("下次会话结束后锁屏", "Lock after the next session")} checked={value.lockNext}
          disabled={data.locked} onChange={lockNext => change({ lockNext })} />}
        <Button disabled={!port || !dirty || pending || working} onClick={() => void start(false)}>{t("应用共享设置", "Apply sharing settings")}</Button>
      </div>}
    </section>
    {!!data.visitors.length && <Viewers data={data} />}
    <div className="grid items-start gap-4 lg:grid-cols-2">
      {data.badge && <section className="panel p-5"><DeviceId badge={data.badge} /></section>}
      {data.desktopShare ? <LocalPairing data={data} /> : !data.badge &&
        <Card title={t("共享方式", "Sharing method")} hint={t("使用本地地址和配对码连接。", "Connect with your local address and pairing code.")}>
          {!state.signedIn && <Button variant="outline" disabled={pending} onClick={() => void send({ kind: "open", page: "account" })}>{t("登录账号", "Sign in")}</Button>}
        </Card>}
      <Invitations data={data} />
    </div>
    <SettingsLinks />
    {data.canPresent && !data.presenting && <Card title={t("屏幕演示", "Present screen")} hint={t("由主持人逐人批准加入。", "The presenter approves each participant.")}>
      <div className="flex flex-wrap gap-2">{data.displays.map(display => <Button key={display.id} variant="outline" disabled={pending} onClick={async () => {
        if (await confirm(t("开始演示此显示器？", "Present this display?"), display.name)) await run({ kind: "presentScreen", data: { id: display.id } })
      }}>{display.name}</Button>)}</div>
    </Card>}
    {!data.desktopShare && <details className="space-y-4" open={data.applications?.pending != null || undefined}>
      <summary className="cursor-pointer font-medium">{t("受信任设备与高级共享", "Trusted devices and advanced sharing")}</summary>
      <Trusted data={data} />
      {data.endpoint && <PublicEndpoint data={data.endpoint} />}
      {data.applications ? <Apps data={data.applications} /> : state.platform === "mac" &&
        <p className="hint">{t("远程应用需要 macOS 14.2 或更新版本。", "Remote applications require macOS 14.2 or later.")}</p>}
    </details>}
    {data.tools && <IncomingTools data={data.tools} back={() => send({ kind: "dismiss" })} />}
  </div>
}
