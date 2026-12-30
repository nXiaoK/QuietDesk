import { useState } from "react"
import { Dialog } from "radix-ui"
import { ArrowDown, ArrowUp, Cable, FolderOpen, Gauge, Monitor, Star, X, Zap } from "lucide-react"
import { CommandErrors, useDesktop, useDraft, useUnsaved } from "@/lib/controller"
import type { DeviceCard, DeviceTask, WakeState } from "@/lib/rpc"
import { portNumber } from "@/lib/target"
import { Button } from "./ui/button"
import { Card, Select, TextField, Toggle } from "./Controls"
import { Thumbnail } from "./PrivateImage"
import { BookEditor } from "./BookEditor"

function date(seconds: number, locale: string) {
  if (!Number.isFinite(seconds) || seconds <= 0 || seconds >= 253402300800) return ""
  return new Date(seconds * 1000).toLocaleString(locale, { dateStyle: "medium", timeStyle: "short" })
}

function Wake({ data }: { data: WakeState }) {
  const { state, t, pending, run, confirm } = useDesktop()
  const { change, clear, value, dirty } = useDraft({
    mac: data.saved?.mac ?? "", broadcast: data.saved?.broadcast ?? "", port: String(data.saved?.port ?? 9),
    adapter: data.saved?.adapter ?? data.adapters[0]?.id ?? "",
  })
  const port = portNumber(value.port)
  const needsInterface = state.platform === "windows" || state.platform === "linux"
  return <Card title={t("网络唤醒", "Wake on LAN")} hint={data.status ?? undefined}>
    <TextField field="mac" label={t("MAC 地址", "MAC address")} value={value.mac} placeholder="02:00:00:00:00:01" onValue={mac => change({ mac })} />
    {needsInterface ? <Select field="adapter" label={t("本地网络", "Interface")} value={value.adapter} onChange={adapter => change({ adapter })}>
      {!data.adapters.some(a => a.id === value.adapter) && <option value={value.adapter} disabled>{t("请选择本地网络", "Select an interface")}</option>}
      {data.adapters.map(adapter => <option key={adapter.id} value={adapter.id}>{adapter.name}</option>)}
    </Select> : <div className="grid grid-cols-[1fr_6rem] gap-3">
      <TextField field="broadcast" label={t("广播地址", "Broadcast address")} value={value.broadcast}
        placeholder={t("自动选择", "Automatic")} onValue={broadcast => change({ broadcast })} />
      <TextField field="port" label={t("UDP 端口", "UDP port")} value={value.port} inputMode="numeric" onValue={port => change({ port })}
        error={!port ? t("端口无效", "Invalid port") : undefined} />
    </div>}
    <div className="flex gap-2">
      <Button disabled={pending || !dirty || !port || !value.mac || (needsInterface && !data.adapters.some(a => a.id === value.adapter))} onClick={async () => {
        if (port && await run({ kind: "saveWake", data: { ...value, port } })) clear()
      }}>{t("保存唤醒配置", "Save wake settings")}</Button>
      {data.saved && <Button variant="ghost" disabled={pending} onClick={async () => {
        if (await confirm(t("清除网络唤醒配置？", "Clear wake settings?")) && await run({ kind: "deviceAction", data: { task: "clearWake" } })) clear()
      }}>{t("清除配置", "Clear")}</Button>}
    </div>
  </Card>
}

function Saved({ device }: { device: DeviceCard }) {
  const { t, run, pending, confirm } = useDesktop()
  const { dirty, value, change, clear } = useDraft({ name: device.name })
  const order = device.order
  return <Card title={t("本机记录", "Local record")} extra={
    <Button size="sm" variant="outline" aria-pressed={device.favorite} disabled={pending} onClick={() => void run({ kind: "setFavorite", data: { enabled: !device.favorite } })}>
      <Star className={device.favorite ? "fill-amber-400 text-amber-500" : ""} />{device.favorite ? t("取消收藏", "Unfavorite") : t("收藏", "Favorite")}
    </Button>}>
    <TextField field="name" label={t("设备名称", "Device name")} value={value.name} onValue={name => change({ name })} />
    <div className="flex items-center gap-2">
      <Button disabled={pending || !dirty} onClick={async () => { if (await run({ kind: "renameDevice", data: value })) clear() }}>{t("保存名称", "Save name")}</Button>
      {order && <>
        <span className="hint ml-auto">{order.index + 1} / {order.count}</span>
        <button aria-label={t("上移", "Move up")} className="icon-button" disabled={pending || order.index === 0}
          onClick={() => void run({ kind: "reorderDevice", data: { direction: "up", version: order.version } })}><ArrowUp size={16} /></button>
        <button aria-label={t("下移", "Move down")} className="icon-button" disabled={pending || order.index + 1 === order.count}
          onClick={() => void run({ kind: "reorderDevice", data: { direction: "down", version: order.version } })}><ArrowDown size={16} /></button>
      </>}
    </div>
    <Button variant="ghost" className="text-destructive" disabled={pending} onClick={async () => {
      if (await confirm(t("移除记录和本机保存的凭据？", "Remove this record and its saved credentials?"), device.name)) {
        await run({ kind: "deviceAction", data: { task: "forget" } })
      }
    }}>{t("移除记录", "Remove record")}</Button>
  </Card>
}

