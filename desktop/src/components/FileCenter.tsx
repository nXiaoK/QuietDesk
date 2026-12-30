import { useState } from "react"
import { ArrowLeft, FolderInput, FolderOpen, HardDrive, ShieldCheck } from "lucide-react"
import { useDesktop, useDraft, useUnsaved } from "@/lib/controller"
import { trafficSize } from "@/lib/traffic"
import type { FileCenter, FileDistribution, FileRecord, FileService, FileSession, FileSide, FileStep, FileTargetStep } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, FieldError, Select, Toggle } from "./Controls"
import { FileBrowser } from "./FileBrowser"
import { FileQueue, Pages } from "./FileQueue"

function RecordRows({ data, disabled }: { data: FileRecord[]; disabled: boolean }) {
  const { t, run, confirm } = useDesktop()
  const labels: Record<FileTargetStep, string> = {
    browse: t("浏览文件", "Browse files"), scoped: t("限定本机目录", "Limit local folder"),
    focus: t("查看任务", "View tasks"), review: t("复核任务", "Review tasks"), resume: t("复核并继续", "Review and resume"),
    remove: t("移除记录", "Remove record"), approve: t("批准接收", "Approve"), deny: t("拒绝", "Reject"),
    pick: t("选择目录并批准", "Choose folder and approve"), revoke: t("撤销批准", "Revoke"),
  }
  return <div className="divide-y">{data.map(record => <div key={record.id} className="flex flex-wrap items-center gap-3 py-3">
    <div className="min-w-0 flex-1 basis-48"><h3 className="font-medium wrap-anywhere">{record.name}</h3>
      <p className="hint max-h-24 overflow-auto select-text whitespace-pre-wrap wrap-anywhere">{record.detail}</p></div>
    <div className="flex flex-wrap gap-2">{record.steps.map(step =>
      <Button key={step} disabled={disabled} size="sm" variant={step === "approve" || step === "focus" ? "default" : "outline"} onClick={async () => {
        if (["approve", "revoke", "resume", "remove"].includes(step) && !await confirm(labels[step] + " · " + record.name,
          step === "remove" ? t("将删除本机记录，并清理关联的未完成下载。", "Remove this local record and any associated unfinished download.") : record.detail)) return
        await run({ kind: "fileTarget", data: { id: record.id, step } })
      }}>{labels[step]}</Button>)}</div>
  </div>)}</div>
}

function LocalService({ service, locked }: { service: FileService; locked: boolean }) {
  const { t, confirm, run, state } = useDesktop()
  const linux = state.platform === "linux"
  const { value, change, dirty, clear } = useDraft({ enabled: service.enabled, accepting: service.accepting, limited: service.limited })
  return <details className="panel">
    <summary className="cursor-pointer px-5 py-4 font-medium">{t("本机文件服务", "Local file service")} · {service.status}</summary>
    <div className="space-y-4 px-5 pb-5">
      {linux && <p className="hint">{t("本轮共享期间，持有配对码的设备可读写所选目录。停止共享会立即关闭文件服务。", "Devices with the pairing code can read and write the selected folder. Stopping sharing closes file access.")}</p>}
      <Toggle label={t("允许配对设备独立传输", "Allow standalone transfers from paired devices")} disabled={locked || (linux && !service.folder)}
        checked={value.enabled} onChange={enabled => change({ enabled, accepting: enabled && value.accepting })} />
      {!linux && <><Toggle label={t("桌面共享关闭时仍接收", "Accept files when screen sharing is off")} disabled={!value.enabled || locked}
        checked={value.accepting} onChange={accepting => change({ accepting })} />
      <Toggle label={t("仅限接收文件目录", "Limit to received files folder")} checked={value.limited} disabled={!!service.folder || locked}
        onChange={limited => change({ limited })} /></>}
      <div className="flex flex-wrap items-center gap-3">
        <HardDrive size={16} />
        <span className="min-w-0 flex-1 text-sm select-text wrap-anywhere">{service.folder ?? (linux ? t("请选择本轮共享目录", "Choose a folder for this session") : value.limited ? t("接收文件目录", "Received files") : t("用户目录与磁盘", "Home and volumes"))}</span>
        <Button size="sm" variant="outline" disabled={locked || (linux && service.enabled)} onClick={() => void run({ kind: "fileAction", data: { step: "chooseFolder" } })}>{t("选择目录", "Choose folder")}</Button>
        {service.folder && <Button size="sm" variant="outline" disabled={locked} onClick={async () => {
          if (await confirm(t("清除指定目录？", "Clear shared folder?"), linux ? t("这会关闭本机文件服务。", "This closes local file access.") : t("将恢复默认共享范围，请核对允许访问的目录。", "Make sure the default shared scope is acceptable.")))
            await run({ kind: "fileAction", data: { step: "clearFolder" } })
        }}>{t("清除指定目录", "Clear folder")}</Button>}
      </div>
      <Button disabled={locked || !dirty} onClick={async () => {
        if (await confirm(t("更改文件访问范围？", "Change file access?"), linux && value.enabled ? t("持有配对码的设备可读写 ", "Allow paired devices to read and write ") + service.folder : t("更改可能会中断现有传输。", "Changes may interrupt active transfers."))
          && await run({ kind: "fileService", data: value })) clear()
      }}>{t("保存设置", "Save settings")}</Button>
    </div>
  </details>
}

