import { useEffect, useState } from "react"
import { Clipboard, Gauge, Plus, ShieldCheck, Trash2 } from "lucide-react"
import { useDesktop, useDraft, useUnsaved } from "@/lib/controller"
import type { ConfiguredNode, RelayEditor, RelaySettings, RelayStep } from "@/lib/rpc"
import { Card, FieldError, TextField, Toggle } from "./Controls"
import { Button } from "./ui/button"

function RelayConnection({ node, watch, onDirty }: { node?: ConfiguredNode; watch: boolean; onDirty?: (value: boolean) => void }) {
  const { t, run, pending } = useDesktop()
  const { value, change, clear, dirty } = useDraft({ device: "", code: "", viewOnly: watch, address: "", access: "", fingerprint: "" })
  useEffect(() => {
    onDirty?.(dirty)
    return () => onDirty?.(false)
  }, [dirty, onDirty])
  const connect = async () => {
    const { device, code, viewOnly, address, access, fingerprint } = value
    if (await run({ kind: "dialRelay", data: { device: device.trim(), code, viewOnly, ...(node ? { id: node.id } : { address, access, fingerprint }) } })) clear()
  }
  return <form className="mt-3 grid gap-4 sm:grid-cols-2" onSubmit={e => { e.preventDefault(); void connect() }}>
    {!node && <>
      <TextField field="address" label={t("中继服务地址", "Relay endpoint")} value={value.address} onValue={address => change({ address })} placeholder="tls://relay.example.com:443" />
      <TextField field="access" type="password" label={t("服务器接入码", "Server access code")} value={value.access} onValue={access => change({ access })} />
      <div className="sm:col-span-2"><TextField field="fingerprint" label={t("SHA-256 指纹（选填）", "SHA-256 fingerprint (optional)")}
        value={value.fingerprint} onValue={fingerprint => change({ fingerprint })} hint={t("留空使用系统信任。", "Leave blank to use the system trust store.")} /></div>
    </>}
    <TextField field="device" label={t("目标设备标识", "Target relay ID")} value={value.device} onValue={device => change({ device })} />
    <TextField field="code" label={t("配对码", "Pairing code")} value={value.code} type="password" onValue={code => change({ code })} />
    <Toggle label={t("仅观看", "View only")} checked={value.viewOnly} onChange={viewOnly => change({ viewOnly })} />
    <Button type="submit" disabled={pending}>{t("连接", "Connect")}</Button>
  </form>
}

