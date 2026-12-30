import { ExternalLink, RefreshCw, ShieldCheck, ShieldAlert } from "lucide-react"
import type { AccessState, PermissionAction, PermissionState, QualityState } from "@/lib/rpc"
import { useDesktop, useDraft } from "@/lib/controller"
import { Button } from "./ui/button"
import { Card, Select, TextField, Toggle } from "./Controls"

export function Permissions({ data }: { data: PermissionState }) {
  const { run, pending, t } = useDesktop()
  const open = (action: PermissionAction) => void run({ kind: "checkPermission", data: { action } })
  const row = (label: string, detail: string, action: PermissionAction, effective: boolean) =>
    <div className="flex items-center gap-3 border-t pt-4">
      {effective ? <ShieldCheck className="text-online" /> : <ShieldAlert className="text-amber-600" />}
      <div className="min-w-0 flex-1">
        <h3 className="font-medium">{label} · {effective ? t("已生效", "Active") : t("未生效", "Inactive")}</h3>
        <p className="hint mt-1">{detail}</p>
      </div>
      <Button variant="outline" size="sm" disabled={pending} onClick={() => open(action)}>{t("打开系统设置", "System Settings")}<ExternalLink /></Button>
    </div>
  const retryCaps = data.capsEnabled && !data.capsRunning && data.accessibility && data.monitoring
  return <div className="page">
    <Card title={t("权限自检", "Check permissions")}
      hint={t("显示实际生效状态。修改系统设置后返回这里重新检测，仍未生效时请完全退出并重开应用。",
        "These are the effective permissions. Return here after changing System Settings and check again. Quit and reopen the app if necessary.")}
      extra={<Button onClick={() => open("recheck")} disabled={pending}><RefreshCw />{retryCaps ? t("重新检测并重试监听", "Retry listener") : t("重新检测", "Check again")}</Button>}>
      {row(t("屏幕录制", "Screen recording"),
        t("用于本机传送画面。授权后还需手动开启共享。", "Allows this Mac to send video. Start sharing separately after granting access."), "screenRecording", data.capture)}
      {row(t("辅助功能", "Accessibility"),
        t("被控端需要它才能接受键鼠输入。控制端需要它来监听键盘。", "The host needs it for remote input. The viewer needs it to listen for keyboard events."), "accessibility", data.accessibility)}
      {row(t("输入监控", "Input monitoring"),
        t("用于转发 Caps Lock 和系统快捷键。授权仅对本机生效。", "Used for Caps Lock and system shortcuts. Access applies to this computer."), "inputMonitoring", data.monitoring)}
    </Card>
    <Card title={t("控制状态", "Control status")}>
      <p>{!data.capture ? t("屏幕录制未生效，无法传送画面。", "Screen recording is unavailable. Video cannot start.") :
        !data.allowsControl ? t("已设置为仅允许观看。", "Sharing is limited to viewing.") :
          !data.accessibility ? t("目前仅允许观看。请在被控端启用辅助功能。", "View only. Enable accessibility on the host for control.") :
            data.active ? t("共享权限已生效，来访者仍需通过验证。", "Sharing permissions are active. Visitors still need verification.") :
              t("共享权限已生效，可以开启共享。", "Permissions are ready. Sharing can be started.")}</p>
      <p>{data.capsEnabled ? data.capsRunning ? t("Caps Lock 监听已就绪。", "The Caps Lock listener is ready.") :
        t("Caps Lock 监听尚未就绪。请检查本机权限并重试监听。", "The Caps Lock listener is inactive. Check local permissions and retry.") :
        t("Caps Lock 转发未开启。", "Caps Lock forwarding is off.")}</p>
      <p className="hint">{t("窗口和全屏下都需先点按远程画面，转发需对端允许控制，安全输入期间暂停。",
        "Click the remote video first, including in full screen. Forwarding requires remote control and pauses during secure input.")}</p>
    </Card>
    {data.location && <Card title={t("当前安装位置", "Installed application")}>
      <p className="select-text wrap-anywhere">{data.location}</p>
      <Button variant="outline" disabled={pending} onClick={() => open("reveal")}>{t("在访达中显示", "Show in Finder")}</Button>
    </Card>}
  </div>
}

