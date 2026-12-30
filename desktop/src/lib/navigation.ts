import { useEffect, useRef, useState } from "react"
import type { Section } from "@/components/Sections"
import type { Operation } from "./rpc"
import type { Send } from "./use-workspace"
import type { Action, Navigation, Page, Snapshot } from "./workspace"

// History may contain only destinations that are safe to re-open. It never
// contains an RPC payload with a password, grant, or other side effect.
type Destination = Extract<Action, { kind: "open" }> | { kind: "inspect"; id: string }

export function useNavigation(state: Snapshot | undefined, call: Send, mayLeave: (assisting?: boolean) => Promise<boolean>, dismiss: () => void) {
  const [section, setSection] = useState<Section>("devices")
  const stack = useRef<Destination[]>([])
  const [current, setCurrent] = useState<Destination | null>(null)
  const content = state?.document?.content
  const launcher = current?.kind === "open" && (current.page === "newConnection" || current.page === "byId")
  const page = content?.kind === "launcher" ? (launcher ? current.page : undefined) : content?.kind
  const origin: Destination | null = !page ? null : page === "devices"
    ? current?.kind === "inspect" ? current : null : { kind: "open", page }
  const remember = (target: Destination | null) => {
    if (!page) stack.current = []
    else if (origin && JSON.stringify(origin) !== JSON.stringify(target)) {
      // Only store an opaque id or a page. Never retain a stale device grant.
      stack.current.push(origin)
      if (stack.current.length > 64) stack.current.shift()
    }
    setCurrent(target)
  }
  const requested = content?.kind === "launcher" && content.data.requested
  useEffect(() => {
    if (requested && !launcher) {
      stack.current = []
      setCurrent(null)
      setSection("devices")
    }
  }, [requested, state?.document?.scope, launcher])
  const scoped = (operation: Operation) => state?.document
    ? call({ kind: "command", scope: state.document.scope, operation }) : Promise.resolve(false)
  const allowed = () => mayLeave()

  const back = async () => {
    if (!page || atRoot || !await allowed()) return false
    if (content?.kind === "history" && (content.data.detail || content.data.preview != null)) return scoped({ kind: "diagnostic", data: { step: "list" } })
    if (content?.kind === "mappings" && content.data.editor) return scoped({ kind: "leaveMapping" })
    if (content?.kind === "files" && content.data.actions.includes("center")) return scoped({ kind: "fileAction", data: { step: "center" } })
    if (content?.kind === "relay" && content.data.editor) {
      const edit = content.data.editor
      return scoped({ kind: "changeRelay", data: { action: edit.candidate ? "discardCertificate" : edit.fetching ? "stopProbe" : edit.endpoint ? "returnToAddress" : "cancelEdit" } })
    }
    if (content?.kind === "lines" && content.data.deploying) return scoped({ kind: "hideDeployment" })
    if (content?.kind === "sharing" && content.data.tools) {
      return scoped({ kind: "hostSession", data: { key: content.data.tools.key, step: "back" } })
    }
    if (content?.kind === "settings" && content.data.privacy) return scoped({ kind: "leavePrivacy" })
    const previous = stack.current.slice().reverse().find(item => item.kind === "inspect"
      ? !!state?.devices.some(device => device.id === item.id) : !!state?.pages.includes(item.page))
    if (!await call(previous ?? { kind: "dismiss" })) return false
    stack.current.length = previous ? stack.current.lastIndexOf(previous) : 0
    setCurrent(previous ?? null)
    return true
  }

  const send: Send = async action => {
    if (action.kind === "dismiss") return back()
    if (action.kind === "connect") return await allowed() && call(action)
    if (action.kind !== "open" && action.kind !== "inspect" && action.kind !== "transfer") return call(action)
    if (!await allowed() || !await call(action)) return false
    remember(action.kind === "open" ? action : action.kind === "inspect" ? { kind: "inspect", id: action.id } : { kind: "open", page: "files" })
    return true
  }

  const native = async (target: Navigation) => {
    const blocked = !!document.querySelector('[role="dialog"]:not([data-incoming-tools])')
    if (!target.id) {
      if (!blocked && target.page !== page && state?.pages.includes(target.page)) await send({ kind: "open", page: target.page })
      return
    }
    const accept = !blocked && await allowed()
    if (!await call({ kind: "answerNavigation", id: target.id, accept }) || !accept) return
    remember(target.page === "devices" ? null : { kind: "open", page: target.page })
  }

  const run = async (operation: Operation) => {
    const fromDevice = operation.kind === "deviceAction" && ["files", "benchmark", "mapping"].includes(operation.data.task)
    const movingFiles = operation.kind === "fileTarget" && ["focus", "review", "scoped", "browse"].includes(operation.data.step)
    const editsMapping = operation.kind === "addMapping" || (operation.kind === "changeMapping" && operation.data.step === "edit")
    if ((movingFiles || editsMapping || operation.kind === "inspectPrivacy" || operation.kind === "startDeployment" || fromDevice) && !await allowed()) return false
    const ok = await scoped(operation)
    if (ok && fromDevice) remember({ kind: "open", page: operation.data.task === "files" ? "files" : operation.data.task === "benchmark" ? "benchmark" : "mappings" })
    if (ok && operation.kind === "dial" && operation.data.mode !== "desktop") {
      remember({ kind: "open", page: operation.data.mode === "files" ? "files" : "mappings" })
    }
    return ok
  }

  const roots: Partial<Record<Section, Page>> = { sharing: "sharing", network: "lines", files: "files" }
  const nested = (content?.kind === "sharing" && !!content.data.tools) ||
    (content?.kind === "lines" && content.data.deploying) ||
    (content?.kind === "files" && content.data.actions.includes("center"))
  // A native hide can dismiss a host-owned document independently of
  // sidebar navigation. The launcher then belongs to Devices again.
  const active = !page && roots[section] ? "devices" : section
  const atRoot = roots[active] === page && !stack.current.length && !nested
  const navigate = async (next: Section) => {
    if (next === active && atRoot) return
    if (!await allowed()) return
    const destination = roots[next]
    const target: Destination | null = destination ? { kind: "open", page: destination } : null
    if (target && !await call(target)) return
    if (!target && page && !await call({ kind: "dismiss" })) return
    stack.current = []
    setCurrent(target)
    setSection(next)
    dismiss()
  }
  return { section: active, page, send, run, navigate, back, native, atRoot }
}
