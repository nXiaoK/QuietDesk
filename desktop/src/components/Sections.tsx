import type { ReactNode } from "react"
import {
  Cable, ChevronRight, CircleUserRound, Clipboard, ExternalLink, Gauge, HardDrive, Keyboard,
  Grid2X2, HandHelping, History, Monitor, Radio, RefreshCw, Route, Settings2, Unplug, type LucideIcon,
} from "lucide-react"
import { Button } from "@/components/ui/button"
import { Switch } from "@/components/ui/switch"
import type { Page, Preference } from "@/lib/workspace"
import { useDesktop } from "@/lib/controller"

export type Section = "devices" | "sharing" | "network" | "files" | "sessions" | "settings"

export function sectionFor(page: Page | undefined, origin: Section): Section {
  switch (page) {
    case "relay": return origin === "settings" ? origin : "network"
    case "lines": case "benchmark": return "network"
    case "history": case "wall": return "sessions"
    case "sharing": case "access": case "identity": case "permissions": return "sharing"
    case "quality": return origin === "sharing" ? origin : "settings"
    case "mappings": case "proxy": case "updates": case "settings": case "assistance": case "account": return "settings"
    case "devices": case "byId": case "newConnection": return "devices"
    case "files": return "files"
    default: return origin
  }
}

function Row({ icon: Icon, title, subtitle, children, onOpen, disabled }: {
  icon: LucideIcon; title: string; subtitle?: string; children?: ReactNode; onOpen?: () => void; disabled?: boolean
}) {
  const label = <>
    <span className="symbol"><Icon size={18} /></span>
    <span className="min-w-0 flex-1">
      <span dir="auto" className="block truncate font-medium" title={title}>{title}</span>
      {subtitle && <span dir="auto" className="hint block wrap-anywhere">{subtitle}</span>}
    </span>
  </>
  if (onOpen) return <button type="button" aria-label={title} disabled={disabled} onClick={onOpen}
    className="item w-full text-left transition-colors hover:bg-surface focus-visible:outline-offset-[-2px] disabled:opacity-60">
    {label}<ChevronRight size={16} className="text-muted-foreground" />
  </button>
  return <div className="item select-text">{label}{children}</div>
}

