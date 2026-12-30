import { useState } from "react"
import { RotateCcw, X } from "lucide-react"
import { record } from "@/lib/recorder"
import { useDesktop, useUnsaved } from "@/lib/controller"
import type { Binding, Chord, SettingsState } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, FieldError } from "./Controls"

export function ShortcutRecorder({ data }: { data: SettingsState }) {
  const { state, run, pending, t, confirm, dismiss } = useDesktop()
  const [edit, select] = useState<string>()
  const [capture, set] = useState<{ chord: Chord; display: string } | null>()
  const mac = state.platform === "mac"
  useUnsaved(!!capture)
  function focus(id?: string) {
    dismiss()
    select(id)
    set(undefined)
  }
  function input(binding: Binding, adding = false) {
    const current = edit === binding.id
    const label = binding.name
    const value = current ? capture?.display ?? "" : binding.display ?? ""
    const save = async (chord: Chord | null) => {
      const ok = adding && chord ? await run({ kind: "addException", data: chord })
        : await run({ kind: "assignShortcut", data: { id: binding.id, chord } })
      if (ok) focus()
    }
    return <div key={binding.id} className="flex flex-wrap items-center gap-2 border-t py-2">
      <span className="min-w-40 flex-1">{label}</span>
      <input data-recorder="" aria-label={label} value={value} readOnly disabled={pending}
        placeholder={current ? t("请按组合键…", "Press a shortcut…") : adding ? t("点击添加", "Click to add") : t("未设置", "Unassigned")}
        className="h-9 w-50 cursor-pointer rounded-md border bg-surface px-2 text-center text-sm focus:border-primary focus:outline-none"
        onFocus={() => { if (!current) focus(binding.id) }}
        onKeyDown={e => {
          if (e.key === "Tab" && !e.ctrlKey && !e.altKey && !e.metaKey) return
          e.stopPropagation()
          e.preventDefault()
          if (e.key === "Escape" && !e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey) {
            focus()
            e.currentTarget.blur()
            return
          }
          const result = record(e.nativeEvent, mac)
          if (result !== undefined) { dismiss(); set(result) }
        }} />
      {current && <>
        <Button size="sm" disabled={pending || !capture} onClick={() => capture && void save(capture.chord)}>{t("保存", "Save")}</Button>
        {data.canClear && binding.chord && <Button size="sm" variant="outline" disabled={pending} onClick={() => void save(null)}>{t("清除", "Clear")}</Button>}
        <button className="icon-button" aria-label={t("取消录制", "Cancel capture")} onClick={() => focus()}><X size={16} /></button>
        <div className="w-full text-right"><FieldError field="chord" error={capture === null ?
          (mac ? t("请使用修饰键或 F1–F20。", "Use a modifier or F1–F20.") : t("请使用 Ctrl、Alt 组合键或 F1–F12。", "Use Ctrl or Alt with a key, or F1–F12.")) : undefined} /></div>
      </>}
    </div>
  }
  return <Card title={t("控制端快捷键", "Local shortcuts")} hint={mac ?
    t("点击输入框并按下组合键。重复绑定会移除原绑定。", "Click a field and press the keys. Reassigning removes the previous binding.") :
    t("点击输入框并按下组合键。F8 和 Ctrl+Alt+Esc 由系统保留。", "Click a field and press the keys. F8 and Ctrl+Alt+Esc are reserved.")}
    extra={<Button size="sm" variant="outline" disabled={pending} onClick={async () => {
      if (await confirm(t("恢复默认快捷键？", "Restore default shortcuts?"), data.exceptionLimit ? t("本机例外也将清空。", "This also clears local exceptions.") : undefined)
        && await run({ kind: "resetShortcuts" })) focus()
    }}><RotateCcw />{t("恢复默认", "Reset")}</Button>}>
    <div>{data.bindings.map(item => input(item))}</div>
    {data.exceptionLimit > 0 && <div>
      <h3 className="mb-2 font-medium">{t("始终留在本机的组合键", "Always keep these shortcuts local")}</h3>
      {data.exceptions.map(item => <div key={item.id} className="flex items-center justify-between border-t py-1">
        <kbd>{item.display}</kbd>
        <Button size="sm" variant="ghost" disabled={pending} onClick={() => item.chord && void run({ kind: "removeException", data: item.chord })}>{t("移除", "Remove")}</Button>
      </div>)}
      {data.exceptions.length < data.exceptionLimit && input({ id: "exception", name: t("添加例外", "Add exception") }, true)}
    </div>}
  </Card>
}
