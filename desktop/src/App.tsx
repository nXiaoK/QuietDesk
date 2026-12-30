import { useEffect, useLayoutEffect } from "react"
import { ArrowLeft, CircleUserRound, FolderOpen, LoaderCircle, MonitorUp, Network, PanelsTopLeft, RefreshCw, Settings2, Laptop, X } from "lucide-react"
import brand from "@brand/QuietDeskBrand.png"
import { Button } from "@/components/ui/button"
import { Spending } from "@/components/Spending"
import { VisitRequest } from "@/components/VisitRequest"
import { Devices } from "@/components/Devices"
import { WorkspaceContext, useDecisions } from "@/lib/controller"
import { useNavigation } from "@/lib/navigation"
import { DeviceDrawer } from "@/components/DeviceDrawer"
import { Destination } from "@/components/Destination"
import { Sections, sectionFor, type Section } from "@/components/Sections"
import { useWorkspace } from "@/lib/use-workspace"
import { matchesShortcut, type Host } from "@/lib/workspace"

export function App({ host }: { host: Host }) {
  const { state, send: call, pending, message, failure, disconnected, dismiss, t, allowClose, openPage } = useWorkspace(host)
  const { confirm, mark, mayLeave, prompt } = useDecisions(t)
  const view = state?.document?.content
  const leavePage = () => mayLeave(view?.kind === "assistance" && !!view.data.current)
  const { section, page, atRoot, navigate, send, run, back, native } = useNavigation(state, call, leavePage, dismiss)
  useLayoutEffect(() => {
    allowClose.current = async () => !document.querySelector('[role="dialog"]:not([data-incoming-tools])') && await leavePage()
    openPage.current = target => { void native(target) }
  }, [allowClose, leavePage, openPage, native])
  const refresh = () => {
    dismiss()
    if (content?.kind === "lines" && content.data.connected && !disconnected) void run({ kind: "readHub" })
    else void send({ kind: "refresh" })
  }
  const content = state?.document?.content
  const selected = sectionFor(page, section)
  const drawer = content?.kind === "devices"
  const title = content?.kind === "settings" ? (content.data.privacy ? t("会话隐私", "Session privacy") : t("快捷键与系统集成", "Shortcuts and system integration")) :
    content?.kind === "permissions" ? t("权限设置", "Permission settings") :
    content?.kind === "quality" ? t("共享画质与后台运行", "Quality and background operation") :
    content?.kind === "access" ? t("无人值守授权", "Unattended access") :
    content?.kind === "proxy" ? t("出站代理", "Outbound proxy") :
    content?.kind === "mappings" ? t("端口映射", "Port mappings") :
    content?.kind === "history" ? t("统计与诊断", "Statistics and diagnostics") :
    content?.kind === "benchmark" ? t("线路实测", "Route benchmark") :
    content?.kind === "assistance" ? t("临时协助", "Temporary assistance") :
    content?.kind === "account" ? t("账号与安全", "Account and security") :
    content?.kind === "wall" ? t("屏幕墙", "Screen wall") :
    content?.kind === "files" ? t("文件中心", "File center") :
    content?.kind === "relay" ? t("自建中继", "Self-hosted relays") :
    content?.kind === "lines" ? t("流量与节点", "Traffic and relays") :
    content?.kind === "sharing" ? t("本机共享", "Sharing") :
    content?.kind === "identity" ? t("设备 ID 访问", "Device ID access") :
    content?.kind === "updates" ? t("软件更新", "Software updates") : undefined
  const talkSession = state?.platform === "windows" && !disconnected ? state.shortcuts?.talkSession : undefined
  useEffect(() => {
    const talk = host.talk
    if (!talk || !talkSession) return
    let held = false
    const release = () => {
      if (!held) return
      held = false
      void talk(null).catch(() => {})
    }
    const press = (event: KeyboardEvent) => {
      if (event.target instanceof HTMLElement && event.target.hasAttribute("data-recorder")) return
      if (event.key !== "F8" || event.repeat || event.isComposing || held || document.querySelector('[role="dialog"]:not([data-incoming-tools])')) return
      event.preventDefault()
      event.stopImmediatePropagation()
      held = true
      void talk(talkSession).catch(release)
    }
    const up = (event: KeyboardEvent) => { if (event.key === "F8") release() }
    window.addEventListener("keydown", press, true)
    window.addEventListener("keyup", up, true)
    window.addEventListener("blur", release)
    return () => {
      window.removeEventListener("keydown", press, true)
      window.removeEventListener("keyup", up, true)
      window.removeEventListener("blur", release)
      release()
    }
  }, [host, talkSession])

  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.repeat || document.querySelector('[role="dialog"]')) return
      if (state?.shortcuts && matchesShortcut(event, state.shortcuts.files) && state.pages.includes("files")) {
        event.preventDefault()
        void send({ kind: "open", page: "files" })
        return
      }
      const modifier = state?.platform === "mac" ? event.metaKey : event.ctrlKey
      if (modifier && !event.altKey && !event.shiftKey && event.key === ",") {
        event.preventDefault()
        void navigate("settings")
      } else if (event.key === "Escape" && page) {
        event.preventDefault()
        void send({ kind: "dismiss" })
      }
    }
    window.addEventListener("keydown", keyDown)
    return () => {
      window.removeEventListener("keydown", keyDown)
    }
  }, [state, send])

  if (!state || disconnected) return <main className="flex h-dvh flex-col items-center justify-center gap-4">
    <img src={brand} width={58} height={58} alt="QuietDesk" />
    <h1 className="text-xl font-semibold">QuietDesk</h1>
    {prompt}
    {message ? <><p className="hint" role="alert">{message}</p>
      <Button variant="outline" onClick={refresh}><RefreshCw />{t("重试", "Retry")}</Button></> :
      <LoaderCircle className="animate-spin" aria-label={t("正在加载", "Loading")} />}
  </main>

  const nav = {
    devices: [Laptop, t("设备", "Devices")],
    sharing: [MonitorUp, t("本机共享", "Sharing")],
    network: [Network, t("流量与节点", "Traffic and relays")],
    files: [FolderOpen, t("文件中心", "File center")],
    sessions: [PanelsTopLeft, t("会话与工具", "Sessions and tools")],
    settings: [Settings2, t("设置与账号", "Settings and account")],
  } as const
  const item = (id: Section) => {
    const [Icon, title] = nav[id]
    return <button key={id} disabled={pending} className="nav-button" aria-current={selected === id ? "page" : undefined}
      onClick={() => void navigate(id)}>
      <Icon size={17} />{title}
      {id === "sessions" && state.sessions.length > 0 && <span className="ml-auto text-xs tabular-nums">{state.sessions.length}</span>}
      {id === "sharing" && state.sharing.active && <span className="ml-auto size-2 rounded-full bg-emerald-500" aria-label={t("共享中", "Sharing enabled")} />}
    </button>
  }
  return <WorkspaceContext.Provider value={{ state, readDirectory: host.readDirectory, send, run, pending, t, failure, dismiss, confirm, mark }}>
  <div className="flex h-dvh">
    <aside className="flex w-48 shrink-0 flex-col overflow-y-auto border-r bg-surface p-3 lg:w-55">
      <div className="mb-6 flex items-center gap-2.5 px-2 pt-2 text-[17px] font-semibold tracking-tight">
        <img src={brand} width={29} height={29} alt="" />QuietDesk
      </div>
      <nav className="flex flex-1 flex-col gap-1" aria-label={t("工作台", "Workspace")}>
        {item("devices")}
        {state.pages.includes("sharing") && item("sharing")}
        {state.pages.includes("lines") && item("network")}
        {state.pages.includes("files") && item("files")}
        {item("sessions")}
        <div className="mt-auto pt-5">{item("settings")}</div>
      </nav>
      <div className="mt-3 flex items-center gap-2.5 border-t px-2.5 py-3">
        <CircleUserRound size={23} className="text-muted-foreground" />
        <div className="min-w-0">
          <p className="truncate text-[13px] font-medium" dir="auto">{state.account || (state.signedIn ? t("已登录", "Signed in") : t("未登录", "Signed out"))}</p>
          <p className="truncate text-xs text-muted-foreground" dir="auto">{state.computer}</p>
        </div>
      </div>
    </aside>
    <main className="flex min-w-0 flex-1 flex-col">
      <header className="flex min-h-16 shrink-0 items-center gap-2 border-b px-5 lg:px-8">
        {page && !atRoot && !drawer && <button className="icon-button" disabled={pending} aria-label={t("返回", "Back")} onClick={() => void back()}><ArrowLeft size={18} /></button>}
        <h1 className="mr-auto min-w-0 truncate text-[17px] font-semibold">{title ?? nav[selected][1]}</h1>
        <button className="icon-button" aria-label={t("刷新", "Refresh")} title={t("刷新", "Refresh")} disabled={pending || (content?.kind === "lines" && content.data.loading && !disconnected)} onClick={refresh}>
          <RefreshCw size={16} className={pending ? "animate-spin" : ""} />
        </button>
      </header>
      <VisitRequest />
      {!!state.sharing.viewers?.length && page !== "sharing" && <div role="status" className="flex items-center gap-3 border-b bg-selected px-5 py-2 text-sm">
        <MonitorUp size={17} className="shrink-0 text-primary" />
        <span className="shrink-0 font-medium">{t("本机共享", "Sharing")} · {state.sharing.viewers.length}</span>
        <span className="min-w-0 flex-1 truncate" title={state.sharing.viewers.join("\n")}>{state.sharing.viewers.join(" / ")}</span>
        <Button size="sm" variant="outline" disabled={pending || state.busy} onClick={() => void send({ kind: "open", page: "sharing" })}>
          {t("管理来访设备", "Manage viewers")}
        </Button>
      </div>}
      {state.notice && <div role={state.notice.source === "updates" ? "status" : "alert"} className="flex items-center gap-3 border-b bg-surface px-5 py-2">
        <span className="max-h-32 min-w-0 flex-1 overflow-auto text-[13px] select-text whitespace-pre-line wrap-anywhere">{state.notice.text}</span>
        {state.notice.source === "updates" && state.pages.includes("updates") &&
          <Button size="sm" variant="outline" disabled={pending} onClick={() => void send({ kind: "open", page: "updates" })}>{t("查看更新", "View update")}</Button>}
        <button className="icon-button" disabled={pending} onClick={() => state.notice && void send({ kind: "dismissNotice", id: state.notice.id })}
          aria-label={t("关闭通知", "Dismiss notice")}><X size={16} /></button>
      </div>}
      {message && <div role="alert" className="flex items-center justify-between gap-3 border-b bg-surface px-5 py-2 text-destructive">
        {message}<button className="icon-button" onClick={dismiss} aria-label={t("关闭", "Close")}><X size={16}/></button>
      </div>}
      <div className="min-h-0 flex-1 overflow-auto">
        {content && content.kind !== "launcher" && !drawer ? <Destination /> :
          section === "devices" || drawer || page === "newConnection" || page === "byId" ? <Devices state={state} t={t} send={send} pending={pending} /> :
          <Sections section={section} />}
      </div>
    </main>
  </div>
  {state.document?.spending && <Spending key={state.document.spending.id} quote={state.document.spending} />}
  {drawer && <DeviceDrawer device={content.data.card} back={back} />}
  {prompt}
  </WorkspaceContext.Provider>
}