export function Sections({ section }: { section: Section }) {
  const { state, send, pending, t, confirm } = useDesktop()
  const available = (page: Page) => state.pages.includes(page)
  const open = (page: Page) => void send({ kind: "open", page })
  const link = (page: Page, icon: LucideIcon, title: string, subtitle?: string) => available(page) &&
    <Row icon={icon} title={title} subtitle={subtitle} disabled={pending || state.busy} onOpen={() => open(page)} />
  const { preferences, signedIn } = state
  const labels: Record<Preference, [string, string]> = {
    autoReconnect: [t("自动重连", "Auto-reconnect"), t("连接意外中断后尝试恢复。", "Try to resume interrupted sessions.")],
    mediaTcpOnly: [t("媒体仅使用 TCP", "Use TCP only for media"), t("新会话不尝试 UDP 传输。", "Skip UDP transport for new sessions.")],
    defaultViewOnly: [t("默认仅观看", "Start in view-only mode"), t("连接时不发送键鼠输入。", "Keep input off when opening a session.")],
    diagnostics: [t("连接诊断报告", "Connection diagnostics"), t("显示连接诊断弹窗。", "Show connection diagnostic reports.")],
    networkHud: [t("显示网络状态", "Network overlay"), t("在远程画面上显示网络指标。", "Show network metrics over the remote desktop.")],
    clipboard: [t("剪贴板同步", "Clipboard sync"), t("按会话权限与对端同步剪贴板。", "Sync the clipboard when the session permits.")],
    systemShortcuts: [t("转发系统快捷键", "Forward system shortcuts"), t("控制期间把系统组合键发给远端。", "Send system key combinations to the remote device while controlling it.")],
    capsLock: [t("Caps Lock 同步", "Sync Caps Lock"), t("同步大小写锁定状态。", "Synchronize the Caps Lock state.")],
  }
  const access = (ready: boolean) => ready ? t("已生效", "Active") : t("未生效", "Inactive")
  return <div className="page">
    {section === "sessions" && <>
      {state.sessions.length ? <section className="panel divide-y">
        {state.sessions.map(session => <Row key={session.id} icon={Monitor} title={session.title} subtitle={session.status ?? undefined}>
          <Button size="sm" variant="outline" disabled={pending} onClick={() => void send({ kind: "focusSession", id: session.id })}>{t("显示窗口", "Show window")}<ExternalLink /></Button>
          <Button size="sm" variant="ghost" className="text-destructive" disabled={pending}
            onClick={async () => {
              if (await confirm(t("结束会话？", "End session?"), session.title)) await send({ kind: "endSession", id: session.id })
            }}>
            <Unplug />{t("断开", "Disconnect")}
          </Button>
        </Row>)}
      </section> : <div className="panel flex flex-col items-center gap-2 py-14">
        <Monitor className="mb-2 text-muted-foreground" />
        <strong>{t("暂无远程会话", "No remote sessions")}</strong>
        <p className="hint">{t("从设备列表连接后，可在这里切换会话。", "Connect to a device to switch sessions here.")}</p>
      </div>}
      <section className="panel divide-y empty:hidden">
        {link("wall", Grid2X2, t("屏幕墙", "Screen wall"))}
        {link("history", History, t("统计与诊断", "Statistics and diagnostics"))}
      </section>
    </>}
    {section === "settings" && <>
      {available("account") && <section className="panel divide-y">
        <Row icon={CircleUserRound} title={state.account || (signedIn ? t("已登录", "Signed in") : t("未登录", "Signed out"))}
          subtitle={state.computer}>
          <Button disabled={pending || state.busy} onClick={() => open("account")}>{signedIn ? t("账号与安全", "Account and security") : t("登录账号", "Sign in")}<ChevronRight /></Button>
        </Row>
      </section>}
      <section className="panel divide-y empty:hidden">
        {link("settings", Keyboard, t("快捷键与系统集成", "Shortcuts and system integration"), t("录制快捷键，管理键盘、画质与隐私。", "Record shortcuts and manage keyboard, video and privacy settings."))}
        {link("quality", Monitor, t("共享画质与后台运行", "Quality and background operation"))}
        {link("assistance", HandHelping, t("临时协助", "Temporary assistance"))}
        {link("mappings", Cable, t("端口映射", "Port mappings"))}
        {link("proxy", Route, t("出站代理", "Outbound proxy"))}
      </section>
      {!!preferences.length && <section>
        <h2 className="subhead">{t("连接偏好", "Connection preferences")}</h2>
        <div className="panel divide-y">
          {preferences.map(({ key, value, effective }) => <Row key={key}
            icon={key === "clipboard" ? Clipboard : key === "capsLock" || key === "systemShortcuts" ? Keyboard : key === "networkHud" ? Gauge : Settings2}
            title={labels[key][0]} subtitle={value && effective != null ? access(effective) : labels[key][1]}>
            <Switch aria-label={labels[key][0]} checked={value} disabled={pending || state.busy}
              onCheckedChange={next => void send({ kind: "setPreference", key, value: next })} />
          </Row>)}
        </div>
      </section>}
      <section className="panel divide-y">
        <Row icon={HardDrive} title="QuietDesk" subtitle={state.version + " (" + state.build + ") · " + ({ mac: "macOS", windows: "Windows", linux: "Linux" })[state.platform]} />
        {link("updates", RefreshCw, t("检查更新", "Check for updates"))}
      </section>
      {!signedIn && available("relay") && <details className="panel">
        <summary className="cursor-pointer px-5 py-4 font-medium">{t("高级网络设置", "Advanced network settings")}</summary>
        {link("relay", Radio, t("离线手动中继", "Manual relay"))}
      </details>}
    </>}
  </div>
}
