import { memo, useState } from "react"
import { Grid2X2, Monitor, Pause, Plus, RefreshCw, X } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import type { WallState, WallStep } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Input } from "./ui/input"
import { Thumbnail } from "./PrivateImage"

const Preview = memo(Thumbnail)

export function ScreenWall({ data }: { data: WallState }) {
  const { pending, run, t } = useDesktop()
  const [list, show] = useState(true)
  const [search, filter] = useState("")
  const active = data.tiles.some(tile => tile.active)
  const act = (step: WallStep, id?: string) => run({ kind: "wallAction", data: { step, id } })
  const devices = data.devices.filter(device => [device.name, device.nid, device.platform]
    .some(value => value.toLocaleLowerCase().includes(search.trim().toLocaleLowerCase())))
  return <div className="space-y-4 p-5 lg:p-7">
    <div className="flex flex-wrap items-center gap-2">
      <Grid2X2 size={18} />
      <strong className="me-auto tabular-nums">{data.tiles.length} / {data.limit} · {data.edge} px · {data.fps} fps</strong>
      <Button variant="outline" disabled={!active || pending} onClick={() => void act("pause")}><Pause />{t("全部暂停", "Pause all")}</Button>
      <Button variant="outline" aria-expanded={list} onClick={() => show(!list)}>{list ? t("隐藏设备列表", "Hide devices") : t("添加设备", "Add device")}</Button>
    </div>
    <p className="hint">{t("仅观看，需对方逐台同意。工作台失去焦点后暂停，恢复时需要再次授权。", "View only. Each device must approve. Losing focus pauses viewing and resuming requires fresh consent.")}</p>
    {data.error && <p className="text-destructive wrap-anywhere" role="alert">{data.error}</p>}
    <div className="flex flex-col gap-4 xl:flex-row">
      <div className="grid min-w-0 flex-1 content-start gap-3 [grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr))]">
        {data.tiles.map(item => <article key={item.id} className="panel space-y-2 p-3">
          <div className="flex items-center gap-2">
            <strong className="min-w-0 flex-1 truncate" title={item.name}>{item.name}</strong>
            <button className="icon-button" aria-label={t("移除", "Remove") + " " + item.name} disabled={pending}
              onClick={() => void act("remove", item.id)}><X size={15} /></button>
          </div>
          <Preview label={item.name} image={data.focused && item.active ? item.image : undefined}
            empty={data.focused ? t("暂无画面", "No video") : t("已暂停", "Paused")} />
          <div className="flex flex-wrap items-baseline gap-2 text-xs">
            <span className="min-w-0 flex-1 wrap-anywhere">{item.status}</span>
            {item.lastFrame && <span className="text-muted-foreground tabular-nums">{item.lastFrame}</span>}
          </div>
          <div className="flex flex-wrap gap-2">
            {!item.active && <Button size="sm" variant="outline" disabled={pending || !item.retry || !data.focused}
              onClick={() => void act("retry", item.id)}><RefreshCw />{t("重新请求", "Retry")}</Button>}
            <Button size="sm" variant="outline" disabled={pending || !item.control || !data.focused} onClick={() => void act("control", item.id)}>
              <Monitor />{t("打开控制", "Control")}</Button>
          </div>
        </article>)}
        {!data.tiles.length && <div className="panel grid min-h-40 place-items-center px-4 text-center text-sm text-muted-foreground">
          {t("从设备列表添加已开启共享的 Mac。", "Choose a sharing Mac from the device list.")}
        </div>}
      </div>
      {list && <section className="panel h-fit min-w-0 p-3 xl:sticky xl:top-2 xl:w-72">
        <Input type="search" value={search} aria-label={t("搜索可观看设备", "Find a device")} onChange={event => filter(event.currentTarget.value)}
          placeholder={t("搜索名称或 ID", "Search name or ID")} />
        <div className="mt-2 max-h-[62vh] divide-y overflow-auto">
          {devices.map(item => <div key={item.id} className="flex items-center gap-2 py-3">
            <div className="min-w-0 flex-1 wrap-anywhere">
              <strong>{item.name}</strong><p className="hint">{item.platform} · ID {item.nid}</p>
            </div>
            <Button size="sm" variant="outline" disabled={pending || !data.focused || !item.enabled || item.watching || data.tiles.length >= data.limit}
              onClick={() => void act("add", item.id)}>{item.watching ? t("已添加", "Added") : <><Plus />{t("添加", "Add")}</>}</Button>
          </div>)}
          {!devices.length && <p className="hint py-4 text-center">{t("暂无匹配的设备", "No matching devices")}</p>}
        </div>
      </section>}
    </div>
  </div>
}
