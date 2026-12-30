import { ArrowDown, ArrowUp, Download, FileText } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import type { DiagnosticDetail, DiagnosticState, DiagnosticStep, QualityMetrics, Volume } from "@/lib/rpc"
import { trafficSize } from "@/lib/traffic"
import { Card } from "./Controls"
import { DiagnosticTimeline } from "./DiagnosticTimeline"
import { Button } from "./ui/button"

function size(raw: string) {
  if (!/^\d{1,24}$/.test(raw)) return "—"
  const value = BigInt(raw)
  if (value < 1024n) return raw + " B"
  if (value < 1048576n) return (Number(value) / 1024).toFixed(2) + " KB"
  return trafficSize(value)
}

function Volumes({ items }: { items: Volume[] }) {
  const { t } = useDesktop()
  return <div className="divide-y">{items.map(({ name, sent, received }, i) => {
    const valid = [sent, received].every(raw => /^\d{1,24}$/.test(raw))
    return <div className="flex flex-wrap items-center gap-3 py-2 tabular-nums" key={i}>
      <span className="min-w-40 flex-1 wrap-anywhere">{name}</span>
      <span title={sent + " B"} className="inline-flex items-center gap-1"><ArrowUp size={14} aria-label={t("发送", "Sent")} />{size(sent)}</span>
      <span title={received + " B"} className="inline-flex items-center gap-1"><ArrowDown size={14} aria-label={t("接收", "Received")} />{size(received)}</span>
      {valid && <strong className="min-w-24 text-end" title={String(BigInt(sent) + BigInt(received)) + " B"}>{size(String(BigInt(sent) + BigInt(received)))}</strong>}
    </div>
  })}</div>
}

function Metrics({ data, detail }: { data: QualityMetrics; detail?: DiagnosticDetail }) {
  const { t } = useDesktop()
  const value = (metric: number | null | undefined, unit: string) => metric == null ? "—" : metric.toFixed(2) + " " + unit
  const rows = [
    [t("持续时间", "Duration"), value(data.duration, "s")], [t("流量", "Traffic"), size(data.bytes)],
    [t("解码帧数", "Frames"), String(data.frames)], [t("活跃帧率", "Active frame rate"), value(data.fps, "fps")],
    [t("平均控制 RTT", "Mean control RTT"), value(data.rtt, "ms")], [t("平均视频 RTT", "Mean UDP video RTT"), value(data.udp, "ms")],
    [t("UDP 分片丢失率", "UDP fragment loss"), value(data.loss, "%")], [t("吞吐量", "Throughput"), value(data.throughput, "Mbps")],
  ]
  if (detail) rows.push(
    [t("帧率标准差", "Frame rate deviation"), value(detail.variation, "fps")], [t("活跃帧率 P10", "Active frame rate P10"), value(detail.low, "fps")],
    [t("帧率骤降次数", "Frame rate drops"), String(detail.drops)], [t("静止时长", "Idle time"), value(detail.idle, "s")],
    [t("中继流量占比", "Relayed traffic"), value(detail.relayed, "%")], [t("打洞节省中继流量", "Relay savings"), value(detail.saved, "%")],
  )
  return <dl className="grid grid-cols-2 gap-3 lg:grid-cols-4">{rows.map(([name, text]) =>
    <div key={name}><dt className="hint">{name}</dt><dd className="font-semibold tabular-nums">{text}</dd></div>)}</dl>
}

function Details({ data }: { data: DiagnosticDetail }) {
  const { t } = useDesktop()
  return <>
    {!!data.timeline.length && <Card title={t("质量时间线", "Quality timeline")}>
      <DiagnosticTimeline key={data.id} t={t} label={t("采样区间", "Time interval")} samples={data.timeline} />
    </Card>}
    <Card title={t("全程统计", "Overview")}><Metrics data={data.overview} detail={data} /></Card>
    {!!data.paths.length && <Card title={t("路径流量", "Traffic by path")}><Volumes items={data.paths} /></Card>}
    {!!data.channels.length && <Card title={t("通道流量", "Traffic by channel")}><Volumes items={data.channels} /></Card>}
    {data.segments.map((segment, i) => <Card key={i} title={segment.name} hint={segment.detail}><Metrics data={segment.metrics} /></Card>)}
  </>
}