export function Quality({ data }: { data: QualityState }) {
  const { pending, run, t, state, confirm } = useDesktop()
  const video = useDraft(data.quality)
  const startup = useDraft(data.background)
  const bg = startup.value
  return <div className="page">
    <Card title={t("新会话默认画质", "Quality for new sessions")}>
      <Select field="preset" label={t("画质预设", "Quality preset")} value={video.value.preset} onChange={preset => video.change({ preset })}>
        {data.presets.map(item => <option value={item.id} key={item.id}>{item.name}</option>)}
      </Select>
      {video.value.preset === "custom" ? <div className="grid gap-3 md:grid-cols-3">
        <Select field="edge" label={t("最长边", "Longest edge")} value={video.value.edge ?? ""} onChange={edge => video.change({ edge: Number(edge) })}>
          {data.edges.map(edge => <option value={edge} key={edge}>{edge === data.nativeEdge ? t("原始分辨率", "Native") : edge + " px"}</option>)}
        </Select>
        <Select field="fps" label={t("帧率上限", "Maximum FPS")} value={video.value.fps ?? ""} onChange={fps => video.change({ fps: Number(fps) })}>
          {data.frameRates.map(fps => <option value={fps} key={fps}>{fps} fps</option>)}
        </Select>
        <Select field="bitrate" label={t("目标码率", "Bitrate")} value={video.value.bitrate ?? ""} onChange={bitrate => video.change({ bitrate: Number(bitrate) })}>
          {data.bitrates.map(rate => <option value={rate} key={rate}>{rate} Mbps</option>)}
        </Select>
      </div> : data.quality.edge != null && <p className="hint">
        {t("当前画质", "Current quality")} · {data.quality.edge === data.nativeEdge ? t("原始分辨率", "Native") : data.quality.edge + " px"}
        {" · "}{data.quality.fps} fps · {data.quality.bitrate} Mbps
      </p>}
      <Button disabled={!video.dirty || pending} onClick={async () => {
        if (await run({ kind: "setQuality", data: video.value })) video.clear()
      }}>{t("保存画质", "Save quality")}</Button>
    </Card>
    {(state.platform !== "linux" || data.editable || data.background.bonjour != null) && <Card title={t("启动与后台", "Startup and background")} hint={data.hint ?? undefined}>
      <Toggle label={t("登录启动", "Launch at login")} checked={bg.login} disabled={!data.editable} onChange={login => startup.change({ login })} />
      {data.needsApproval && <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "manageLoginItems" })}>{t("登录项设置", "Login items")}<ExternalLink /></Button>}
      <Toggle label={t("启动后自动开启本机共享", "Start sharing on launch")} checked={bg.autoShare} onChange={autoShare => startup.change({ autoShare })} />
      {bg.minimize != null && <Toggle label={t("登录启动时最小化", "Minimize at login")} checked={bg.minimize} onChange={minimize => startup.change({ minimize })} />}
      {bg.bonjour != null && <Toggle label={t("允许 Bonjour 局域网发现", "Allow Bonjour discovery")} checked={bg.bonjour} onChange={bonjour => startup.change({ bonjour })} />}
      {bg.lock != null && <Toggle label={t("断开连接时锁屏", "Lock on disconnect")} checked={bg.lock} onChange={lock => startup.change({ lock })} />}
      <Toggle label={t("接通电源时阻止空闲睡眠", "Prevent idle sleep on AC power")} checked={bg.preventSleep} onChange={preventSleep => startup.change({ preventSleep })} />
      <Button disabled={!startup.dirty || pending} onClick={async () => {
        if (state.platform === "linux" && bg.autoShare && !data.background.autoShare &&
          !await confirm(t("启动时开启共享？", "Start sharing on launch?"), t("每次打开工作台会开始监听来访。每位来访者仍需本机批准。", "The workspace will listen for visitors on launch. Each visit still requires your approval."))) return
        if (await run({ kind: "setBackground", data: bg })) startup.clear()
      }}>{t("保存后台设置", "Save background settings")}</Button>
    </Card>}
  </div>
}

function localTime(seconds?: number | null) {
  if (!seconds || seconds < 0 || seconds > 253402300799) return ""
  const local = new Date(seconds * 1000)
  return new Date(local.getTime() - local.getTimezoneOffset() * 60000).toISOString().slice(0, 16)
}

