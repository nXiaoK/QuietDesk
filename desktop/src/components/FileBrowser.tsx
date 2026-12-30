import { type DragEvent, type RefObject, useEffect, useMemo, useRef, useState } from "react"
import { ArrowDown, ArrowLeft, ArrowUp, ArrowUpFromLine, Download, File, Folder, FolderOpen, FolderPlus, HardDrive, RefreshCw, Upload } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import { fileRows, fileSize, readListing, selectionMask, type Column, type Row } from "@/lib/file-rows"
import type { FileMove, FilePane, FileSession, FileSide } from "@/lib/rpc"
import { cn } from "@/lib/utils"
import { Button } from "./ui/button"
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "./ui/dialog"
import { TextField } from "./Controls"

const format = "application/x-quietdesk-file-selection"
const rowHeight = 36
type Drag = { source: FileSide; from: string; to: string; token: string; rows: Row[] }
type Props = { pane: FilePane; other: FilePane; side: FileSide; drag: RefObject<Drag | null>; locked: boolean; transfer: (drag: Drag) => void }

function useListing(pane: FilePane, side: FileSide) {
  const { state, readDirectory } = useDesktop()
  const scope = state.document!.scope
  const [batch, set] = useState<{ id: string; rows: Row[]; failed?: boolean }>()
  const id = scope + "/" + pane.id
  useEffect(() => {
    if (pane.busy || !pane.count || (batch?.id === id && batch.rows.length === pane.count)) return
    const controller = new AbortController()
    queueMicrotask(() => {
      if (controller.signal.aborted) return
      if (!readDirectory) { set({ id, rows: [], failed: true }); return }
      void readListing(scope, side, pane, readDirectory, controller.signal, rows => set({ id, rows })).catch(() => {
        if (!controller.signal.aborted) set({ id, rows: [], failed: true })
      })
    })
    return () => controller.abort()
  }, [scope, side, pane.id, pane.count, pane.busy, readDirectory])
  return batch?.id === id ? batch : { id, rows: [] as Row[] }
}