function Distribution({ data, locked }: { data: FileDistribution; locked: boolean }) {
  const { run, t, confirm } = useDesktop()
  const [targets, pick] = useState<string[]>([])
  const selected = targets.filter(id => data.devices.some(row => row.id === id))
  useUnsaved(!!selected.length)
  return <details className="panel">
    <summary className="cursor-pointer px-5 py-4 font-medium">{t("批量分发", "Distribute files")}</summary>
    <div className="space-y-3 px-5 pb-5">
      {data.staged && <>
        <div className="flex flex-wrap gap-2">
          <Button variant="outline" disabled={locked} onClick={() => void run({ kind: "fileAction", data: { step: "chooseScope" } })}>{t("选择本机范围", "Choose local folder")}</Button>
          <Button variant="outline" disabled={locked || !data.folder} onClick={() => void run({ kind: "fileAction", data: { step: "pickSources" } })}>{t("选择项目", "Choose items")}</Button>
        </div>
        <p className="hint wrap-anywhere">{data.folder}</p>
        <div className="max-h-32 overflow-auto wrap-anywhere">{data.names.join(" · ")}</div>
      </>}
      <fieldset className="max-h-48 space-y-2 overflow-y-auto rounded-lg border p-3">
        <legend>{t("目标设备", "Devices")}</legend>
        {data.devices.map(d => <label className="flex items-center gap-2" key={d.id}>
          <input type="checkbox" checked={selected.includes(d.id)} onChange={e => pick(e.target.checked ? [...selected, d.id] : selected.filter(id => id !== d.id))} />
          <span className="truncate">{d.name}</span>
        </label>)}
      </fieldset>
      <FieldError field="targets" />
      <Button disabled={locked || !selected.length || (data.staged && !data.names.length)} onClick={async () => {
        const devices = data.devices.filter(d => selected.includes(d.id)).map(d => d.name)
        if (await confirm(t("向所选设备请求分发？", "Request distribution to these devices?"), devices.join("\n")) &&
          await run({ kind: "distributeFiles", data: { devices: selected } })) pick([])
      }}>{data.staged ? t("请求分发", "Request distribution") : t("选择文件并请求批准", "Select files and request approval")}</Button>
    </div>
  </details>
}

function Landing({ data, locked }: { data: FileCenter; locked: boolean }) {
  const { t, run, send } = useDesktop()
  const [id, choose] = useState("")
  const target = data.targets.find(row => row.id === id) ?? data.targets[0]
  return <>
    <Card title={t("打开文件传输", "Open file transfer")} hint={t("不需要启动远程桌面。文件会话单独验证设备身份和访问范围。", "Access files without opening a desktop. Device identity and folder access are verified separately.")}>
      {target ? <>
        <Select label={t("选择设备", "Device")} field="target" value={target.id} onChange={choose} disabled={locked}>
          {data.targets.map(row => <option key={row.id} value={row.id}>{row.name + (row.detail ? " · " + row.detail : "")}</option>)}
        </Select>
        <div className="flex flex-wrap gap-2">
          <Button disabled={locked} onClick={() => void run({ kind: "fileTarget", data: { id: target.id, step: "browse" } })}><FolderOpen />{t("浏览文件", "Browse files")}</Button>
          {target.steps.includes("scoped") && <Button variant="outline" disabled={locked} onClick={() => void run({ kind: "fileTarget", data: { id: target.id, step: "scoped" } })}><FolderInput />{t("限定本机目录", "Limit local folder")}</Button>}
        </div>
      </> : <>
        <p className="hint">{t("请先保存设备，或登录后选择已共享的设备。", "Save a device or sign in to choose a shared device.")}</p>
        <Button variant="outline" onClick={() => void send({ kind: "open", page: "newConnection" })}>{t("发起连接", "Connect")}</Button>
      </>}
    </Card>
    {!!data.sessions.length && <Card title={t("文件会话", "File sessions")}><RecordRows data={data.sessions} disabled={locked} /></Card>}
    {data.distribution && !!data.distribution.devices.length && <Distribution data={data.distribution} locked={locked} />}
    {data.service && <LocalService key={data.service.folder} service={data.service} locked={locked} />}
  </>
}

