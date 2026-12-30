import { useState } from "react"
import { Star, Trophy } from "lucide-react"
import { Button } from "@/components/ui/button"
import { useDesktop } from "@/lib/controller"
import type { RelayHub } from "@/lib/rpc"
import { filterPlaza, percent, trafficSize } from "@/lib/traffic"
import { Card, Select } from "./Controls"

export function Plaza({ hub, locked, regions }: { hub: RelayHub; locked: boolean; regions: string[] }) {
  const { t, run } = useDesktop()
  const [region, locate] = useState("")
  const [latency, limit] = useState("0")
  const [load, cap] = useState("0")
  const [up, minimum] = useState("0")
  const [order, sort] = useState("favorite")
  const selected = regions.includes(region) ? region : ""
  const rows = filterPlaza(hub.plaza, selected, Number(latency), Number(load), Number(up), order)
  const all = t("不限", "Any")
  return <Card title={t("社区节点广场", "Community relays")}
    hint={t("仅展示通过准入的节点。收藏和地区偏好会影响自动选路，拥堵时会自动切换。", "Only eligible nodes appear here. Favorites and preferred regions influence routing without preventing fallback.")}
    extra={<Button size="sm" variant="ghost" disabled={locked} onClick={() => void run({ kind: "webTarget", data: { section: "plaza" } })}>{t("在网页查看", "View on web")}</Button>}>
    <div className="grid grid-cols-2 gap-3 md:grid-cols-3 xl:grid-cols-5">
      <Select label={t("地区筛选", "Filter region")} field="filterRegion" value={selected} onChange={locate}>
        <option value="">{all}</option>{regions.map(name => <option key={name}>{name}</option>)}
      </Select>
      <Select label={t("延迟上限", "Max latency")} field="latency" value={latency} onChange={limit}>
        <option value="0">{all}</option>{[50, 100, 200].map(ms => <option key={ms} value={ms}>{ms} ms</option>)}
      </Select>
      <Select label={t("负载上限", "Max load")} field="load" value={load} onChange={cap}>
        <option value="0">{all}</option>{[25, 50, 75].map(n => <option key={n} value={n}>{n}%</option>)}
      </Select>
      <Select label={t("7 日在线率下限", "Min 7d uptime")} field="uptime" value={up} onChange={minimum}>
        <option value="0">{all}</option>{[90, 95, 99].map(n => <option key={n} value={n}>{n}%</option>)}
      </Select>
      <Select label={t("排序", "Order")} field="order" value={order} onChange={sort}>
        <option value="favorite">{t("收藏优先", "Favorites first")}</option><option value="rtt">{t("延迟最低", "Latency")}</option>
        <option value="load">{t("负载最低", "Load")}</option><option value="uptime">{t("30 日在线率最高", "30d uptime")}</option>
      </Select>
    </div>
    <div className="max-h-[420px] overflow-auto rounded-lg border">
      <table className="w-full text-left text-[13px] tabular-nums">
        <thead className="sticky top-0 bg-surface text-xs text-muted-foreground"><tr>
          {[t("昵称与地区", "Name / Region"), t("延迟", "RTT"), t("负载", "Load"), t("在线率 7 / 30 日", "Uptime 7d / 30d"), t("协议", "Protocol"), t("收藏", "Favorite")].map(label =>
            <th key={label} scope="col" className="px-3 py-2.5 font-medium whitespace-nowrap">{label}</th>)}
        </tr></thead>
        <tbody className="divide-y">{rows.map(n => <tr key={n.id} className="hover:bg-accent/50">
          <td className="min-w-36 px-3 py-2.5 wrap-anywhere"><strong>{n.nickname}</strong><p className="hint">{[n.region, n.carrier].filter(Boolean).join(" · ")}</p></td>
          <td className="px-3 whitespace-nowrap">{n.rttUs == null ? "—" : (n.rttUs / 1000).toFixed(1) + " ms"}</td>
          <td className="px-3">{percent(n.load)}</td>
          <td className="px-3 whitespace-nowrap">{percent(n.uptime7)} / {percent(n.uptime30)}</td>
          <td className="px-3">{n.udp ? "UDP/TCP" : "TCP"}</td>
          <td className="px-3"><Button size="icon-sm" variant="ghost" aria-pressed={n.favorite} disabled={locked}
            aria-label={(n.favorite ? t("取消收藏", "Unfavorite") : t("收藏", "Favorite")) + " " + n.nickname}
            onClick={() => void run({ kind: "favoriteRelay", data: { id: n.id, revision: hub.preferences.revision, enabled: !n.favorite } })}>
            <Star className={n.favorite ? "fill-amber-400 text-amber-500" : ""} />
          </Button></td>
        </tr>)}</tbody>
      </table>
      {!rows.length && <p className="hint p-5 text-center">{hub.plaza.length ? t("没有符合条件的节点。", "No matches.") : t("暂无符合准入条件的社区节点。", "No community nodes are eligible right now.")}</p>}
    </div>
    {!!hub.leaders.length && <div className="space-y-2"><h3 className="flex items-center gap-2 font-medium"><Trophy size={15} />
      {t("近 30 天匿名贡献榜", "Anonymous contributors · 30 days")}</h3>
      <ol className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">{hub.leaders.map((leader, i) =>
        <li key={leader.alias} className="flex flex-wrap items-center gap-2 rounded-md bg-surface px-3 py-2 text-xs">
          <span className="text-muted-foreground">{i + 1}</span><code>{leader.alias}</code>
          <strong className="ml-auto tabular-nums">{trafficSize(leader.bytes)}</strong>
        </li>)}</ol></div>}
  </Card>
}
