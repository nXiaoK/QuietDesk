import { createContext, useCallback, useContext, useEffect, useId, useRef, useState, type ReactNode } from "react"
import { Button } from "@/components/ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog"
import type { Failure, Operation } from "./rpc"
import type { Send, Translate } from "./use-workspace"
import type { Snapshot, Host } from "./workspace"

type Confirm = (title: string, description?: string, accept?: string) => Promise<boolean>
export type Controller = {
  state: Snapshot
  readDirectory?: Host["readDirectory"]
  send: Send
  run: (operation: Operation) => Promise<boolean>
  pending: boolean
  t: Translate
  failure?: Failure
  dismiss: () => void
  confirm: Confirm
  mark: (id: string, value: boolean) => void
}

export const WorkspaceContext = createContext<Controller | null>(null)

export function useDesktop() {
  const context = useContext(WorkspaceContext)
  if (!context) throw Error("Missing workspace controller")
  return context
}

type Question = { title: string; description?: string; accept?: string; resolve: (yes: boolean) => void }

export function useDecisions(t: Translate) {
  const dirty = useRef(new Set<string>())
  const [question, show] = useState<Question>()
  const active = useRef<Question | null>(null)
  const mark = useCallback((id: string, value: boolean) => {
    if (value) dirty.current.add(id)
    else dirty.current.delete(id)
  }, [])
  const confirm = useCallback<Confirm>((title, description, accept) => new Promise(resolve => {
    if (active.current) return resolve(false)
    active.current = { title, description, accept, resolve }
    show(active.current)
  }), [])
  const answer = (yes: boolean) => {
    const current = active.current
    active.current = null
    show(undefined)
    current?.resolve(yes)
  }
  useEffect(() => () => { active.current?.resolve(false) }, [])
  const mayLeave = async (assisting = false) => {
    if (active.current) return false
    if (!dirty.current.size && !assisting) return true
    return confirm(assisting ? t("结束临时协助并离开？", "End this assistance session?") : t("放弃未保存的修改？", "Discard unsaved changes?"),
      dirty.current.size ? t("离开此页会丢失未保存的修改。", "Unsaved changes on this page will be lost.") :
        t("当前协助连接将会断开。", "This connection will close."),
      assisting ? t("结束协助", "End assistance") : t("放弃修改", "Discard"))
  }
  const prompt = question && <Dialog open onOpenChange={open => { if (!open) answer(false) }}>
    <DialogContent>
      <DialogHeader>
        <DialogTitle>{question.title}</DialogTitle>
        <DialogDescription className="whitespace-pre-line wrap-anywhere">{question.description || t("请确认此操作。", "Confirm this action.")}</DialogDescription>
      </DialogHeader>
      <DialogFooter>
        <Button variant="outline" onClick={() => answer(false)}>{t("取消", "Cancel")}</Button>
        <Button onClick={() => answer(true)}>{question.accept ?? t("确认", "Confirm")}</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>
  return { confirm, mark, mayLeave, prompt }
}

export function useUnsaved(dirty: boolean) {
  const id = useId()
  const { mark } = useDesktop()
  useEffect(() => {
    mark(id, dirty)
    return () => mark(id, false)
  }, [id, dirty, mark])
}

// Store just the fields the user edited. Live changes to other settings remain
// visible, and a draft can never move to another account/session scope.
export function useDraft<T extends object>(source: T, owner?: string) {
  const { state } = useDesktop()
  const scope = owner ?? state.document?.scope
  const [edit, set] = useState<{ scope?: string; patch: Partial<T> }>()
  const patch = edit?.scope === scope ? edit?.patch : undefined
  const dirty = !!patch && (Object.keys(patch) as (keyof T)[]).some(key => patch[key] !== source[key])
  useUnsaved(dirty)
  const change = (update: Partial<T>) => set(old => ({ scope, patch: { ...(old?.scope === scope ? old?.patch : {}), ...update } }))
  return { value: { ...source, ...patch }, dirty, change, clear: () => set(undefined) }
}

export function CommandErrors({ children }: { children: ReactNode }) {
  const { state } = useDesktop()
  return <>
    {state.document?.warning && <div role="alert" className="border-b px-6 py-3 text-destructive whitespace-pre-wrap wrap-anywhere">{state.document.warning}</div>}
    {state.document?.message && <div role="status" className="border-b bg-selected px-6 py-2 text-selection-ink whitespace-pre-wrap wrap-anywhere">{state.document.message}</div>}
    {children}
  </>
}
