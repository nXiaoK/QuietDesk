import { FolderOpen, Monitor } from "lucide-react"
import type { MacPreferences, PCPreferences, SettingsState, UpdateState, UpdateStep } from "@/lib/rpc"
import { useDesktop, useDraft } from "@/lib/controller"
import { Card, Select, Toggle } from "./Controls"
import { Button } from "./ui/button"
import { ShortcutRecorder } from "./ShortcutRecorder"
import { SessionPrivacy } from "./SessionPrivacy"

function MacSettings({ data }: { data: MacPreferences }) {
  const { t, run, pending } = useDesktop()
  const { value, change, dirty, clear } = useDraft(data)
  return <Card title={t("远程会话", "Remote sessions")}>
    <div className="grid gap-4 md:grid-cols-2">
      <Select field="scaling" label={t("画面缩放", "Scaling")} value={value.scaling} onChange={scaling => change({ scaling })}>
        <option value="fitWindow">{t("适应窗口", "Fit window")}</option>
        <option value="original1To1">{t("原始比例 1:1", "Actual size 1:1")}</option>
      </Select>
      {value.strategy != null && <Select field="strategy" label={t("默认连接策略", "Default route")} value={value.strategy} onChange={strategy => change({ strategy })}>
        <option value="automatic">{t("自动（直连优先）", "Automatic, direct first")}</option>
        <option value="direct">{t("仅直连", "Direct only")}</option>
        <option value="relay">{t("仅中继", "Relay only")}</option>
      </Select>}
    </div>
    <Toggle label={t("窗口大小跟随画面", "Fit window to video")} checked={value.resize} onChange={resize => change({ resize })} />
    <Toggle label={t("低延迟光标", "Low latency cursor")} checked={value.cursor} onChange={cursor => change({ cursor })} />
    <Toggle label={t("播放远端声音", "Play remote audio")} checked={value.audio} onChange={audio => change({ audio })} />
    <Toggle label={t("空闲时自动暂停", "Pause when idle")} checked={value.idle} onChange={idle => change({ idle })} />
    <Button disabled={!dirty || pending} onClick={async () => { if (await run({ kind: "saveMacPreferences", data: value })) clear() }}>{t("保存设置", "Save settings")}</Button>
  </Card>
}

function PCSettings({ data, qualities }: { data: PCPreferences; qualities: string[] }) {
  const { t, run, pending } = useDesktop()
  const { value, change, dirty, clear } = useDraft(data)
  return <Card title={t("远程会话", "Remote sessions")}>
    <Select field="quality" label={t("默认画质", "Default quality")} value={value.quality} onChange={quality => change({ quality: Number(quality) })}>
      {qualities.map((label, index) => <option key={label} value={index}>{label}</option>)}
    </Select>
    <Toggle label={t("控制 Mac 时将左 Ctrl 映射为 Command", "Use left Ctrl as Command when controlling a Mac")}
      hint={value.controlAsCommand ? "Left Ctrl = ⌘ · Right Ctrl = Ctrl" : "Ctrl = Ctrl · Alt = ⌥ · Win = ⌘"} checked={value.controlAsCommand} onChange={controlAsCommand => change({ controlAsCommand })} />
    <Toggle label={t("从 Mac 控制时将左 Command 映射为 Ctrl", "Use left Command as Ctrl when controlled from a Mac")}
      hint={value.commandAsControl ? "Left ⌘ = Ctrl · Right ⌘ = Win" : "Ctrl = Ctrl · ⌥ = Alt · ⌘ = Win"} checked={value.commandAsControl} onChange={commandAsControl => change({ commandAsControl })} />
    <Toggle label={t("优先局域网直连", "Prefer LAN connections")} checked={value.preferLan} onChange={preferLan => change({ preferLan })} />
    <Toggle label={t("共享时启用防窥模式", "Privacy curtain while sharing")} checked={value.curtain} onChange={curtain => change({ curtain })} />
    <Button disabled={!dirty || pending} onClick={async () => { if (await run({ kind: "savePcPreferences", data: value })) clear() }}>{t("保存设置", "Save settings")}</Button>
  </Card>
}