function EditRelay({ data }: { data: RelayEditor }) {
  const { t, pending, run, send, confirm } = useDesktop()
  const { value, change, clear } = useDraft({ name: data.name, address: data.address, access: "" })
  const step = (action: RelayStep, id?: string) => run({ kind: "changeRelay", data: { action, id } })
  const store = async () => {
    if (await run({ kind: "storeRelay", data: { access: value.access } })) clear()
  }
  const candidate = data.candidate
  return <Card title={data.adding ? t("添加中继节点", "Add relay") : t("编辑中继节点", "Edit relay")}>
    {!data.endpoint ? <form className="space-y-4" onSubmit={e => {
      e.preventDefault()
      void run({ kind: "setRelayAddress", data: { name: value.name.trim(), address: value.address.trim() } })
    }}>
      <TextField field="name" label={t("节点名称", "Name")} value={value.name} onValue={name => change({ name })} maxLength={64} />
      <TextField field="address" label={t("中继服务地址", "Relay endpoint")} value={value.address} onValue={address => change({ address })} placeholder="tls://relay.example.com:443" />
      <Button disabled={pending} type="submit">{t("下一步", "Continue")}</Button>
    </form> : <>
      <div className="flex items-center justify-between gap-3">
        <div className="select-text wrap-anywhere">{data.name && <h3 className="font-semibold">{data.name}</h3>}{data.endpoint}</div>
        <Button variant="outline" size="sm" onClick={() => void send({ kind: "dismiss" })}>{t("更改地址", "Change address")}</Button>
      </div>
      <div className="space-y-3 rounded-lg border bg-surface p-4">
        <h3 className="flex items-center gap-2 font-medium"><ShieldCheck size={16} />{t("TLS 证书信任", "TLS trust")}</h3>
        <p className="hint select-text wrap-anywhere">{data.trust || t("使用系统受信任的 CA", "System certificate authorities")}</p>
        {candidate ? <>
          <p>{t("请通过可信渠道核对 SHA-256 指纹", "Verify this SHA-256 fingerprint through a trusted channel")}</p>
          <code className="block select-text text-xs wrap-anywhere">{candidate}</code>
          {data.expires != null && <p className="hint">{t("有效期至 ", "Expires ")}{new Date(data.expires * 1000).toLocaleString()}</p>}
          <div className="flex flex-wrap gap-2">
            <Button size="sm" disabled={pending} onClick={async () => {
              if (await confirm(t("我已通过可信渠道核对指纹", "I verified this fingerprint independently"), data.endpoint + "\n" + candidate))
                await step("acceptCertificate", candidate)
            }}>{t("信任此证书", "Trust certificate")}</Button>
            <Button size="sm" variant="outline" onClick={() => void step("discardCertificate")}>{t("放弃", "Discard")}</Button>
          </div>
        </> : data.fetching ?
          <Button variant="outline" size="sm" onClick={() => void step("stopProbe")}>{t("取消获取", "Cancel request")}</Button> :
          <div className="flex flex-wrap gap-2">
            <Button size="sm" variant="outline" onClick={() => void step("importCertificate")}>{t("导入 PEM / DER 证书", "Import PEM / DER")}</Button>
            <Button size="sm" variant="outline" onClick={() => void step("fetchCertificate")}>{t("在线获取指纹", "Fetch fingerprint")}</Button>
            {data.trust && <Button size="sm" variant="outline" onClick={() => void step("systemTrust")}>{t("改用系统信任", "Use system trust")}</Button>}
          </div>}
      </div>
      <TextField type="password" field="access" label={t("服务器接入码", "Server access code")} value={value.access} onValue={access => change({ access })}
        hint={t("首次必填，留空保留当前地址的接入码。保存节点会立即更新凭据。", "Required for a new address. Leave blank to keep its current code. Saving a node updates credentials immediately.")} />
      <Button disabled={!!candidate || data.fetching || pending} onClick={() => void store()}>{t("保存节点", "Save relay")}</Button>
    </>}
    <Button variant="ghost" onClick={async () => {
      if ((value.access || value.address !== data.address || value.name !== data.name) &&
        !await confirm(t("放弃节点修改？", "Discard node edits?"))) return
      await step("cancelEdit")
    }}>{t("取消", "Cancel")}</Button>
  </Card>
}