function Session({ session, data, locked }: { session: FileSession; data: FileCenter; locked: boolean }) {
  const { run, t, confirm, pending } = useDesktop()
  const { local, remote, drop, price } = session
  const action = (step: FileStep) => run({ kind: "fileAction", data: { step, local: local?.id, remote: remote?.id } })
  async function dropAt(side?: FileSide) {
    const pane = side === "local" ? local : remote
    if (!drop || (side && (!pane || !await confirm(t("确认传输到 ", "Transfer to ") + pane.path + "?", [session.title, ...drop.names].join("\n"))))) return
    await run({ kind: "dropFiles", data: { id: drop.id, side, directory: side ? pane?.id : undefined } })
  }
  return <>
    <div className="flex flex-wrap items-center gap-3">
      <div className="mr-auto flex min-w-0 flex-1 basis-48 flex-wrap items-baseline gap-x-3">
        <h2 className="truncate font-semibold" title={session.title}>{session.title}</h2>
        <p className="hint wrap-anywhere">{session.status}</p>
      </div>
      {data.actions.includes("pickUpload") && <Button size="sm" variant="outline" disabled={locked}
        onClick={() => void action("pickUpload")}>{t("选择文件上传", "Pick files to upload")}</Button>}
      {data.actions.includes("reconnect") && <Button size="sm" disabled={locked} onClick={() => void action("reconnect")}>{t("重新连接", "Reconnect")}</Button>}
    </div>
    {price && <div className="flex flex-wrap items-center gap-2 rounded-lg border bg-selected px-3 py-2 text-xs text-selection-ink">
      <ShieldCheck size={15} />
      {price.platform ? t("使用平台日配额", "Uses platform quota") : t("使用互助流量 · 1∶1", "Community traffic · 1:1")}
      {price.available != null && <span>{t("最近余额 ", "Last balance ") + trafficSize(price.available)}</span>}
      {price.remaining != null && <span>{t("平台剩余 ", "Platform left ") + trafficSize(price.remaining)}</span>}
      {price.threshold != null && <span>{t("二次确认阈值 ", "Confirm again above ") + trafficSize(price.threshold)}</span>}
      <span>{t("传输前会重新核对余额。", "Balance is checked again before transfer.")}</span>
    </div>}
    {drop && <Card title={t("拖入的项目", "Dropped items") + " · " + drop.names.length}>
      <div className="max-h-32 overflow-y-auto wrap-anywhere">{drop.names.join(" · ")}</div>
      <div className="flex flex-wrap gap-3">
        <Button disabled={pending || !drop.remote} onClick={() => void dropAt("remote")}>{t("上传到远端目录", "Upload to remote")}</Button>
        <Button variant="outline" disabled={pending || !drop.local} onClick={() => void dropAt("local")}>{t("复制到本机目录", "Copy locally")}</Button>
        <Button variant="ghost" onClick={() => void dropAt()}>{t("取消", "Cancel")}</Button>
      </div>
    </Card>}
    <FileBrowser session={session} locked={locked} />
    {!session.distribution && <div className="flex flex-wrap items-center gap-2">
      <p className="hint mr-auto min-w-0 flex-1 basis-52 wrap-anywhere">
        {session.folder || session.mapped ? [session.folder, session.mapped].filter(Boolean).join(" → ") :
          t("可在两栏间拖动所选项目，核对目标后确认传输。", "Drag selected items between panes and confirm the destination.")}</p>
      {([["map", t("绑定当前目录", "Map folders")], ["goMapped", t("前往映射", "Open mapping")], ["unmap", t("解除映射", "Unmap")]] as const)
        .map(([step, label]) => data.actions.includes(step) && <Button variant="outline" size="sm" disabled={locked} key={step} onClick={() => void action(step)}>{label}</Button>)}
    </div>}
  </>
}

export function Files({ data }: { data: FileCenter }) {
  const { t, run, pending } = useDesktop()
  const locked = pending || data.busy
  return <div className="mx-auto flex h-full max-w-[1650px] flex-col">
    <div className="min-h-0 flex-1 space-y-3 overflow-auto p-3 lg:space-y-4 lg:p-5">
      {data.warning && <p role="alert" className="text-sm text-destructive wrap-anywhere">{data.warning}</p>}
      {data.status && <p role="status" className="hint wrap-anywhere">{data.status}</p>}
      {data.actions.includes("cancelBrowse") && <Button variant="outline" size="sm" onClick={() => void run({ kind: "fileAction", data: { step: "cancelBrowse" } })}>{t("取消读取", "Cancel loading")}</Button>}
      {!!data.approvals.length && <Card title={t("接收批量分发", "Incoming distribution")}><RecordRows data={data.approvals} disabled={pending} /></Card>}
      {data.session ? <Session session={data.session} data={data} locked={locked} /> :
        data.actions.includes("center") ? <Button disabled={pending} onClick={() => void run({ kind: "fileAction", data: { step: "center" } })}><ArrowLeft />{t("返回文件中心", "File center")}</Button> :
          <Landing data={data} locked={locked} />}
      {!!data.history.length && <Card title={t("传输记录", "Transfer history")} extra={<Pages list="history" count={data.historyCount} offset={data.historyOffset} />}>
        <RecordRows data={data.history} disabled={locked} />
      </Card>}
    </div>
    {(data.session || data.queue.count > 0) && <FileQueue data={data} />}
  </div>
}
