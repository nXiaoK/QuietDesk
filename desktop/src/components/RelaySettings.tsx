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
  const { t, pending, run, send, confirm, state } = useDesktop()
  const { value, change, clear } = useDraft({ name: data.name, address: data.address, access: "", fingerprint: "" })
  const step = (action: RelayStep, id?: string) => run({ kind: "changeRelay", data: { action, id } })
  const store = async () => {
    const fingerprint = data.manualPin && value.fingerprint.trim()
    if (await run({ kind: "storeRelay", data: { access: value.access, ...(fingerprint ? { fingerprint } : {}) } })) clear()
  }
  const candidate = data.candidate
  return <Card title={data.adding ? t("添加中继", "Add relay") : t("编辑中继", "Edit relay")}
    hint={t("仅保存在这台设备上。接入码只用于连接此中继。", "Saved on this device only. The access code is used only with this relay.")}>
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
              const verified = await confirm(t("我已通过可信渠道核对指纹", "I verified this fingerprint independently"), data.endpoint + "\n" + candidate)
              if (verified && await step("acceptCertificate", candidate)) change({ fingerprint: "" })
            }}>{t("信任此证书", "Trust certificate")}</Button>
            <Button size="sm" variant="outline" onClick={() => void step("discardCertificate")}>{t("放弃", "Discard")}</Button>
          </div>
        </> : data.fetching ?
          <Button variant="outline" size="sm" onClick={() => void step("stopProbe")}>{t("取消获取", "Cancel request")}</Button> :
          <div className="flex flex-wrap gap-2">
            {!data.manualPin && <Button size="sm" variant="outline" onClick={() => void step("importCertificate")}>
              {t("导入 PEM / DER 证书", "Import PEM / DER")}</Button>}
            <Button size="sm" variant="outline" onClick={() => void step("fetchCertificate")}>{t("在线获取指纹", "Fetch fingerprint")}</Button>
            {data.trust && <Button size="sm" variant="outline" onClick={async () => { if (await step("systemTrust")) change({ fingerprint: "" }) }}>{t("改用系统信任", "Use system trust")}</Button>}
          </div>}
        {data.manualPin && !candidate && !data.fetching && <TextField field="fingerprint" maxLength={64}
          label={t("指定 SHA-256 指纹", "Set SHA-256 fingerprint")} value={value.fingerprint}
          onValue={fingerprint => change({ fingerprint })} hint={t("留空沿用上方的信任方式。", "Leave blank to keep the trust setting above.")} />}
      </div>
      <TextField type="password" field="access" label={t("服务器接入码", "Server access code")} value={value.access} onValue={access => change({ access })}
        hint={state.platform === "mac"
          ? t("新地址必填。保存节点会立即更新凭据，节点列表还需保存中继配置。", "Required for new endpoints. Saving updates credentials immediately. Save the configuration to apply the list.")
          : t("新增或更改地址、信任方式时请填写。保存节点后，请保存中继配置。", "Required for a new endpoint or a change of trust. Save the configuration after editing.")} />
      <Button disabled={!!candidate || data.fetching || pending} onClick={() => void store()}>{t("保存节点", "Save relay")}</Button>
    </>}
    <Button variant="ghost" onClick={async () => {
      if ((value.access || value.fingerprint || value.address !== data.address || value.name !== data.name) &&
        !await confirm(t("放弃节点修改？", "Discard node edits?"))) return
      await step("cancelEdit")
    }}>{t("取消", "Cancel")}</Button>
  </Card>
}

type RelayAction = (action: RelayStep, id?: string) => Promise<boolean>

function Registration({ data, synced, step }: { data: RelaySettings; synced?: boolean; step: RelayAction }) {
  const { t, run, pending, confirm } = useDesktop()
  const id = synced ? data.syncedId : data.localId
  const label = synced ? t("在账号节点登记", "Register with account relays") : t("启用本机中继登记", "Register this device")
  return <div className="space-y-2">
    <Toggle label={label} checked={synced ? !!data.syncedEnabled : data.enabled}
      disabled={data.locked || !(synced ? data.canToggleSynced : data.canToggle)}
      onChange={enabled => void run({ kind: "relayRegistration", data: synced ? { enabled, synced: true } : { enabled } })} />
    {id && <div className="flex flex-wrap items-center gap-2">
      <span className="hint">{synced ? t("账号中继设备标识", "Account relay ID") : t("本机中继设备标识", "Local relay ID")}</span>
      <code className="select-text text-xs wrap-anywhere">{id}</code>
      <Button size="sm" variant="outline" disabled={pending} onClick={() => void step("copyId", synced ? "synced" : undefined)}>
        <Clipboard />{t("复制标识", "Copy ID")}</Button>
      {!synced && data.editable && <Button size="sm" variant="ghost" disabled={pending || data.locked || data.changed || data.measuring} onClick={async () => {
        if (await confirm(t("更换设备标识？", "Replace ID?"), t("更换后，主控端需要更新目标标识。", "Viewers will need the new relay ID."))) await step("renewId")
      }}>{t("更换标识", "Replace ID")}</Button>}
    </div>}
  </div>
}

