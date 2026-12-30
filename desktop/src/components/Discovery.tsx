import { useEffect, useRef, useState } from "react"
import { ArrowUpRight, RefreshCw, Square, Wifi } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import type { HandoffService, LanState, Nearby } from "@/lib/rpc"
import { portNumber } from "@/lib/target"
import { Button } from "./ui/button"
import { Select, TextField } from "./Controls"

export function NearbyDevices({ lan, fill }: { lan: LanState; fill: (address: string) => void }) {
  const { t, pending, state, run, send, confirm } = useDesktop()
  const [selected, choose] = useState("")
  const [mac, setMac] = useState("")
  const adapter = lan.adapters.some(item => item.id === selected) ? selected : lan.selected ?? lan.adapters[0]?.id
  const resolved = useRef(lan.version)
  useEffect(() => {
    if (lan.version !== resolved.current && lan.resolved) fill(lan.resolved)
    resolved.current = lan.version
  }, [lan.version, lan.resolved, fill])
  const resolve = (item: Nearby) => item.endpoint ? fill(item.endpoint) :
    void run({ kind: "discover", data: { step: "resolve", device: item.id, adapter: lan.selected } })
  const needsAdapter = state.platform === "windows"
  return <section className="space-y-2">
    <div className="flex flex-wrap items-center gap-3">
      <Wifi size={16} className="text-muted-foreground" />
      <h2 className="font-semibold">{t("局域网发现", "Nearby devices")}</h2>
      {lan.busy && <span className="hint" role="status">{t("正在查找…", "Searching…")}</span>}
      <Button size="sm" variant="outline" className="ml-auto" disabled={pending || (!lan.busy && needsAdapter && !adapter)}
        onClick={() => void run({ kind: "discover", data: { step: lan.busy ? "stop" : "start", adapter } })}>
        {lan.busy ? <Square /> : <RefreshCw />}{lan.busy ? t("停止搜索", "Stop search") : t("查找设备", "Discover")}
      </Button>
    </div>
    {needsAdapter && <div className="flex items-end gap-2">
      <div className="min-w-0 flex-1">
        <Select field="adapter" label={t("本地网络", "Interface")} value={adapter ?? ""} onChange={choose} disabled={lan.busy || pending}>
          {lan.adapters.map(item => <option value={item.id} key={item.id}>{item.name}</option>)}
        </Select>
      </div>
      <Button variant="outline" disabled={pending || lan.busy} onClick={() => void run({ kind: "discover", data: { step: "refresh" } })}>{t("刷新网卡", "Refresh interfaces")}</Button>
    </div>}
    {lan.status && <div className="hint">{lan.status}</div>}
    {lan.items.length > 0 ? <div className="panel max-h-48 divide-y overflow-y-auto">
      {lan.items.map(item => <div className="item" key={item.id}>
        <div className="min-w-0 flex-1">
          <p className="truncate font-medium" dir="auto">{item.name}</p>
          {item.endpoint && <p className="hint select-text truncate">{item.endpoint}</p>}
        </div>
        {item.saved && <Button size="sm" disabled={pending || state.busy} onClick={() => item.saved &&
          void send({ kind: "connect", id: item.saved, viewOnly: state.preferences.some(pref => pref.key === "defaultViewOnly" && pref.value) })}>
          {t("使用已保存的凭据连接", "Use saved pairing")}
        </Button>}
        <Button size="sm" variant="outline" disabled={pending || (!item.endpoint && lan.busy)} onClick={() => resolve(item)}>{t("填入地址", "Use address")}</Button>
      </div>)}
    </div> : !lan.busy && !lan.status && <p className="hint">{t("查找同一网络中已开启 Bonjour 广播的设备。", "Discover devices advertising QuietDesk via Bonjour on this network.")}</p>}
    {(state.platform === "linux" || (needsAdapter && adapter)) && <details className="rounded-lg border p-3">
      <summary className="cursor-pointer">{t("网络唤醒", "Wake on LAN")}</summary>
      {state.platform === "linux" && <div className="mt-3 flex items-end gap-2">
        <div className="min-w-0 flex-1">
          <Select field="adapter" label={t("唤醒网络", "Wake interface")} value={adapter ?? ""} onChange={choose} disabled={pending}>
            {!adapter && <option value="">{t("暂无可用网络", "No interface available")}</option>}
            {lan.adapters.map(item => <option value={item.id} key={item.id}>{item.name}</option>)}
          </Select>
        </div>
        <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "discover", data: { step: "refresh" } })}>{t("刷新网卡", "Refresh interfaces")}</Button>
      </div>}
      <div className="mt-3 flex items-end gap-2">
        <TextField field="mac" label={t("目标 MAC 地址", "Target MAC address")} value={mac} onValue={setMac} />
        <Button disabled={pending || !mac || !adapter} onClick={async () => {
          if (!adapter) return
          if (await confirm(t("发送网络唤醒包？", "Send a wake packet?"), adapter)) await run({ kind: "wakeNearby", data: { adapter, mac } })
        }}>{t("唤醒", "Wake")}</Button>
      </div>
    </details>}
  </section>
}

export function SystemHandoff({ services }: { services: HandoffService[] }) {
  const { t, run, pending } = useDesktop()
  const [service, choose] = useState(services[0] ?? "rdp")
  const [host, setHost] = useState("")
  const [port, setPort] = useState("")
  const [user, setUser] = useState("")
  const invalid = port !== "" && !portNumber(port)
  return <details className="border-t pt-3">
    <summary className="cursor-pointer text-sm font-medium">{t("使用系统客户端", "Use a system client")}</summary>
    <div className="mt-3 grid grid-cols-2 items-start gap-3 md:grid-cols-3">
      <Select field="service" label={t("协议", "Protocol")} value={service} onChange={value => choose(value as HandoffService)}>
        {services.map(item => <option key={item} value={item}>{item.toUpperCase()}</option>)}
      </Select>
      <TextField field="host" label={t("目标主机", "Host")} value={host} onValue={setHost} />
      <TextField field="port" label={t("端口", "Port")} placeholder={t("默认端口", "Default")} value={port} onValue={setPort} inputMode="numeric"
        error={invalid ? t("端口范围为 1–65535。", "Use a port from 1 to 65535.") : undefined} />
      {service === "ssh" && <TextField field="user" label={t("SSH 用户名", "SSH username")} value={user} onValue={setUser} />}
      <Button className="self-end" disabled={pending || !host.trim() || invalid} onClick={() => void run({ kind: "openSystemClient",
        data: { service, host, port: portNumber(port), user: service === "ssh" ? user : "" } })}>{t("打开客户端", "Open client")}<ArrowUpRight /></Button>
    </div>
  </details>
}