function Directory({ pane, other, side, drag, locked, transfer }: Props) {
  const { run, t, pending } = useDesktop()
  const local = side === "local"
  const title = local ? t("本机", "Local") : t("远端", "Remote")
  const needsFolder = pane.pick && !pane.path
  const path = pane.path || (needsFolder ? t("尚未选择本机目录", "No local folder selected") : t("所有位置", "All locations"))
  const { rows, failed, id } = useListing(pane, side)
  const [query, filter] = useState("")
  const [sort, order] = useState<{ column: Column; asc: boolean }>({ column: "name", asc: true })
  const [selection, select] = useState<{ id: string; items: Set<number> }>()
  const chosen = selection?.id === id ? selection.items : new Set<number>()
  const [top, scroll] = useState(0)
  const [height, size] = useState(360)
  const [over, hover] = useState(false)
  const [creating, create] = useState(false)
  const [name, rename] = useState("")
  const anchor = useRef<number | null>(null)
  const grid = useRef<HTMLDivElement>(null)
  const visible = useMemo(() => fileRows(rows, query, sort.column, sort.asc), [rows, query, sort])
  const complete = rows.length === pane.count
  const active = !locked && !pane.busy && pane.refresh && !pending
  const sending = active && complete && other.receive && !other.busy && !pane.warning
  const selected = visible.filter(row => chosen.has(row.index) && row.transferable)
  const all = selected.length > 0 && visible.every(row => !row.transferable || chosen.has(row.index))
  useEffect(() => {
    const box = grid.current
    if (!box) return
    const observer = new ResizeObserver(() => size(box.clientHeight || 360))
    observer.observe(box)
    return () => observer.disconnect()
  }, [])
  useEffect(() => {
    if (grid.current) grid.current.scrollTop = 0
    scroll(0)
    anchor.current = null
  }, [id, query, sort])
  useEffect(() => { create(false); rename(""); filter(""); select(undefined); hover(false) }, [id])
  const start = Math.max(0, Math.min(visible.length, Math.floor(top / rowHeight)) - 6)
  const end = Math.min(visible.length, start + Math.ceil(height / rowHeight) + 12)
  const move = (data: Omit<FileMove, "side" | "directory">) => run({ kind: "browseFiles", data: { ...data, side, directory: pane.id } })
  const toggle = (row: Row, position: number, shift = false) => {
    const items = new Set(chosen)
    if (shift && anchor.current != null) {
      for (const r of visible.slice(Math.min(position, anchor.current), Math.max(position, anchor.current) + 1)) if (r.transferable) items.add(r.index)
    } else if (items.has(row.index)) items.delete(row.index)
    else if (row.transferable) items.add(row.index)
    anchor.current = position
    select({ id, items })
  }
  const accept = () => !!drag.current && drag.current.source !== side && pane.receive && active &&
    drag.current.to === pane.id && drag.current.from === other.id
  const packet = (items: Row[]) => ({ token: crypto.randomUUID(), rows: items, source: side, from: pane.id, to: other.id })
  const drop = (event: DragEvent<HTMLDivElement>) => {
    event.preventDefault()
    hover(false)
    const value = drag.current
    if (value && accept() && event.dataTransfer.getData(format) === value.token) {
      drag.current = null
      transfer(value)
    }
  }
  const headings: Array<[Column, string]> = [["name", t("名称", "Name")], ["size", t("大小", "Size")], ["type", t("类型", "Kind")], ["modified", t("修改时间", "Modified")]]
  const columns = "file-row grid items-center"
  const date = useMemo(() => new Intl.DateTimeFormat(undefined, { year: "2-digit", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hour12: false }), [])
  const shortDate = useMemo(() => new Intl.DateTimeFormat(undefined, { month: "2-digit", day: "2-digit" }), [])
  const upload = (local ? t("上传", "Upload") : t("下载", "Download")) + (selected.length ? " · " + selected.length : "")
  return <section aria-label={title} className={cn("panel file-pane min-w-0", over && "ring-2 ring-primary")}
    onDragOver={e => { if (accept()) { e.preventDefault(); e.dataTransfer.dropEffect = "copy"; hover(true) } }}
    onDragLeave={e => { if (!(e.relatedTarget instanceof Node) || !e.currentTarget.contains(e.relatedTarget)) hover(false) }}
    onDrop={drop}>
    <div className="file-tools flex flex-wrap items-center gap-1 border-b px-2 py-2">
      <h3 className="mr-auto px-1 font-semibold">{title}</h3>
      {([["back", t("后退", "Back"), ArrowLeft], ["up", t("上级", "Parent"), ArrowUpFromLine], ["refresh", t("刷新", "Refresh"), RefreshCw]] as const)
        .map(([action, label, Icon]) => <Button size="icon-sm" variant="ghost" key={action} disabled={!active || !pane[action]} title={label} aria-label={title + " " + label}
          onClick={() => void move({ action })}><Icon className={action === "refresh" && pane.busy ? "animate-spin" : ""} /></Button>)}
      {pane.pick && <Button size="icon-sm" variant="outline" disabled={pending || pane.busy} aria-label={t("选择本机目录", "Choose local folder")}
        onClick={() => void move({ action: "selectRoot" })}><FolderOpen /></Button>}
      <Button size="icon-sm" variant="ghost" disabled={!active || !pane.create} title={t("新建文件夹", "New folder")}
        aria-label={title + " " + t("新建文件夹", "New folder")} onClick={() => create(true)}><FolderPlus /></Button>
      <Button size="sm" variant="outline" title={upload} aria-label={upload} disabled={!sending || !selected.length} onClick={() => transfer(packet(selected))}>
        {local ? <Upload /> : <Download />}<span>{upload}</span>
      </Button>
    </div>
    <div className="space-y-2 px-3 py-2">
      <div className="flex items-center gap-2">
        {!!pane.locations.length && <select aria-label={title + " " + t("常用位置", "Locations")} className="max-w-28 rounded border bg-background p-1 text-xs"
          disabled={!active} value="" onChange={e => void move({ action: "location", location: e.target.value })}>
          <option value="" disabled>{t("位置", "Go to")}</option>{pane.locations.map(l => <option key={l.id} value={l.id}>{l.name}</option>)}
        </select>}
        <p dir="auto" title={path} className="min-w-0 flex-1 truncate text-xs select-text">{path}</p>
        {!!selected.length && <span className="shrink-0 text-xs text-selection-ink">{t("已选 ", "Selected ") + selected.length}</span>}
      </div>
      <div className="flex items-center gap-2">
        <input type="search" aria-label={title + " " + t("筛选全部项目", "Filter all items")} value={query}
          placeholder={t("筛选全部项目", "Filter all items")} className="h-8 min-w-0 flex-1 rounded-md border bg-surface px-2.5 text-[13px]"
          onChange={e => { filter(e.target.value); select(undefined) }} />
        <span className="text-xs text-muted-foreground tabular-nums">{visible.length} / {pane.count}</span>
      </div>
    </div>
    {pane.warning && <p role="alert" className="px-3 pb-2 text-xs text-destructive wrap-anywhere">{pane.warning}</p>}
    {pane.truncated && <p role="status" className="px-3 pb-2 text-xs text-destructive">{t("来源返回了部分目录，筛选范围为已返回的项目。", "The source returned a partial listing. Filters cover the returned items.")}</p>}
    {needsFolder && <div className="mx-3 mb-3 flex flex-wrap items-center justify-between gap-2 rounded-lg bg-surface p-3">
      <span className="hint">{t("先选择本机范围，再上传或下载。", "Select a folder for uploads and downloads.")}</span>
      <Button size="sm" variant="outline" disabled={pending || pane.busy} onClick={() => void move({ action: "selectRoot" })}>
        <FolderOpen />{t("选择文件夹", "Choose folder")}
      </Button>
    </div>}
    <div ref={grid} role="table" aria-label={title + " " + t("文件", "Files")} aria-rowcount={visible.length + 1}
      className="h-[clamp(210px,37vh,440px)] overflow-auto border-t" onScroll={e => scroll(e.currentTarget.scrollTop)}>
      <div className="min-w-[228px]">
        <div role="row" className={cn(columns, "sticky top-0 z-10 h-8 border-b bg-surface text-xs text-muted-foreground")}>
          <div role="columnheader"><input type="checkbox" checked={all} disabled={!active || !complete || !visible.some(r => r.transferable)}
            aria-label={title + " " + t("全选筛选结果", "Select filtered items")}
            onChange={() => select({ id, items: new Set(all ? [] : visible.filter(r => r.transferable).map(row => row.index)) })} /></div>
          {headings.map(([column, label]) => <div key={column} role="columnheader" aria-sort={sort.column !== column ? "none" : sort.asc ? "ascending" : "descending"}>
            <button aria-label={label} title={label} className="flex w-full items-center gap-1 text-left font-medium" onClick={() => order({ column, asc: sort.column === column ? !sort.asc : true })}>
              {column === "modified" ? <><span className="file-wide">{label}</span><span className="file-small">{t("日期", "Date")}</span></> : label}
              {sort.column === column && (sort.asc ? <ArrowUp size={12} /> : <ArrowDown size={12} />)}
            </button>
          </div>)}
        </div>
        <div className="relative" style={{ height: visible.length * rowHeight }}>
          {visible.slice(start, end).map((row, i) => {
            const folder = row.type !== "file"
            const Icon = row.type === "volume" ? HardDrive : folder ? Folder : File
            const checked = chosen.has(row.index)
            const time = row.modified != null && Math.abs(row.modified) < 253402300800 ? row.modified * 1000 : null
            const stamp = time == null ? "—" : date.format(time)
            const bytes = folder ? "—" : fileSize(row.size)
            return <div role="row" key={row.index} aria-rowindex={start + i + 2} draggable={sending && row.transferable}
              style={{ top: (start + i) * rowHeight, height: rowHeight }} className={cn(columns, "absolute inset-x-0 border-b text-xs hover:bg-surface", checked && "bg-selected hover:bg-selected")}
              onDragStart={e => {
                if (!sending || !row.transferable) { e.preventDefault(); return }
                drag.current = packet(checked ? selected : [row])
                e.dataTransfer.effectAllowed = "copy"
                e.dataTransfer.setData(format, drag.current.token)
              }} onDragEnd={() => { drag.current = null; hover(false) }}>
              <div role="cell"><input aria-label={t("选择 ", "Select ") + row.name} type="checkbox" checked={checked} disabled={!active || !row.transferable}
                onChange={e => toggle(row, start + i, (e.nativeEvent as MouseEvent).shiftKey)} /></div>
              <div role="cell" className="min-w-0">
                <button type="button" className="flex h-8 w-full min-w-0 items-center gap-2 text-left" disabled={!active}
                  onClick={e => folder ? void move({ action: "enter", index: row.index }) : toggle(row, start + i, e.shiftKey)}>
                  <Icon size={15} className={cn("shrink-0", folder ? "text-primary" : "text-muted-foreground")} />
                  <span dir="auto" className="truncate text-[13px]" title={row.name}>{row.name}</span>
                </button>
              </div>
              <span role="cell" className="truncate tabular-nums" title={bytes}>{bytes}</span>
              <span role="cell" className="truncate" title={row.label}>{folder ? t("文件夹", "Folder") : row.label}</span>
              <span role="cell" className="truncate text-muted-foreground" title={stamp} aria-label={stamp}>
                <span className="file-wide">{stamp}</span><span className="file-small">{time == null ? "—" : shortDate.format(time)}</span>
              </span>
            </div>
          })}
        </div>
      </div>
      {(failed || pane.busy || !complete || (!visible.length && !needsFolder)) && <p role="status" className="hint px-3 py-6 text-center">{failed ?
        t("列表已变化，请刷新。", "Listing changed. Refresh to try again.") : pane.busy || !complete ? t("正在读取…", "Loading…") :
          query ? t("找不到匹配的项目。", "No matches.") : t("暂无项目", "No items")}</p>}
    </div>
    {creating && <Dialog open onOpenChange={create}><DialogContent>
      <DialogHeader><DialogTitle>{t("新建文件夹", "New folder")}</DialogTitle><DialogDescription className="wrap-anywhere">{title} · {path}</DialogDescription></DialogHeader>
      <form className="space-y-3" onSubmit={async e => {
        e.preventDefault()
        if (await move({ action: "create", name })) { create(false); rename("") }
      }}>
        <TextField label={t("文件夹名称", "Folder name")} field="folder" value={name} onValue={rename} maxLength={255} />
        <Button type="submit" disabled={!name || pending}>{t("创建", "Create")}</Button>
      </form>
    </DialogContent></Dialog>}
  </section>
}

