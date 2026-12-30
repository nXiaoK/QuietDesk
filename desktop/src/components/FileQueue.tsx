import { useState } from "react"
import { ChevronLeft, ChevronRight, ChevronDown, ChevronUp, Download, LoaderCircle, Upload } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import { fileSize } from "@/lib/file-rows"
import type { FileCenter, FileList, FileProgress, FileTaskStep } from "@/lib/rpc"
import { Button } from "./ui/button"

export function Pages({ count, offset, list }: { count: number; offset: number; list: FileList }) {
  const { t, run, pending } = useDesktop()
  if (count <= 32) return null
  return <div className="flex items-center gap-2 text-xs tabular-nums">
    <Button variant="ghost" size="icon-xs" disabled={pending || !offset} aria-label={t("上一页", "Previous page")}
      onClick={() => void run({ kind: "filePage", data: { list, offset: offset - 32 } })}><ChevronLeft /></Button>
    {offset + 1}–{Math.min(offset + 32, count)} / {count}
    <Button variant="ghost" size="icon-xs" disabled={pending || offset + 32 >= count} aria-label={t("下一页", "Next page")}
      onClick={() => void run({ kind: "filePage", data: { list, offset: offset + 32 } })}><ChevronRight /></Button>
  </div>
}

export function FileQueue({ data }: { data: FileCenter }) {
  const { t, run, pending, confirm } = useDesktop()
  const q = data.queue
  const [compact, collapse] = useState(() => !!window.matchMedia?.("(max-height: 620px)").matches)
  const first = q.tasks.find(task => task.progress === "transferring" || task.progress === "preparing")
  const problem = q.tasks.find(task => task.progress === "interrupted" || task.progress === "failed")
  const states: Record<FileProgress, string> = {
    queued: t("排队中", "Queued"), preparing: t("准备中", "Preparing"), transferring: t("传输中", "Transferring"),
    paused: t("已暂停", "Paused"), interrupted: t("已中断 · 待复核", "Interrupted · review required"),
    completed: t("已完成", "Completed"), failed: t("失败", "Failed"), cancelled: t("已取消", "Cancelled"),
  }
  const labels: Record<FileTaskStep, string> = { start: t("继续", "Resume"), pause: t("暂停", "Pause"), recover: t("复核并恢复", "Review and resume"),
    cancel: t("取消", "Cancel"), remove: t("移除", "Remove") }
  return <section className="mx-3 mb-2 shrink-0 rounded-xl border bg-background shadow-sm lg:mx-5 lg:mb-4" aria-label={t("传输队列", "Transfer queue")}>
    <div className="flex flex-wrap items-center gap-2 px-4 py-2">
      <h2 className="mr-auto text-sm font-semibold">
        <button className="flex items-center gap-2" disabled={!q.count} aria-expanded={!compact} onClick={() => collapse(!compact)}>
          {!!q.count && (compact ? <ChevronUp size={16} /> : <ChevronDown size={16} />)}
          {t("传输队列", "Transfer queue")} · {q.count}
        </button>
      </h2>
      {compact && problem && <span className="max-w-44 truncate text-xs text-destructive" title={problem.problem ?? problem.name}>{states[problem.progress]} · {problem.name}</span>}
      {compact && first && <><span className="max-w-40 truncate text-xs" dir="auto" title={first.name}>{first.name}</span>
        <progress className="h-1.5 w-28 accent-primary" aria-label={first.name} max={Number(first.total) || 1}
          value={Number(first.total) > 0 && first.transferred != null ? Number(first.transferred) : undefined} /></>}
      {!compact && <>
        <Pages list="queue" count={q.count} offset={q.offset} />
        {([["startAll", t("全部继续", "Resume all")], ["pauseAll", t("全部暂停", "Pause all")],
          ["cancelAll", t("全部取消", "Cancel all")], ["clearFinished", t("清除已完成", "Clear finished")]] as const).map(([step, label]) =>
            data.actions.includes(step) && <Button size="xs" variant="ghost" key={step} disabled={pending} onClick={async () => {
              if (step === "cancelAll" && !await confirm(t("取消所有未完成的传输？", "Cancel unfinished transfers?"))) return
              await run({ kind: "fileAction", data: { step } })
            }}>{label}</Button>)}
      </>}
    </div>
    {!compact && <div className="max-h-[22vh] divide-y overflow-y-auto">
      {q.tasks.map(task => {
        const total = Number(task.total), done = Number(task.transferred)
        const Icon = task.upload == null ? LoaderCircle : task.upload ? Upload : Download
        const running = task.progress === "preparing" || task.progress === "transferring"
        return <div className="flex flex-wrap items-center gap-3 border-t px-4 py-2.5" key={task.id}>
          <Icon className={task.upload == null && running ? "animate-spin" : "text-muted-foreground"} size={16} />
          <div className="min-w-0 flex-1 basis-44">
            <p className="truncate text-[13px] font-medium" dir="auto" title={task.name}>{task.name}</p>
            <p className="flex flex-wrap items-center gap-x-2 text-xs text-muted-foreground tabular-nums">
              <span>{states[task.progress]}</span>
              {task.transferred != null && <span>{fileSize(task.transferred)}{task.total != null && " / " + fileSize(task.total)}</span>}
              {!!task.speed && task.speed > 0 && <span>{fileSize(String(Math.round(task.speed)))}/s</span>}
            </p>
            {task.problem && <p className="text-xs text-destructive wrap-anywhere">{task.problem}</p>}
          </div>
          {running && <progress className="h-1.5 w-32 accent-primary" aria-label={task.name}
            max={total > 0 ? total : 1} value={total > 0 && Number.isFinite(done) ? Math.min(done, total) : undefined} />}
          <div className="flex flex-wrap gap-1">{task.steps.map(step => <Button key={step} size="xs" variant="outline"
            disabled={pending} onClick={async () => {
              if (step === "cancel" && !await confirm(t("取消此传输？", "Cancel this transfer?"), task.name)) return
              if (step === "recover" && !await confirm(t("复核并恢复传输？", "Review and resume transfer?"),
                [task.name, task.source, task.destination].filter(Boolean).join("\n"))) return
              await run({ kind: "fileTask", data: { id: task.id, step } })
            }}>{labels[step]}</Button>)}</div>
        </div>
      })}
    </div>}
  </section>
}