export function Settings({ data }: { data: SettingsState }) {
  const { t, state, send, run, pending } = useDesktop()
  if (data.privacy) return <SessionPrivacy data={data.privacy} />
  return <div className="page">
    <Card title={t("系统集成", "System integration")} hint={"QuietDesk " + state.version + " (" + state.build + ") · " + state.computer}>
      {data.language != null && <Select field="language" label={t("语言", "Language")} value={data.language} disabled={pending}
        onChange={id => void run({ kind: "setLanguage", data: { id } })}>
        <option value="">{t("跟随系统", "System")}</option><option value="zh-CN">简体中文</option><option value="en">English</option>
      </Select>}
      <div className="flex flex-wrap gap-2">
        <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "openReceivedFiles" })}><FolderOpen />{t("打开接收文件夹", "Open received files")}</Button>
        {state.pages.includes("quality") && <Button variant="outline" disabled={pending} onClick={() => void send({ kind: "open", page: "quality" })}>
          <Monitor />{t("共享画质与后台运行", "Quality and background operation")}</Button>}
      </div>
    </Card>
    {!!data.sessions.length && <Card title={t("会话键盘、隐私与解锁", "Session keyboard, privacy and unlock")}>
      <div className="flex flex-wrap gap-2">{data.sessions.map(session =>
        <Button key={session.id} variant="outline" disabled={pending} onClick={() => void run({ kind: "inspectPrivacy", data: { id: session.id } })}>{session.name}</Button>)}</div>
    </Card>}
    {data.mac && <MacSettings data={data.mac} />}
    {data.pc && <PCSettings data={data.pc} qualities={data.qualities} />}
    <ShortcutRecorder data={data} />
  </div>
}

export function Updates({ data }: { data: UpdateState }) {
  const { t, run, state, pending, confirm } = useDesktop()
  const { value, change, dirty, clear } = useDraft(data.automatic)
  const labels: Record<UpdateStep, string> = {
    useBeta: t("加入测试渠道", "Join beta"), useStable: t("切回稳定渠道", "Switch to stable"),
    check: t("重新检查", "Check again"), cancel: t("取消更新", "Cancel update"), openRelease: t("发布页", "Release page"),
    skip: t("跳过此版本", "Skip version"), later: t("稍后", "Later"), reveal: t("在访达中显示", "Show in Finder"),
    download: t("仅下载", "Download only"), install: t("安装并重启", "Install and restart"), apply: data.primary || t("更新", "Update"),
  }
  const channelStep = data.channel === "stable" ? "useBeta" : data.channel === "beta" ? "useStable" : undefined
  async function perform(step: UpdateStep) {
    if (step === "useBeta" && !await confirm(t("加入测试渠道？", "Join the beta channel?"),
      t("测试版可能不稳定，已有的自动更新设置也会应用到测试版。切回稳定渠道不会自动降级。",
        "Beta releases may be unstable. Your automatic update settings will also apply to beta releases. Switching back to stable will not downgrade the app."),
      t("确认加入", "Join beta"))) return
    if (data.restarts && (step === "apply" || step === "install") && !await confirm(t("安装并重启 QuietDesk？", "Install and restart QuietDesk?"),
      data.connected ? t("这将断开当前共享连接，请先保存工作。", "The active sharing session will disconnect. Save your work first.") :
        t("请先保存正在进行的工作。", "Save your work first."))) return
    await run({ kind: "updateApp", data: { step, target: data.target } })
  }
  return <div className="page">
    <Card title={"QuietDesk " + (data.version ?? state.version)} hint={t("当前版本", "Current version") + " " + state.version + " (" + state.build + ")"}>
      <div className="max-h-80 select-text overflow-auto whitespace-pre-wrap wrap-anywhere">{data.details}</div>
      <div className="flex flex-wrap gap-2">{data.steps.filter(step => step !== "useBeta" && step !== "useStable").map(step =>
        <Button key={step} disabled={pending} variant={["install", "apply", "check"].includes(step) ? "default" : "outline"}
          onClick={() => void perform(step)}>{labels[step]}</Button>)}</div>
    </Card>
    {channelStep && <Card title={t("更新渠道", "Update channel")}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <span>{data.channel === "stable" ? t("稳定版", "Stable") : t("测试版", "Beta")}</span>
        <Button variant="outline" disabled={pending || !data.steps.includes(channelStep)}
          onClick={() => void perform(channelStep)}>{labels[channelStep]}</Button>
      </div>
      {data.channel === "beta" && <p className="text-sm text-muted-foreground">{t("切回稳定渠道后，将等待更高版本的稳定版。", "After switching back, you’ll receive the next stable release newer than your installed version.")}</p>}
    </Card>}
    <Card title={t("自动更新", "Automatic updates")}>
      <Toggle label={t("自动检查更新", "Check automatically")} checked={value.check}
        onChange={check => change(check ? { check } : { check, install: false })} />
      <Toggle label={t("非远程控制时自动更新", "Install while idle")} checked={value.install}
        onChange={install => change(install ? { install, check: true } : { install })} />
      <Button disabled={pending || !dirty} onClick={async () => { if (await run({ kind: "setAutoUpdate", data: value })) clear() }}>{t("保存", "Save")}</Button>
    </Card>
  </div>
}
