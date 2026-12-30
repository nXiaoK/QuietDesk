import { useEffect, useRef, useState, type DragEvent } from "react"
import { ContextMenu } from "radix-ui"
import { ArrowUpRight, ChevronRight, Eye, FolderOpen, Laptop, Monitor, Search, Smartphone, Star, X } from "lucide-react"
import { Omnibox } from "./Omnibox"
import { CommandErrors } from "@/lib/controller"
import { Button } from "@/components/ui/button"
import { Input } from "@/components/ui/input"
import { filterDevices, matchesShortcut, type Device, type Snapshot } from "@/lib/workspace"
import type { Send, Translate } from "@/lib/use-workspace"
import { cn } from "@/lib/utils"

const orderFormat = "application/x-quietdesk-device-order"
const menuItem = "rounded-md px-3 py-1.5 outline-none data-highlighted:bg-selected data-highlighted:text-selection-ink data-disabled:opacity-45"

function DeviceIcon({ platform }: { platform?: string | null }) {
  return platform && /ios|android|iphone|ipad/i.test(platform) ? <Smartphone size={18} />
    : platform && /mac/i.test(platform) ? <Laptop size={19} /> : <Monitor size={18} />
}

export function Devices({ state, t, send, pending }: {
  state: Snapshot; t: Translate; send: Send; pending: boolean
}) {
  const dashboard = state.document?.content
  const previous = useRef(dashboard?.kind === "launcher" ? dashboard.data : undefined)
  if (dashboard?.kind === "launcher") previous.current = dashboard.data
  const launcher = dashboard?.kind === "devices" ? previous.current : dashboard?.kind === "launcher" ? dashboard.data : undefined
  const [query, setQuery] = useState("")
  const [group, setGroup] = useState<"all" | "saved" | "account" | "favorite">("all")
  const [selected, setSelected] = useState<string>()
  const search = useRef<HTMLInputElement>(null)
  const list = useRef<HTMLDivElement>(null)
  const drag = useRef<{ id: string; ticket: string } | null>(null)
  const [insertion, mark] = useState<{ id: string; after: boolean }>()
  const devices = filterDevices(state.devices, query, group)
  const device = devices.find(item => item.id === selected) ?? devices[0]
  const disabled = pending || state.busy
  const viewOnly = state.preferences.some(option => option.key === "defaultViewOnly" && option.value)
  const connect = (target: Device, watch = viewOnly) => {
    if (!disabled && target.connectable) void send({ kind: "connect", id: target.id, viewOnly: watch })
  }
  const files = (target: Device) => {
    if (!disabled && target.files) void send({ kind: "transfer", id: target.id })
  }
  const inspect = (item: Device) => { if (!disabled) void send({ kind: "inspect", id: item.id }) }
  const reorder = state.platform === "mac" && !disabled && !query.trim() && (group === "all" || group === "saved")
    && devices.filter(item => item.source === "saved").length > 1
  const clearDrag = () => { mark(undefined); drag.current = null }
  const drop = (event: DragEvent, item: Device) => {
    const source = drag.current
    if (!source || !reorder || item.source !== "saved" || item.id === source.id) return
    event.preventDefault()
    const rect = event.currentTarget.getBoundingClientRect()
    const after = event.clientY >= rect.top + rect.height / 2
    if (event.type === "dragover") {
      event.dataTransfer.dropEffect = "move"
      if (insertion?.id !== item.id || insertion.after !== after) mark({ id: item.id, after })
      return
    }
    clearDrag()
    if (event.dataTransfer.getData(orderFormat) === source.ticket && devices.some(row => row.id === source.id && row.source === "saved")) {
      void send({ kind: "moveSaved", id: source.id, target: item.id, after })
    }
  }

  useEffect(() => {
    const handle = (event: KeyboardEvent) => {
      if (document.querySelector('[role="dialog"],[role="menu"]') || event.isComposing || event.defaultPrevented) return
      const shortcut = state.shortcuts
      if (shortcut && matchesShortcut(event, shortcut.cycle)) {
        const next = devices[(devices.findIndex(item => item.id === device?.id) + 1) % devices.length]
        if (next) setSelected(next.id)
      } else if (shortcut && device && matchesShortcut(event, shortcut.connect)) connect(device)
      else if (event.metaKey !== event.ctrlKey && !event.shiftKey && !event.altKey && event.key.toLowerCase() === "f") {
        search.current?.focus()
        search.current?.select()
      } else return
      event.preventDefault()
    }
    window.addEventListener("keydown", handle)
    return () => window.removeEventListener("keydown", handle)
  })

  return <div className="page">
    {launcher && <CommandErrors><Omnibox data={launcher} /></CommandErrors>}
    <section className="space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex gap-1" role="group" aria-label={t("筛选设备", "Filter devices")}>
          {(["all", "account", "saved", "favorite"] as const).map(key => {
            if (key === "favorite" && key !== group && !state.devices.some(item => item.favorite)) return null
            const label = { all: t("全部", "All"), account: t("账号", "Account"), saved: t("已保存", "Saved"), favorite: t("收藏", "Favorites") }[key]
            return <button key={key} aria-pressed={group === key} onClick={() => setGroup(key)} className="rounded-lg px-3 py-1.5 text-[13px] font-medium text-muted-foreground transition-colors hover:bg-surface aria-pressed:bg-secondary aria-pressed:text-foreground">
              {label}{key === "all" && <span className="ml-1.5 text-xs text-muted-foreground tabular-nums">{state.devices.length}</span>}
            </button>
          })}
        </div>
        <div className="relative w-45 lg:w-55">
          <Search className="absolute top-2 left-2.5 text-muted-foreground" size={15} />
          <Input ref={search} aria-label={t("搜索设备", "Search devices")} placeholder={t("搜索名称或地址", "Search devices")} className="h-8 pr-7 pl-8 text-[13px] shadow-none" value={query} onChange={e => setQuery(e.target.value)} onKeyDown={e => {
            if (e.key === "Escape") setQuery("")
          }} />
          {query && <button className="absolute top-2 right-2" onClick={() => setQuery("")} aria-label={t("清除", "Clear")}><X size={15} /></button>}
        </div>
      </div>
      <div className="panel divide-y" ref={list}>
        {devices.map((item, index) => <ContextMenu.Root key={item.id}>
          <ContextMenu.Trigger asChild>
            <div className={cn("group relative flex items-center gap-2 pr-3 hover:bg-surface", device?.id === item.id && "bg-surface")}
              onContextMenu={() => setSelected(item.id)} onDragOver={event => drop(event, item)} onDrop={event => drop(event, item)}
              onDragLeave={event => { if (!(event.relatedTarget instanceof Node && event.currentTarget.contains(event.relatedTarget))) mark(undefined) }}>
              {insertion?.id === item.id && <span className={cn("pointer-events-none absolute inset-x-1 h-0.5 bg-primary", insertion.after ? "bottom-0" : "top-0")} />}
              <button aria-pressed={item.id === device?.id} data-device-row onClick={() => { setSelected(item.id); inspect(item) }}
                draggable={reorder && item.source === "saved"}
                onDragStart={event => {
                  if (!reorder || item.source !== "saved") return event.preventDefault()
                  const ticket = crypto.randomUUID()
                  event.dataTransfer.setData(orderFormat, ticket)
                  event.dataTransfer.effectAllowed = "move"
                  drag.current = { id: item.id, ticket }
                }}
                onDragEnd={clearDrag}
                onKeyDown={event => {
                  if (event.nativeEvent.isComposing || event.metaKey || event.altKey || event.ctrlKey || event.shiftKey) return
                  if (event.key === "Enter" && state.platform === "mac") {
                    event.preventDefault()
                    if (!event.repeat) connect(item)
                  } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
                    event.preventDefault()
                    const target = index + (event.key === "ArrowDown" ? 1 : -1)
                    const next = devices[target]
                    if (!next) return
                    setSelected(next.id)
                    list.current?.querySelectorAll<HTMLButtonElement>("[data-device-row]")[target]?.focus()
                  }
                }}
                className="item min-w-0 flex-1 text-left focus-visible:-outline-offset-2">
                <span className={cn("symbol relative", item.id === device?.id && "bg-selected text-selection-ink")}><DeviceIcon platform={item.platform} />
                  {item.online === true && <span className="absolute -right-0.5 -bottom-0.5 size-2.5 rounded-full border-2 border-background bg-emerald-500" />}
                </span>
                <div className="min-w-0 flex-1">
                  <div className="flex items-center gap-1.5">
                    <span dir="auto" className="truncate font-medium">{item.name}</span>{item.favorite && <Star className="fill-amber-400 text-amber-400" size={13} />}
                  </div>
                  <p className="hint truncate tabular-nums" dir="auto">{item.endpoint}</p>
                </div>
                {item.online != null && <span className={cn("hidden text-xs md:inline", item.online ? "text-online" : "text-muted-foreground")}>{item.online ? t("在线", "Online") : t("离线", "Offline")}</span>}
                <span className="w-[70px] text-right text-xs text-muted-foreground">{item.source === "account" ? t("账号设备", "Account") : t("已保存", "Saved")}</span>
              </button>
              {item.id === device?.id && !viewOnly && <button className="icon-button" disabled={disabled || !item.connectable} title={t("仅观看", "View only")}
                aria-label={t("仅观看", "View only") + " · " + item.name} onClick={() => connect(item, true)}><Eye size={16} /></button>}
              {item.id === device?.id && item.files && <button className="icon-button" disabled={disabled} title={t("传输文件", "Transfer files")}
                aria-label={t("传输文件", "Transfer files") + " · " + item.name} onClick={() => files(item)}><FolderOpen size={16} /></button>}
              <Button aria-label={t("连接设备", "Connect") + " · " + item.name} variant="outline" size="sm" disabled={disabled || !item.connectable} onClick={() => connect(item)}>{viewOnly ? t("观看", "View") : t("连接", "Connect")}</Button>
              <button className="icon-button" aria-label={t("查看详情", "Details") + " · " + item.name} disabled={disabled} onClick={() => inspect(item)}><ChevronRight size={17}/></button>
            </div>
          </ContextMenu.Trigger>
          <ContextMenu.Portal>
            <ContextMenu.Content className="panel z-50 min-w-40 p-1 text-[13px] shadow-lg">
              <ContextMenu.Item className={menuItem} disabled={disabled || !item.connectable} onSelect={() => connect(item)}>
                {viewOnly ? t("仅观看", "View only") : t("连接", "Connect")}
              </ContextMenu.Item>
              {!viewOnly && <ContextMenu.Item className={menuItem} disabled={disabled || !item.connectable} onSelect={() => connect(item, true)}>{t("仅观看", "View only")}</ContextMenu.Item>}
              {item.files && <ContextMenu.Item className={menuItem} disabled={disabled} onSelect={() => files(item)}>{t("传输文件", "Transfer files")}</ContextMenu.Item>}
              <ContextMenu.Separator className="my-1 border-t" />
              <ContextMenu.Item className={menuItem} disabled={disabled} onSelect={() => inspect(item)}>{t("查看详情", "Details")}</ContextMenu.Item>
            </ContextMenu.Content>
          </ContextMenu.Portal>
        </ContextMenu.Root>)}
        {!devices.length && <div className="flex flex-col items-center gap-2 px-3 py-9 text-center">
          <Monitor className="mb-1 text-muted-foreground" />
          <strong>{state.devices.length ? t("没有匹配的设备", "No matching devices") : t("还没有设备", "No devices yet")}</strong>
          <p className="hint">{state.devices.length ? t("换个名称或筛选条件试试。", "Try a different name or filter.") : t("连接成功后，设备会出现在这里。", "Devices appear here after you connect.")}</p>
          {!state.signedIn && <Button variant="ghost" size="sm" onClick={() => void send({ kind: "open", page: "account" })}>{t("登录账号", "Sign in")}<ArrowUpRight /></Button>}
        </div>}
      </div>
    </section>
  </div>
}