export function Diagnostics({ data }: { data: DiagnosticState }) {
  const { t, run, pending, confirm } = useDesktop()
  const { preview, detail, addresses } = data
  const busy = pending || data.saving
  const act = async (step: DiagnosticStep, id?: string) => {
    if (step === "clear" && !await confirm(t("删除所有本机连接报告？", "Delete all local connection reports?"))) return
    if (step === "clearIncident" && !await confirm(t("清除本机异常记录？", "Clear local incident?"),
      t("清除后无法恢复，已导出的文件会保留。", "This cannot be undone. Exported reports will remain."))) return
    if (step === "remove" && !await confirm(t("删除此报告？", "Delete this report?"), data.reports.find(item => item.id === id)?.name)) return
    await run({ kind: "diagnostic", data: { step, id } })
  }
  const anonymous = t("匿名诊断报告", "Anonymous diagnostics")
  if (preview != null || detail) return <div className="page">
    <Card title={detail?.name ?? anonymous} hint={detail?.context ?? t("未采集的字段留空。仅导出下方预览内容。", "Unmeasured fields are empty. Only the preview below will be saved.")}>
      <div className="flex flex-wrap gap-2">
        <Button disabled={busy} variant="outline" onClick={() => void act("list")}>{t("全部记录", "All records")}</Button>
        {detail ? <Button disabled={busy} variant="outline" onClick={() => void act("copy", detail.id)}>{t("复制报告摘要", "Copy summary")}</Button> :
          <Button disabled={busy} variant="outline" onClick={() => void act("refresh")}>{t("刷新预览", "Refresh preview")}</Button>}
        <Button disabled={busy} onClick={() => void act("exportJson", detail?.id)}><Download />{t("导出 JSON…", "Export JSON…")}</Button>
      </div>
      {preview != null && <pre className="max-h-[56vh] select-text overflow-auto rounded-lg bg-surface p-3 text-xs whitespace-pre-wrap wrap-anywhere">{preview}</pre>}
    </Card>
    {detail && <Details data={detail} />}
  </div>
  return <div className="page">
    {data.error && <p role="alert" className="text-destructive">{data.error}</p>}
    <Card title={anonymous} hint={data.incident ? t("最近一次主控连接及本机异常记录，GPU 使用率未知。", "Latest viewer connection and local incident, if any. GPU utilization is unknown.") :
      t("预览最近一次主控连接的匿名数据。", "Preview anonymous data from the last viewer connection.")}>
      <Button disabled={busy} onClick={() => void act("preview")}><FileText />{t("预览", "Preview")}</Button>
    </Card>
    {data.incident && <Card title={t("本机异常记录", "Local incident")} hint={data.incident}>
      <div className="flex flex-wrap gap-2">
        {data.clearable && <Button variant="destructive" disabled={busy} onClick={() => void act("clearIncident")}>{t("清除本机异常记录", "Clear local incident")}</Button>}
        {data.bootReports && <Button variant="outline" disabled={busy} onClick={() => void act("bootReports")}>{t("无人值守诊断…", "Boot reports…")}</Button>}
      </div>
    </Card>}
    {(addresses || data.reports.length > 0) && <Card title={t("连接诊断报告", "Connection reports")}
      hint={data.reports.length ? undefined : t("暂无报告", "No reports")}
      extra={data.reports.length > 0 && <Button disabled={busy} variant="outline" onClick={() => void act("clear")}>{t("清空报告", "Clear reports")}</Button>}>
      <div className="divide-y">{data.reports.map(item => <div className="flex items-center gap-2 py-2" key={item.id}>
        <div className="min-w-0 flex-1 wrap-anywhere"><strong>{item.name || t("远程连接", "Remote connection")}</strong><p className="hint">{item.detail}</p></div>
        <Button disabled={busy} variant="outline" onClick={() => void act("details", item.id)}>{t("详情", "Details")}</Button>
        <Button disabled={busy} variant="outline" onClick={() => void act("remove", item.id)}>{t("删除", "Delete")}</Button>
      </div>)}</div>
    </Card>}
    {addresses && <Card title={t("地址流量", "Traffic by address")} hint={addresses.total ?
      (addresses.offset + 1) + " – " + (addresses.offset + addresses.rows.length) + " / " + addresses.total : t("暂无流量记录", "No traffic records")}>
      <Volumes items={addresses.rows} />
      {addresses.total > addresses.rows.length && <div className="flex justify-end gap-2">
        <Button disabled={busy || !addresses.offset} variant="outline" onClick={() => void act("previous")}>{t("上一页", "Previous")}</Button>
        <Button disabled={busy || addresses.offset + addresses.rows.length >= addresses.total} variant="outline" onClick={() => void act("next")}>{t("下一页", "Next")}</Button>
      </div>}
    </Card>}
  </div>
}