export function RelayPage({ data }: { data: RelaySettings }) {
  const { t, run, pending, confirm, state } = useDesktop()
  const [selected, choose] = useState<string>()
  const [connecting, edited] = useState(false)
  const node = data.nodes.find(n => n.id === selected && n.connect)
  const step = (action: RelayStep, id?: string) => run({ kind: "changeRelay", data: { action, id } })
  useUnsaved(data.changed && !data.editor)
  const manual = !state.signedIn
  const visible = data.nodes.filter(n => n.synced || manual)
  const locked = pending || data.locked
  if (data.editor) return <div className="page"><EditRelay key={state.document?.scope} data={data.editor} /></div>
  return <div className="page">
    <Card title={t("中继登记", "Relay registration")} hint={data.locked ? t("请先停止共享并断开远程会话再编辑。", "Stop sharing and disconnect before editing.")
      : t("共享时在可用节点登记。连接时优先尝试延迟较低的节点。", "Register on available relays while sharing. Prefer relays with lower latency.")}>
      <Toggle label={t("启用本机中继登记", "Register this device")} checked={data.enabled} disabled={!data.canToggle}
        onChange={enabled => void run({ kind: "relayRegistration", data: { enabled } })} />
      {data.localId && <div className="space-y-2">
        <p className="hint">{t("本机中继设备标识", "Local relay ID")}</p>
        <div className="flex flex-wrap items-center gap-2"><code className="select-text text-xs wrap-anywhere">{data.localId}</code>
          <Button size="sm" variant="outline" onClick={() => void step("copyId")}><Clipboard />{t("复制标识", "Copy ID")}</Button>
          {data.editable && <Button size="sm" variant="ghost" disabled={locked} onClick={async () => {
            if (await confirm(t("更换设备标识？", "Replace ID?"), t("保存后控制端需要更新目标标识。", "Viewers will need the new ID once saved."))) await step("renewId")
          }}>{t("更换标识", "Replace ID")}</Button>}
        </div>
      </div>}
      {data.editable && <Button disabled={locked} onClick={() => void step("save")}>{t("保存中继配置", "Save relay configuration")}</Button>}
      <FieldError field="nodes" />
    </Card>
    <Card title={t("节点列表", "Relay list")} extra={<div className="flex flex-wrap gap-2">
      {data.editable && <Button variant="outline" size="sm" disabled={!data.canMeasure} onClick={() => void step("measure")}><Gauge />
        {data.measuring ? t("检测中…", "Checking…") : t("检测节点", "Check relays")}</Button>}
      {data.editable && manual && <Button size="sm" disabled={locked} onClick={() => void step("add")}><Plus />{t("添加节点", "Add relay")}</Button>}
    </div>}>
      {!visible.length && <p className="hint">{t("暂无节点。", "No relays yet.")}</p>}
      {visible.map(n => <div key={n.id} className="space-y-2 border-t pt-3">
        <h3 className="font-semibold wrap-anywhere">{n.name}</h3>
        <p className="hint select-text wrap-anywhere">{[n.address !== n.name && n.address, n.synced && t("来自账号", "From account"),
          n.registered && t("本机已登记", "Registered"), n.version,
          n.versionStatus === "update" ? t("可升级", "Update available") : n.versionStatus === "legacy" ? t("旧版节点", "Legacy") : n.versionStatus === "current" && t("最新", "Current"),
          n.capabilities.join(" / "), n.latency != null ? n.latency.toFixed(1) + " ms" : n.attempts ? t("不可达", "Unreachable") : "",
          !!n.failures && n.failures + "/" + n.attempts + t(" 次未连上", " failed")].filter(Boolean).join(" · ")}</p>
        <div className="flex flex-wrap gap-2">
          {!data.editable && <Button variant="outline" size="sm" disabled={data.measuring} onClick={() => void step("probe", n.id)}>{t("检测节点", "Probe")}</Button>}
          {!n.synced && data.editable && <>
            <Button variant="outline" size="sm" disabled={locked} onClick={() => void step("edit", n.id)}>{t("编辑", "Edit")}</Button>
            <Button variant="ghost" className="text-destructive" size="sm" disabled={locked} onClick={async () => {
              if (await confirm(t("从配置移除此节点？", "Remove this relay?"), n.address + "\n" + t("保存中继配置后生效。", "Applies after saving the configuration.")))
                await step("remove", n.id)
            }}><Trash2 />{t("移除", "Remove")}</Button>
          </>}
          {n.connect && <Button variant="outline" size="sm" onClick={async () => {
            if (!connecting || await confirm(t("放弃未保存的连接信息？", "Discard connection details?"))) choose(node?.id === n.id ? undefined : n.id)
          }}>
            {node?.id === n.id ? t("收起", "Collapse") : t("通过此节点连接", "Connect via relay")}</Button>}
        </div>
        {node?.id === n.id && <RelayConnection key={n.id} node={n} watch={data.viewOnly} onDirty={edited} />}
      </div>)}
    </Card>
    {manual && data.manualDial && <Card title={t("离线手动中继", "Manual relay")}><RelayConnection watch={data.viewOnly} /></Card>}
  </div>
}