function Details({ device }: { device: DeviceCard }) {
  const { state, t, run, pending, confirm } = useDesktop()
  const [secret, setSecret] = useState("")
  const idAccess = state.platform === "linux" && device.needsCode && !device.files && !device.mapping
  const [watch, setWatch] = useState(device.viewOnly)
  const [apps, setApps] = useState(device.appOnly && device.applications)
  useUnsaved(!!secret)
  async function action(task: DeviceTask, node?: string) {
    if (task === "wake" && !await confirm(t("发送网络唤醒包？", "Send a wake packet?"), device.name)) return
    if (task === "connect" || task === "files") {
      setSecret("")
      return run({ kind: "deviceAction", data: { task, secret, viewOnly: watch, applicationOnly: apps, node } })
    }
    return run({ kind: "deviceAction", data: { task } })
  }
  return <>
    <Thumbnail label={t("设备预览", "Device preview")} image={device.thumbnail}
      empty={t("没有可用的授权画面", "No authorized preview available")} />
    <div className="space-y-2">
      <p className="hint select-text">{[device.status, device.route, device.quality].filter(Boolean).join(" · ")}</p>
      {device.lastSeen ? <p className="hint">{t("最近在线", "Last seen")} · {date(device.lastSeen, state.language)}</p> : null}
      <div className="flex flex-wrap gap-2">
        <Button disabled={pending || !device.canConnect || state.busy} onClick={() => void action("connect")}><Monitor />{watch ? t("仅观看", "View only") : t("连接", "Connect")}</Button>
        {device.files && <Button variant="outline" disabled={pending || state.busy} onClick={() => void action("files")}><FolderOpen />{t("文件", "Files")}</Button>}
        {device.wake?.saved && <Button variant="outline" disabled={pending} onClick={() => void action("wake")}><Zap />{t("唤醒", "Wake")}</Button>}
      </div>
    </div>
    <Card title={t("连接选项", "Connection options")}>
      <Toggle label={t("仅观看", "View only")} checked={watch} onChange={setWatch} />
      {device.applications && <Toggle label={t("仅应用", "App only")} checked={apps} onChange={setApps} />}
      {device.needsCode && <TextField field="secret" type="password" autoComplete="new-password" label={idAccess ? t("连接密码或临时码", "Password or temporary code") : t("配对码", "Pairing code")}
        hint={idAccess ? t("已获长期授权时可留空。", "Leave blank if the host granted persistent access.") : t("留空使用已保存的配对码。", "Leave blank to use the saved code.")} value={secret} onValue={setSecret} />}
      <div className="flex gap-2">
        {device.mapping && <Button size="sm" variant="outline" disabled={pending} onClick={() => void action("mapping")}><Cable />{t("端口映射", "Port mapping")}</Button>}
        {device.benchmark && <Button size="sm" variant="outline" disabled={pending} onClick={() => void action("benchmark")}><Gauge />{t("线路实测", "Benchmark")}</Button>}
      </div>
    </Card>
    {device.routes.length > 0 && <Card title={t("中继线路", "Relay routes")} extra={
      <Button size="sm" variant="outline" disabled={pending || device.probing} onClick={() => void action("probe")}>{t("检测节点", "Check nodes")}</Button>}>
      {device.routes.map(node => <div key={node.id} className="flex items-center gap-2">
        <span className="min-w-0 flex-1 truncate">{node.name}</span><span className="hint">{node.latency}</span>
        <Button disabled={pending || !!secret} size="sm" variant="outline" onClick={() => void action("connect", node.id)}>{t("使用此线路", "Use route")}</Button>
      </div>)}
    </Card>}
    {device.book && <BookEditor entry={device.book} />}
    {device.saved && <Saved device={device} />}
    <Card title={t("连接历史", "Connection history")}>
      {device.recent.length ? device.recent.map((item, i) => <p key={i} className="flex justify-between gap-2 tabular-nums">
        <span>{date(item.time, state.language)}</span><span className="hint">{item.detail}</span>
      </p>) : <p className="hint">{t("尚无本机记录。", "No local history yet.")}</p>}
    </Card>
    {device.wake && <Wake data={device.wake} />}
  </>
}

export function DeviceDrawer({ device, back }: { device?: DeviceCard | null; back: () => Promise<boolean> }) {
  const { t, pending, failure } = useDesktop()
  function close() { if (!pending) void back() }
  return <Dialog.Root open onOpenChange={open => { if (!open) close() }}>
    <Dialog.Portal>
      <Dialog.Overlay className="fixed inset-0 z-30 bg-black/20" />
      <Dialog.Content className="fixed inset-y-0 right-0 z-40 flex w-[430px] max-w-[88vw] flex-col border-l bg-background shadow-xl outline-none motion-safe:animate-in motion-safe:slide-in-from-right"
        onEscapeKeyDown={event => { event.preventDefault(); close() }}>
        <header className="flex items-start gap-2 border-b p-5">
          <div className="min-w-0 flex-1">
            <Dialog.Title className="select-text truncate text-[17px] font-semibold">{device?.name ?? t("设备详情", "Device details")}</Dialog.Title>
            <Dialog.Description className="hint select-text wrap-anywhere">{device?.endpoint ?? t("设备已变化，请重新选择。", "This device changed. Select it again.")}</Dialog.Description>
          </div>
          <button className="icon-button" onClick={close} disabled={pending} aria-label={t("关闭详情", "Close details")}><X size={17} /></button>
        </header>
        {failure?.message && <div role="alert" className="px-5 pt-3 text-destructive">{failure.message}</div>}
        <div className="min-h-0 flex-1 space-y-4 overflow-y-auto p-5">
          <CommandErrors>{device && <Details device={device} />}</CommandErrors>
        </div>
      </Dialog.Content>
    </Dialog.Portal>
  </Dialog.Root>
}
