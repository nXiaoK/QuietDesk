import { useState } from "react"
import type { TimelineSample } from "@/lib/rpc"
import type { Translate } from "@/lib/use-workspace"

type Metric = "fps" | "rtt" | "udp" | "loss" | "throughput"

export function DiagnosticTimeline({ label, samples, t }: { label: string; samples: TimelineSample[]; t: Translate }) {
  const [metric, choose] = useState<Metric>("fps")
  const [cursor, select] = useState<number>()
  const index = Math.min(cursor ?? samples.length - 1, samples.length - 1)
  const current = samples[index]
  if (!current) return null
  const options: [Metric, string, string][] = [
    ["fps", t("帧率", "Frame rate"), "fps"], ["rtt", t("控制 RTT", "Control RTT"), "ms"],
    ["udp", t("视频 RTT", "Video RTT"), "ms"], ["loss", t("丢包率", "Loss"), "%"],
    ["throughput", t("吞吐量", "Throughput"), "Mbps"],
  ]
  const format = (value: number | null | undefined, unit: string) => value == null ? "—" : value.toFixed(2) + " " + unit
  const unit = options.find(([key]) => key === metric)![2]
  const duration = Math.max(0.001, samples.at(-1)!.end)
  const peak = samples.reduce((max, row) => Math.max(max, row[metric] ?? 0, metric === "fps" ? row.high ?? 0 : 0), 0)
  const x = (time: number) => 640 * time / duration
  const y = (value: number) => 110 - 102 * value / (peak || 1)
  const span = (row: TimelineSample) => row.start.toFixed(1) + " – " + row.end.toFixed(1) + " s"
  const paths = [...new Set(samples.map(row => row.path))]
  const colors = ["#1f83da", "#13a283", "#a479d7", "#d39336", "#c96591"]
  return <div className="space-y-3">
    <div className="flex flex-wrap gap-1" role="group" aria-label={t("图表指标", "Chart metric")}>
      {options.map(([key, text]) => <button type="button" key={key} aria-pressed={metric === key} onClick={() => choose(key)}
        className="rounded-md px-2.5 py-1.5 text-[13px] hover:bg-surface aria-pressed:bg-selected aria-pressed:text-selection-ink">{text}</button>)}
    </div>
    <div className="flex flex-wrap items-baseline justify-between gap-2">
      <strong className="text-xl tabular-nums">{format(current[metric], unit)}</strong>
      {metric === "fps" && current.low != null && current.high != null && <span className="hint tabular-nums">
        {t("范围", "Range")} · {current.low.toFixed(1)} – {current.high.toFixed(1)} fps
      </span>}
      <span className="hint tabular-nums">{span(current)}</span>
    </div>
    <svg className="h-36 w-full touch-none" viewBox="0 0 640 132" preserveAspectRatio="none" aria-hidden
      onPointerDown={event => {
        const bounds = event.currentTarget.getBoundingClientRect()
        const time = duration * (event.clientX - bounds.left) / bounds.width
        const found = samples.findIndex(row => time <= row.end)
        select(found < 0 ? samples.length - 1 : found)
      }}>
      {[8, 42, 76, 110].map(at => <line key={at} stroke="var(--border)" x1={0} x2={640} y1={at} y2={at} />)}
      {samples.map((row, i) => {
        const start = x(row.start), end = x(row.end)
        const width = Math.max(0.5, end - start)
        const value = row[metric]
        return <g key={i}>
          {metric === "fps" && row.high != null && row.low != null &&
            <rect x={start} y={y(row.high)} width={width} height={Math.max(0, y(row.low) - y(row.high))} fill="var(--primary)" opacity=".22" />}
          {value != null && <>
            <rect x={start} y={y(value)} width={width} height={110 - y(value)} fill="var(--primary)" opacity={index === i ? ".32" : ".09"} />
            <line x1={start} x2={end} y1={y(value)} y2={y(value)} stroke="var(--primary)" strokeWidth="2" />
          </>}
          {row.path && <rect x={start} y={119} width={width} height={6} fill={colors[paths.indexOf(row.path) % colors.length]} />}
        </g>
      })}
      <line x1={x((current.start + current.end) / 2)} x2={x((current.start + current.end) / 2)} y1={4} y2={129} stroke="currentColor" strokeDasharray="3 2" />
    </svg>
    <div className="flex items-center gap-3">
      <span className="hint">0 s</span>
      <input className="min-w-0 flex-1 accent-primary" type="range" aria-label={label} aria-valuetext={span(current)}
        min={0} max={samples.length - 1} value={index} onChange={event => select(event.target.valueAsNumber)} />
      <span className="hint tabular-nums">{duration.toFixed(1)} s</span>
    </div>
    <div aria-live="polite" className="flex flex-wrap items-center gap-2 text-[13px]">
      {current.path && <span className="size-2 rounded-full" style={{ background: colors[paths.indexOf(current.path) % colors.length] }} />}
      <span className="wrap-anywhere">{current.path || "—"}</span>
      {current[metric] == null && <span className="hint">{t("此区间没有采样", "No sample for this interval")}</span>}
    </div>
  </div>
}