export function RelayPage({ data }: { data: RelaySettings }) {
  const { t, run, pending, confirm, state } = useDesktop()
  const [selected, choose] = useState<string>()
  const [connecting, edited] = useState(false)
  const step: RelayAction = (action, id) => run({ kind: "changeRelay", data: { action, id } })
  useUnsaved(data.changed && !data.editor)
  const local = data.nodes.filter(n => !n.synced)
  const synced = state.signedIn ? data.nodes.filter(n => n.synced) : []
  const locked = pending || data.locked || data.measuring
  const row = (n: ConfiguredNode) => {
    const key = JSON.stringify([state.document?.scope, n.synced, n.id, n.address])
    const active = selected === key && n.connect && !n.disabled
    return <article key={key} className="space-y-2 border-t pt-4" aria-label={n.name}>
      <div className="flex flex-wrap items-center gap-2">
        <h3 className="font-semibold wrap-anywhere">{n.name}</h3>
        {n.disabled && <span className="hint rounded-md border px-2 py-0.5">{t("已停用", "Disabled")}</span>}
        {n.registered && !n.disabled && <span className="text-xs text-selection-ink">{t("本机已登记", "Registered")}</span>}
      </div>
      <p className="hint select-text wrap-anywhere">{[n.address !== n.name && n.address, n.version,
        n.versionStatus === "update" ? t("可升级", "Update available") : n.versionStatus === "legacy" ? t("旧版节点", "Legacy") : n.versionStatus === "current" && t("最新", "Current"),
        n.capabilities.join(" / "), n.latency != null ? n.latency.toFixed(1) + " ms" : n.attempts ? t("不可达", "Unreachable") : "",
        !!n.failures && n.failures + "/" + n.attempts + t(" 次未连上", " failed")].filter(Boolean).join(" · ")}</p>
      {n.issue && <p className="text-sm text-destructive wrap-anywhere">{n.issue}</p>}
      <div className="flex flex-wrap gap-2">
        {n.connect && !n.disabled && <Button size="sm" variant="outline" disabled={pending} onClick={async () => {
          if (!connecting || await confirm(t("放弃未保存的连接信息？", "Discard connection details?"))) choose(active ? undefined : key)
        }}>{active ? t("收起", "Collapse") : t("通过此节点连接", "Connect via relay")}</Button>}
        {state.platform !== "mac" && <Button variant="outline" size="sm" disabled={pending || data.measuring}
          onClick={() => void step("probe", n.id)}>{t("检测", "Check")}</Button>}
        {!n.synced && data.editable && <>
          <Button variant="outline" size="sm" disabled={locked} onClick={() => void step("edit", n.id)}>{t("编辑", "Edit")}</Button>
          {n.disabled != null && <Button variant="outline" size="sm" disabled={locked} onClick={() => void step("toggle", n.id)}>
            {n.disabled ? t("启用", "Enable") : t("停用", "Disable")}</Button>}
          <Button variant="ghost" className="text-destructive" size="sm" disabled={locked} onClick={async () => {
            if (await confirm(t("从本机移除此节点？", "Remove this local relay?"), n.address + "\n" + t("保存中继配置后生效。", "Applies after saving the configuration.")))
              await step("remove", n.id)
          }}><Trash2 />{t("移除", "Remove")}</Button>
        </>}
      </div>
      {active && <RelayConnection node={n} watch={data.viewOnly} onDirty={edited} />}
    </article>
  }

  if (data.editor) return <div className="page"><EditRelay key={state.document?.scope} data={data.editor} /></div>
  return <div className="page">
    {!data.editable ? <p role="alert" className="text-sm text-destructive">
      {t("本机节点配置暂不可用。请检查本机存储后重试。", "Local relay settings are unavailable. Check device storage and retry.")}</p>
      : data.locked && <p role="status" className="hint">{t("当前无法编辑，请先停止共享并断开远程会话。", "Editing is unavailable. Stop sharing and disconnect before editing.")}</p>}
    {data.changed && data.editable && <div className="panel flex flex-wrap items-center justify-between gap-3 px-5 py-3">
      <p role="status">{t("节点或登记设置已修改，保存后生效。", "Save to apply your relay or registration changes.")}</p>
      <Button disabled={locked} onClick={() => void step("save")}>{t("保存中继配置", "Save relay configuration")}</Button>
    </div>}
    <FieldError field="nodes" />
    <Card title={t("本机节点", "Local relays")}
      hint={t("接入码只保存在本机。添加节点不会上传接入码、加入互助或产生平台费用。", "Access codes stay on this device. Adding a relay does not publish it or incur platform charges.")}
      extra={data.editable && <div className="flex flex-wrap justify-end gap-2">
        {(data.canMeasure || data.measuring || state.platform === "mac") && <Button variant="outline" size="sm"
          disabled={pending || data.measuring || !data.canMeasure} onClick={() => void step("measure")}><Gauge />
          {data.measuring ? t("检测中…", "Checking…") : t("检测节点", "Check relays")}</Button>}
        <Button size="sm" disabled={locked} onClick={() => void step("add")}><Plus />{t("添加中继", "Add relay")}</Button>
      </div>}>
      {local.length ? local.map(row) : <p className="hint rounded-lg border border-dashed p-4 text-center">
        {t("还没有本机节点。准备好 TLS 地址和中继接入码即可添加。", "Add your first relay with its TLS endpoint and access code.")}</p>}
    </Card>
    <Card title={t("共享时登记", "Registration while sharing")}
      hint={t("登记后，主控端可用设备标识和配对码连接。请只在可信节点登记。", "Viewers use the relay ID and a pairing code to connect. Register only with trusted relays.")}>
      <Registration data={data} step={step} />
      {state.signedIn && data.syncedEnabled != null && <Registration data={data} step={step} synced />}
    </Card>
    {synced.length > 0 && <Card title={t("来自账号", "From account")}
      hint={t("这些节点由账号同步，沿用账号权限、配额和计费规则。", "These synced relays follow your account permissions, quotas and billing rules.")}>
      {synced.map(row)}
    </Card>}
    {data.manualDial && !data.changed && <Card title={t("临时连接", "One-time connection")}><RelayConnection watch={data.viewOnly} /></Card>}
  </div>
}
