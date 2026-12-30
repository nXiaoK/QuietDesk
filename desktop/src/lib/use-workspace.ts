import { useCallback, useEffect, useRef, useState } from "react"
import type { Failure } from "./rpc"
import { WorkspaceStream, type Update } from "./events"
import type { Action, Host, Navigation, Snapshot } from "./workspace"

export type Send = (action: Action) => Promise<boolean>
export type Translate = (zh: string, en: string) => string

export function useWorkspace(host: Host) {
  const [state, setState] = useState<Snapshot>()
  const [pending, setPending] = useState(false)
  const [failure, setFailure] = useState<Failure>()
  const problem = failure?.code
  const [disconnected, setDisconnected] = useState(false)
  const allowClose = useRef<() => Promise<boolean>>(async () => false)
  const openPage = useRef<(page: Navigation) => void>(() => {})
  const queued = useRef(false)
  const active = useRef<Promise<void> | null>(null)
  const stream = useRef(new WorkspaceStream())
  const [gap, setGap] = useState(false)
  const accept = useCallback((message: Snapshot | Update) => {
    const current = stream.current.accept(message)
    if (current) setState(current)
    setGap(stream.current.missing)
  }, [])
  const language = state?.language ?? navigator.language
  const english = !language.toLowerCase().startsWith("zh")
  const t = useCallback<Translate>((zh, en) => english ? en : zh, [english])

  // Only one request can reach the native controller at a time. A click during
  // a background refresh must not be dropped or replayed after a timeout.
  const send: Send = useCallback(async (action: Action) => {
    const refresh = action.kind === "refresh"
    if (queued.current || (refresh && active.current)) return false
    if (!refresh) {
      queued.current = true
      setPending(true)
      setFailure(undefined)
      if (active.current) await active.current
    }
    let success = false
    const task = host.call(action).then(snapshot => {
      success = true
      if (snapshot) accept(snapshot)
      if (refresh) setFailure(previous => previous?.code === "offline" || previous?.code === "browser" ? undefined : previous)
      setDisconnected(false)
    }, error => {
      if (refresh) setDisconnected(true)
      setFailure(typeof error === "object" && error && typeof error.code === "string" ? error :
        { code: typeof error === "string" ? error : "offline" })
    })
    active.current = task
    await task
    active.current = null
    if (!refresh) {
      queued.current = false
      setPending(false)
    }
    return success
  }, [host, accept])

  useEffect(() => {
    document.documentElement.lang = english ? "en" : "zh-Hans"
  }, [english])

  useEffect(() => {
    let live = true
    let cleanup: (() => void) | undefined
    async function start() {
      try {
        const off = await host.subscribe?.(event => { if (live) accept(event) },
          async () => live && !queued.current && await allowClose.current(),
          async page => {
            if (active.current) await active.current
            if (live) openPage.current(page)
          })
        if (!live) return off?.()
        cleanup = off
        await send({ kind: "refresh" })
      } catch (error) {
        if (!live) return
        setFailure({ code: typeof error === "string" ? error : "offline" })
        setDisconnected(true)
      }
    }
    void start()
    return () => { live = false; cleanup?.() }
  }, [host, send, accept])

  useEffect(() => {
    if (!gap || disconnected || pending) return
    // Give a delayed IPC reply a chance to fill the gap before requesting a baseline.
    const timer = window.setTimeout(async () => {
      if (active.current) await active.current
      if (stream.current.missing) void send({ kind: "refresh" })
    }, 180)
    return () => window.clearTimeout(timer)
  }, [gap, pending, disconnected, send, state])

  const ready = !!state
  useEffect(() => {
    if (ready) void host.presented().catch(() => setFailure({ code: "offline" }))
  }, [host, ready])

  const message = failure?.message || (problem === "browser" ? t("请从 QuietDesk 桌面应用打开工作台。", "Open the workspace from the QuietDesk desktop app.")
    : problem === "timeout" ? t("响应超时，请先核对操作结果。", "The request timed out. Check its result before retrying.")
    : problem === "busy" ? t("请先完成当前操作。", "Finish the current operation first.")
    : problem === "invalid" ? t("输入值不符合要求，请检查已标出的字段。", "Check the highlighted fields.")
    : problem === "stale" ? t("设备或会话已变化，请重新选择。", "The device or session changed. Select it again.")
    : problem === "failed" ? t("操作未完成，请在详细设置中检查。", "The operation failed. Check advanced settings.")
    : problem ? t("无法读取桌面状态。", "Cannot read desktop status.") : "")

  return { state, send, pending, disconnected, message, failure, allowClose, openPage, dismiss: () => setFailure(undefined), t }
}
