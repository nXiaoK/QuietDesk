import { useId, useState } from "react"
import type { BookEdit, BookRecord } from "@/lib/rpc"
import { useDesktop, useDraft } from "@/lib/controller"
import { Button } from "./ui/button"
import { Card, FieldError, Select, TextField, Toggle } from "./Controls"

export function BookEditor({ entry }: { entry: BookRecord }) {
  const { t, pending, run, confirm } = useDesktop()
  const { value, dirty, clear, change } = useDraft({ ...entry.value, tags: entry.value.tags.join("\n") })
  const [revision, setRevision] = useState<string>()
  const tagsId = useId()
  const busy = pending || entry.busy
  const outdated = dirty && revision !== entry.key
  function edit(patch: Partial<typeof value>) {
    if (!dirty) setRevision(entry.key)
    change(patch)
  }
  async function submit(edit: BookEdit) {
    if (edit === "remove" && !await confirm(t("移除这条地址簿资料？", "Remove this address book entry?"), entry.title)) return
    if (edit === "overwrite" && !await confirm(t("用本地草稿覆盖服务器资料？", "Replace server data with this draft?"), entry.title)) return
    if (edit === "save" && outdated && !await confirm(t("地址簿已变化，保存当前修改？", "Entry changed. Save these edits?"),
      t("将保留服务器上其他未修改的字段。", "Other fields will keep the current server values."))) return
    const data = edit === "save" ? { ...value, tags: value.tags.split("\n").map(tag => tag.trim()).filter(Boolean) } : undefined
    if (await run({ kind: "editBook", data: { key: entry.key, edit, value: data } })) {
      clear()
      setRevision(undefined)
    }
  }
  return <Card title={entry.title} hint={entry.issue ?? undefined}>
    {entry.draft && <p role="status" className="hint">{entry.conflict ?
      t("服务器资料已更新，请选择保留方式。", "The server entry changed. Choose how to resolve it.") : t("草稿等待同步", "Draft awaiting sync")}</p>}
    {outdated && <p className="hint">{t("资料已变化，未保存的输入仍保留。", "This entry changed. Your unsaved edits are preserved.")}</p>}
    {(!entry.draft || dirty) && <>
      <TextField field="name" label={entry.isGroup ? t("分组名称", "Group name") : t("备注名称", "Alias")} value={value.name}
        disabled={busy} onValue={name => edit({ name })} />
      {!entry.isGroup && <>
        <Select label={t("分组", "Group")} field="group" value={value.group} disabled={busy} onChange={group => edit({ group })}>
          <option value="">{t("未分组", "No group")}</option>
          {entry.groups.map(group => <option value={group.id} key={group.id}>{group.name}</option>)}
        </Select>
        <div className="space-y-1.5">
          <label htmlFor={tagsId} className="font-medium">{t("标签（每行一个）", "Tags, one per line")}</label>
          <textarea id={tagsId} className="w-full resize-y rounded-md border bg-background p-2" rows={3} value={value.tags}
            disabled={busy} onChange={event => edit({ tags: event.currentTarget.value })} />
          <FieldError field="tags" />
        </div>
        <Toggle label={t("置顶", "Pin")} checked={value.pinned} disabled={busy} onChange={pinned => edit({ pinned })} />
      </>}
    </>}
    <div className="flex flex-wrap gap-2">
      {entry.draft ? <>
        <Button disabled={busy} variant="outline" onClick={() => void submit("discard")}>{t("撤销草稿", "Discard draft")}</Button>
        {entry.conflict && <>
          <Button disabled={busy} onClick={() => void submit("merge")}>{t("合并修改", "Merge")}</Button>
          <Button disabled={busy} variant="destructive" onClick={() => void submit("overwrite")}>{t("覆盖", "Overwrite")}</Button>
        </>}
      </> : <>
        <Button disabled={busy || !dirty} onClick={() => void submit("save")}>{t("保存资料", "Save entry")}</Button>
        {entry.exists && <Button disabled={busy} variant="ghost" className="text-destructive" onClick={() => void submit("remove")}>{t("移除资料", "Remove entry")}</Button>}
      </>}
    </div>
  </Card>
}