export function FileBrowser({ session, locked }: { session: FileSession; locked: boolean }) {
  const { run, t, confirm } = useDesktop()
  const drag = useRef<Drag | null>(null)
  const { local, remote } = session
  useEffect(() => { drag.current = null }, [session.id, session.local?.id, session.remote?.id])
  if (!local || !remote) return null
  const transfer = async ({ from, to, source, rows }: Drag) => {
    const upload = source === "local"
    const destination = upload ? remote : local
    const original = upload ? local : remote
    if (original!.id !== from || destination!.id !== to || !destination!.receive || !rows.length || locked) return
    const selection = selectionMask(original!.count, rows.map(r => r.index))
    if (!selection) return
    const label = upload ? t("上传", "Upload") : t("下载", "Download")
    const bytes = rows.reduce((sum, r) => sum + BigInt(r.size), 0n)
    const size = rows.some(r => r.type !== "file") ? t("目录大小将在传输前核实", "Folder sizes will be verified before transfer") : fileSize(bytes)
    const cost = session.price ? session.price.platform ? t("使用平台日配额", "Uses platform quota") : t("使用互助流量，按 1∶1 结算", "Uses community traffic at 1:1") : ""
    const names = rows.slice(0, 5).map(r => r.name).join("\n") + (rows.length > 5 ? "\n…" : "")
    if (!await confirm(label + " · " + rows.length + " · " + size, [session.title, destination!.path, names, cost].filter(Boolean).join("\n"), label)) return
    await run({ kind: "transferItems", data: { side: source, directory: from, destination: to, selection } })
  }
  return <div className="grid grid-cols-2 gap-3">
    <Directory pane={local} other={remote} side="local" drag={drag} locked={locked} transfer={transfer} />
    <Directory pane={remote} other={local} side="remote" drag={drag} locked={locked} transfer={transfer} />
  </div>
}