function Pin({ data, boot }: { data: AccessState; boot: boolean }) {
  const { t, confirm, run, pending, state } = useDesktop()
  const expires = !boot && data.canExpire
  const { value, change, clear } = useDraft({ pin: "", confirm: "", expiry: expires ? localTime(data.expiresAt) : "" }, data.key ?? undefined)
  const invalid = !!value.pin && !/^[0-9]{6}$/.test(value.pin)
  const mismatch = !!value.confirm && value.pin !== value.confirm
  const time = value.expiry ? new Date(value.expiry).getTime() : undefined
  const expired = time != null && (!Number.isFinite(time) || time <= Date.now() || localTime(time / 1000) !== value.expiry)
  const busy = !data.key || data.blocked || pending
  const active = boot ? data.boot?.enabled : data.configured
  const title = boot ? t("开机无人值守", "Login window access") : data.expired ? t("授权已到期", "Authorization expired") :
    data.configured ? t("已启用无人值守密码", "Unattended PIN enabled") : t("设置无人值守密码", "Set up unattended access")
  const note = boot ? data.boot?.note : data.note
  const save = async () => {
    if (!data.key || !await confirm(boot ? t("允许同账号设备访问登录界面？", "Allow devices on this account to access the login screen?") :
      t("保存无人值守授权？", "Save unattended access?"), note)) return
    clear()
    await run({ kind: "changeAccess", data: {
      key: data.key, step: boot ? "enableBoot" : "save", pin: value.pin, confirm: value.confirm,
      expiresAt: time == null ? undefined : Math.floor(time / 1000),
    } })
  }
  const revoke = async () => {
    const warning = boot ? state.platform === "windows" ? t("重启后将需要本机用户先登录 Windows。", "After reboot someone must sign in locally.") : data.boot?.note : data.warning
    if (!data.key || !await confirm(boot ? t("停用开机无人值守？", "Disable login window access?") :
      t("撤销此账号的无人值守授权？", "Revoke unattended access for this account?"), warning ?? undefined)) return
    clear()
    await run({ kind: "changeAccess", data: { key: data.key, step: boot ? "disableBoot" : "revoke" } })
  }
  return <Card title={title} hint={note}>
    {(!boot || data.boot?.canEnable) && data.key && <>
      <div className="grid gap-3 md:grid-cols-2">
        <TextField field="pin" label={t("六位安全密码", "Six-digit PIN")} value={value.pin} type="password" autoComplete="new-password"
          disabled={busy} inputMode="numeric" maxLength={6} onValue={pin => change({ pin })} error={invalid ? t("请输入六位数字。", "Use six digits.") : undefined} />
        <TextField field="confirm" label={t("确认安全密码", "Confirm PIN")} value={value.confirm} type="password" autoComplete="new-password"
          disabled={busy} inputMode="numeric" maxLength={6} onValue={confirm => change({ confirm })} error={mismatch ? t("两次密码不一致。", "The PINs do not match.") : undefined} />
      </div>
      {expires && <TextField field="expiry" label={t("本地到期时间", "Local expiration")} type="datetime-local" value={value.expiry}
        disabled={busy} hint={t("留空为长期有效。", "Leave blank for no expiration.")} onValue={expiry => change({ expiry })}
        error={expired ? t("请选择有效的未来时间。", "Choose a valid future time.") : undefined} />}
      <Button disabled={busy || !value.pin || !value.confirm || invalid || mismatch || expired} onClick={() => void save()}>
        {boot ? active ? t("更新开机授权", "Update login access") : t("启用开机无人值守", "Enable login window access") : t("保存授权", "Save authorization")}
      </Button>
    </>}
    {active && (!boot || data.boot?.canDisable) && <Button variant="outline" className="ml-2 text-destructive" disabled={busy} onClick={() => void revoke()}>
      {boot ? t("停用", "Disable") : t("撤销授权", "Revoke")}
    </Button>}
  </Card>
}

export function Access({ data }: { data: AccessState }) {
  return <div className="page"><Pin data={data} boot={false} />{data.boot && <Pin data={data} boot />}</div>
}
