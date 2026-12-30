import { CheckCircle, Gauge, Play, SkipForward, Square } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import type { BenchmarkArchive, BenchmarkPhase, BenchmarkRequest, BenchmarkRoute, BenchmarkState } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, Select, Toggle } from "./Controls"

function useBench() {
  const { run, pending, t, confirm } = useDesktop()
  const act = async (data: BenchmarkRequest) => run({ kind: "benchmarkAction", data })
  return { act, pending, t, confirm }
}

function Archive({ archive, running }: { archive: BenchmarkArchive; running: boolean }) {
  const { act, t, pending, confirm } = useBench()
  const { revision, offset, total, everything } = archive
  const clear = async (target?: string) => {
    const question = target ? t("删除这次测试？", "Delete this test?") :
      everything ? t("删除全部历史实测结果？", "Delete all past results?") : t("删除当前设备的历史测试？", "Clear results for the selected device?")
    if (await confirm(question)) await act({ step: target ? "deleteRun" : "clearRuns", id: target, revision })
  }
  return <Card title={t("历史测试", "Past tests")}
    hint={total ? (offset + 1) + " – " + (offset + archive.results.length) + " / " + total : t("暂无记录", "No records")}>
    <div className="grid items-end gap-3 md:grid-cols-[1fr_auto]">
      <Select field="scope" label={t("设备", "Device")} value={archive.filter} disabled={pending} onChange={id => void act({ step: "filter", id })}>
        {archive.scopes.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
      </Select>
      <Button variant="outline" disabled={pending || running || !total} onClick={() => void clear()}>
        {everything ? t("清空历史", "Clear history") : t("清除此设备历史", "Clear device history")}</Button>
    </div>
    {!!archive.assessment.length && <div className="space-y-2 rounded-lg bg-surface p-4">
      <strong>{t("综合评估", "Historical assessment")}</strong>
      {archive.assessment.map((entry, index) => <p key={index} className="wrap-anywhere">{entry}</p>)}
    </div>}
    <div className="divide-y">{archive.results.map(item => <div key={item.id} className="flex items-start gap-3 py-3">
      <div className="min-w-0 flex-1 wrap-anywhere"><strong>{item.name}</strong><span className="hint ms-2">{item.date}</span>
        {item.entries.map((entry, i) => <p className="hint" key={i}>{entry}</p>)}
        {item.recommendation && <p className="mt-2">{item.recommendation}</p>}</div>
      <Button variant="outline" size="sm" disabled={pending || running} onClick={() => void clear(item.id)}>{t("删除", "Delete")}</Button>
    </div>)}</div>
    {total > archive.results.length && <div className="flex justify-end gap-2">
      <Button variant="outline" disabled={pending || !offset} onClick={() => void act({ step: "previous", revision })}>{t("上一页", "Previous")}</Button>
      <Button variant="outline" disabled={pending || offset + archive.results.length >= total} onClick={() => void act({ step: "next", revision })}>{t("下一页", "Next")}</Button>
    </div>}
  </Card>
}

function RouteResult({ item, running, session }: { item: BenchmarkRoute; running: boolean; session: boolean }) {
  const { t, pending, act } = useBench()
  const phases: Record<BenchmarkPhase, string> = {
    ready: t("等待测试", "Waiting"), connecting: t("连接中", "Connecting"), measuring: t("测量中", "Measuring"),
    completed: t("已完成", "Completed"), failed: t("测试失败", "Failed"), skipped: t("已跳过", "Skipped"),
  }
  const text = [
    item.rtt == null ? "" : (session ? "RTT" : t("探测耗时", "Probe time")) + " " + item.rtt.toFixed(1) + " ms",
    item.jitter == null ? "" : t("抖动", "Jitter") + " " + item.jitter.toFixed(1) + " ms",
    item.replies != null && item.attempts ? t("成功", "Succeeded") + " " + item.replies + "/" + item.attempts : "",
    item.fps == null ? "" : item.fps.toFixed(1) + " FPS", item.mbps == null ? "" : item.mbps.toFixed(2) + " Mbps",
  ].filter(Boolean)
  return <div className="space-y-2 border-t pt-4">
    <Toggle disabled={pending || running} label={item.name} checked={item.selected}
      onChange={selected => void act({ step: "select", id: item.id, selected })} />
    <div className="flex flex-wrap items-center gap-2">
      <span className={item.phase === "failed" ? "text-destructive" : "inline-flex items-center gap-1"}>
        {item.phase === "completed" && <CheckCircle size={14} />}{phases[item.phase]}</span>
      {item.elapsed != null && item.duration != null && <span className="tabular-nums">{Math.floor(item.elapsed)} / {item.duration} s</span>}
      <strong className="tabular-nums">{text.join(" · ")}</strong>
      {item.connectable && <Button className="ms-auto" variant="outline" size="sm" disabled={pending || running}
        onClick={() => void act({ step: "connect", id: item.id })}>{t("使用此线路", "Connect on this route")}</Button>}
    </div>
    {item.note && <p className="hint wrap-anywhere">{item.note}</p>}
  </div>
}

export function RouteBenchmark({ data }: { data: BenchmarkState }) {
  const { act, t, confirm, pending } = useBench()
  const { running, routes, archive } = data
  const session = data.kind === "session"
  const measuring = routes.find(item => item.phase === "measuring")
  const count = routes.filter(item => item.selected).length
  const start = async () => {
    const message = session ? t("将逐条发起真实连接并测量画质和流量，可能消耗互助流量。", "Each route opens a live session to measure quality and traffic. Relay credit may be used.") :
      t("将依次探测所选目标的连通性和耗时。", "Each selected endpoint will be contacted to measure reachability and elapsed time.")
    if (await confirm(t("开始线路实测？", "Start route test?"), message, t("开始", "Start"))) await act({ step: "start" })
  }
  return <div className="page">
    {data.error && <p role="alert" className="text-destructive wrap-anywhere">{data.error}</p>}
    <Card title={session ? t("测试设备", "Test device") : t("网络连通性", "Network reachability")} hint={data.title}>
      {(session || data.targets.length > 0) && <Select field="target" label={t("目标", "Target")} disabled={running || pending}
        value={data.target ?? ""} onChange={id => void act({ step: "prepare", id: id || undefined })}>
        <option value="">{session ? t("当前连接草稿", "Current draft") : t("全部线路", "All routes")}</option>
        {data.targets.map(target => <option key={target.id} value={target.id}>{target.name}</option>)}
      </Select>}
      <Button variant="outline" disabled={running || pending} onClick={() => void act({ step: "reload" })}>{t("刷新线路", "Refresh routes")}</Button>
    </Card>
    <Card title={t("测试计划", "Test plan")} hint={data.notes.join("\n")}>
      {running ? <div className="flex flex-wrap items-center gap-2">
        <Gauge /><strong className="me-auto">{t("已完成或失败", "Finished or failed")} {data.finished} / {count}</strong>
        <Button variant="outline" disabled={pending || (!session && !measuring)} onClick={() => void act({ step: "skip", id: measuring?.id })}><SkipForward />{t("跳过当前线路", "Skip route")}</Button>
        <Button variant="destructive" disabled={pending} onClick={() => void act({ step: "stop" })}><Square />{t("停止测试", "Stop test")}</Button>
      </div> : <>
        <Select field="duration" label={t("每条线路时长", "Duration per route")} value={data.duration} disabled={pending}
          onChange={value => void act({ step: "duration", value: Number(value) })}>
          {data.durations.map(duration => <option key={duration} value={duration}>{duration} s</option>)}
        </Select>
        <div className="flex flex-wrap gap-2">
          <Button variant="outline" disabled={pending || !routes.length} onClick={() => void act({ step: "selectAll" })}>{t("全选", "Select all")}</Button>
          <Button variant="outline" disabled={pending || !routes.some(r => !r.relay)} onClick={() => void act({ step: "direct" })}>{t("仅直连", "Direct only")}</Button>
          <Button variant="outline" disabled={pending || !routes.some(r => r.relay)} onClick={() => void act({ step: "relay" })}>{t("仅中继", "Relays only")}</Button>
          <Button className="ms-auto" disabled={pending || !count} onClick={() => void start()}><Play />{t("开始实测", "Start test")} · {count}</Button>
        </div>
      </>}
      {data.telemetry && <p role="status" className="wrap-anywhere">{data.telemetry}</p>}
      {data.recommendation && <p className="rounded-lg bg-selected p-3 text-selection-ink wrap-anywhere">{data.recommendation}</p>}
      {routes.map(item => <RouteResult key={item.id} item={item} running={running} session={session} />)}
    </Card>
    {archive && <Archive archive={archive} running={running} />}
  </div>
}
