import { useEffect, useRef, useState } from "react"
import { ArrowRight, Cable, ChevronDown, FolderOpen, MonitorUp, X } from "lucide-react"
import { useDesktop, useUnsaved } from "@/lib/controller"
import type { Launcher, LaunchMode, PathChoice } from "@/lib/rpc"
import { parseTarget, type InvalidTarget } from "@/lib/target"
import { Button } from "./ui/button"
import { Input } from "./ui/input"
import { FieldError, Select, TextField, Toggle } from "./Controls"
import { NearbyDevices, SystemHandoff } from "./Discovery"

export function Omnibox({ data }: { data: Launcher }) {
  const { state, run, send, failure, dismiss, t, confirm, pending } = useDesktop()
  const [raw, setRaw] = useState(data.requested ?? "")
  const [secret, setSecret] = useState("")
  const [watch, view] = useState(data.viewOnly)
  const [appOnly, apps] = useState(data.appOnly)
  const [remember, save] = useState(true)
  const [savePair, setSavePair] = useState(false)
  const [path, choose] = useState<PathChoice>("direct")
  const [device, setDevice] = useState("")
  const [node, setNode] = useState("")
  const [touched, touch] = useState(false)
  const input = useRef<HTMLInputElement>(null)
  const target = parseTarget(raw)
  const viaId = typeof target === "object" && target.kind === "deviceId"
  const invitation = /^quietdesk:\/\//i.test(raw.trim())
  const route = viaId ? "automatic" : invitation || !data.routes.length ? "direct" : path
  const relayOnly = route === "relay" && !raw.trim()
  const available = !pending && !state.busy
  const error: Record<InvalidTarget, string> = {
    host: t("请输入主机名、IP 地址、设备 ID 或完整邀请链接。", "Enter a hostname, IP address, device ID or a complete invitation."),
    port: t("端口须为 1 到 65535。", "Use a port from 1 to 65535."),
    id: t("设备 ID 应为不以 0 开头的 9 位数字。", "Enter a nine-digit device ID that does not start with zero."),
    invitation: t("邀请链接不完整，请使用完整的 quietdesk:// 链接。", "Paste the complete quietdesk:// invitation."),
  }
  const secretLabel = viaId ? t("连接密码或临时码", "Password or temporary code") : t("配对码", "Pairing code")
  const invalid = !relayOnly && typeof target === "string"
  const label = viaId ? t("设备 ID", "Device ID") : invitation ? t("邀请链接", "Invitation") :
    route === "relay" ? t("中继", "Relay") : t("地址直连", "Direct")
  const signedOut = viaId && !data.binding
  useUnsaved(!!secret || invitation)
  function fill(address: string) {
    dismiss()
    setSavePair(false)
    setRaw(address)
    setSecret("")
    touch(false)
    choose("direct")
    setNode("")
    setDevice("")
    input.current?.focus()
  }
  useEffect(() => {
    setSecret("")
    setSavePair(false)
    setRaw(data.requested ?? "")
    view(data.viewOnly)
    apps(data.appOnly)
    choose("direct")
    setNode("")
    setDevice("")
    touch(false)
    if (data.requested) input.current?.focus()
  }, [state.document?.scope, data.requested, data.binding])

  async function connect(mode: LaunchMode, probe = false) {
    touch(true)
    if (!available || invalid) return
    if (signedOut) { await send({ kind: "open", page: "account" }); return }
    if (mode === "mapping" && state.platform === "mac" && !await confirm(t("保存为映射设备？", "Save for port mapping?"),
      t("目标和配对凭据会保存在本机。", "The target and pairing credential will be saved on this computer."))) return
    const parsed = typeof target === "string" ? { kind: "address" as const, target: "", port: 5908 } : target
    setSecret("")
    setSavePair(false)
    if (invitation) { setRaw(""); touch(false) }
    await run({ kind: probe ? "testPairing" : "dial", data: {
      ...parsed, secret: invitation ? "" : secret, path: route, mode, remember: !viaId && state.platform === "linux" ? savePair && route === "direct" && mode === "desktop" && !probe : remember, viewOnly: watch,
      applicationOnly: mode === "desktop" && data.applications && appOnly,
      ...(viaId ? { binding: data.binding } : route !== "direct" ? {
        device, node: node || null, ...(state.platform === "linux" && { binding: data.binding }),
      } : {}),
    } })
  }
  return <>
    <section className="panel overflow-hidden">
      <form className="space-y-3 bg-linear-to-br from-selected/65 to-background p-5" autoComplete="off"
        onSubmit={event => { event.preventDefault(); void connect("desktop") }}>
        <div className="flex items-center gap-2">
          <MonitorUp size={18} className="text-primary" />
          <h2 className="text-[15px] font-semibold">{t("发起连接", "Connect")}</h2>
          {(raw || relayOnly) && <span className="ml-auto text-xs text-muted-foreground">{label}</span>}
        </div>
        <div className="flex items-start gap-2">
          <div className="relative min-w-0 flex-1">
            <Input ref={input} className="h-11 rounded-lg bg-background pr-9 text-[15px] shadow-none" maxLength={512}
              placeholder={t("9 位设备 ID、邀请链接或 IP:端口", "9-digit ID, invite link or IP:port")}
              type={invitation ? "password" : "text"} aria-label={t("连接目标", "Connection target")} autoComplete="off"
              autoCorrect="off" autoCapitalize="none" spellCheck={false} value={raw}
              aria-invalid={failure?.field === "target" || (invalid && touched)}
              onChange={e => { dismiss(); setSavePair(false); setRaw(e.currentTarget.value); setSecret(""); touch(false) }}
              onBlur={() => { if (raw.trim()) touch(true) }}
              onKeyDown={e => { if (e.key === "Escape" && !e.nativeEvent.isComposing) { e.preventDefault(); fill("") } }} />
            {raw && <button type="button" className="icon-button absolute top-1.5 right-1" aria-label={t("清空目标", "Clear target")}
              onMouseDown={e => e.preventDefault()} onClick={() => fill("")}><X size={16} /></button>}
          </div>
          {!invitation && !signedOut && (raw || relayOnly) && <Input type="password" className="h-11 w-35 bg-background shadow-none lg:w-48"
            autoComplete="new-password" placeholder={secretLabel} aria-label={secretLabel} value={secret} maxLength={512}
            aria-invalid={failure?.field === "secret"} onChange={e => { dismiss(); setSecret(e.currentTarget.value) }} />}
          <Button className="h-11 rounded-lg px-5" disabled={!available || (!raw && !relayOnly)} type="submit">
            {signedOut ? t("登录账号", "Sign in") : watch ? t("观看", "View") : t("立即连接", "Connect now")}<ArrowRight />
          </Button>
        </div>
        <FieldError field="target" error={invalid && touched && typeof target === "string" ? error[target] : undefined} />
        <FieldError field="secret" />
        {viaId && !signedOut && <p className="hint">{t("同账号设备可留空密码。直连优先，其次自有节点，再按互助偏好选路。", "No password is needed for your own devices. Direct first, then your nodes and exchange preferences.")}</p>}
      </form>
      <details className="group border-t px-5 py-3">
        <summary className="flex cursor-pointer list-none items-center gap-2 text-[13px] font-medium">
          <ChevronDown size={15} className="-rotate-90 group-open:rotate-0" />{t("连接选项", "Connection options")}
          <span className="hint ml-auto">{[watch && t("仅观看", "View only"), appOnly && t("仅应用", "App only"), route === "relay" && t("仅中继", "Relay only")].filter(Boolean).join(" · ")}</span>
        </summary>
        <div className="mt-4 space-y-4">
          <div className="grid gap-4 lg:grid-cols-3">
            <Toggle label={t("仅观看", "View only")} checked={watch} onChange={view} />
            {data.applications && <Toggle label={t("仅应用", "App only")} checked={appOnly} onChange={apps} />}
            {!viaId && state.platform === "linux" && route === "direct" && <Toggle
              label={t("连接成功后在本机保存设备和配对码", "Save this device and pairing code locally after connecting")}
              checked={savePair} onChange={setSavePair} />}
            {viaId && <Toggle label={t("保存连接记录", "Save connection")} checked={remember} onChange={save} />}
          </div>
          {!viaId && !invitation && data.routes.length > 0 && <div className="grid gap-3 md:grid-cols-2">
            <Select label={t("指定线路", "Route")} field="path" value={path} onChange={v => { setSavePair(false); choose(v as PathChoice) }}>
              <option value="direct">{t("直连", "Direct")}</option>
              {state.platform === "mac" && <option value="automatic">{t("自动（直连优先）", "Automatic, direct first")}</option>}
              <option value="relay">{t("仅中继", "Relay only")}</option>
            </Select>
            {route !== "direct" && <>
              <Select label={t("中继节点", "Relay node")} field="node" value={node} onChange={setNode}>
                <option value="">{state.platform === "mac" ? t("自动选择", "Automatic") : t("选择节点", "Select a node")}</option>
                {data.routes.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
              </Select>
              <TextField field="device" label={t("目标中继设备标识", "Relay device ID")} value={device} onValue={setDevice} />
            </>}
          </div>}
          {!viaId && state.platform === "linux" && route === "direct" &&
            <Button variant="outline" disabled={!available || invalid} onClick={() => void connect("desktop", true)}>
              {t("验证配对并读取设备信息", "Test pairing and read device info")}</Button>}
          {!viaId && data.directTools && <div className="flex flex-wrap gap-2">
            <Button variant="outline" disabled={!available || invalid} onClick={() => void connect("files")}><FolderOpen />{t("传输文件", "Transfer files")}</Button>
            <Button variant="outline" disabled={!available || (invalid && !relayOnly)} onClick={() => void connect("mapping")}><Cable />
              {state.platform === "mac" ? t("保存为映射设备", "Save for port mapping") : t("临时端口映射", "Temporary port mapping")}</Button>
          </div>}
          {!!data.handoff.length && <SystemHandoff services={data.handoff} />}
        </div>
      </details>
    </section>
    <NearbyDevices lan={data.lan} fill={fill} />
  </>
}
