import { Cable, Plus } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { MappingAccess, MappingAccessStep, MappingDevice, MappingForm, MappingRule, MappingState, MappingStep } from "@/lib/rpc"
import { Card, Select, TextField, Toggle } from "./Controls"
import { Button } from "./ui/button"

function RouteSelector({ device, route, mixed, onChange }: {
  device: MappingDevice; route?: string | null; mixed?: boolean; onChange: (route?: string) => void
}) {
  const { t, pending } = useDesktop()
  return <Select field="route" label={t("线路", "Route")} disabled={pending} value={mixed ? "-" : route ?? ""} onChange={value => onChange(value || undefined)}>
    {mixed && <option value="-" disabled>{t("多条线路", "Mixed")}</option>}
    <option value="">{t("自动选路", "Automatic")}</option>
    {device.routes.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
  </Select>
}

function Editor({ data, form }: { data: MappingState; form: MappingForm }) {
  const { pending, run, send, t } = useDesktop()
  const { value, change } = useDraft(form)
  const selected = data.devices.find(item => item.id === value.device)
  const save = (start: boolean) => run({ kind: "saveMapping", data: { form: value, start } })
  const valid = selected && (!value.route || selected.routes.some(r => r.id === value.route))
  return <Card title={form.editing ? t("编辑 TCP 规则", "Edit TCP rule") : t("添加 TCP 规则", "Add TCP rule")}
    hint={t("本地仅监听 127.0.0.1。请让对方确认目标服务。", "Only 127.0.0.1 is bound locally. Ask the remote user to verify the destination.")}>
    <Select field="device" label={t("授权设备", "Authorized device")} disabled={pending} value={selected?.id ?? ""}
      onChange={device => {
        const item = data.devices.find(item => item.id === device)
        change({ device, route: item?.routes.length === 1 ? item.routes[0]?.id : undefined, session: item?.connected ?? false })
      }}>
      {!selected && <option value="" disabled>{t("设备已不可用，请重新选择", "Device unavailable. Select another.")}</option>}
      {data.devices.map(device => <option key={device.id} value={device.id}>{device.name}</option>)}
    </Select>
    {!!selected?.routes.length && <RouteSelector device={selected} route={value.route} onChange={route => change({ route })} />}
    {data.persistent && <TextField label={t("规则名称", "Name")} field="name" disabled={pending} value={value.name} onValue={name => change({ name })} maxLength={256} />}
    <div className="grid gap-3 md:grid-cols-[1fr_2fr_1fr]">
      <TextField label={t("本地端口", "Local port")} field="local" disabled={pending} value={value.local} onValue={local => change({ local })}
        inputMode="numeric" maxLength={5} hint={data.persistent ? undefined : t("留空自动分配", "Blank for automatic")} />
      <TextField label={t("目标地址", "Target host")} field="host" disabled={pending} value={value.host} onValue={host => change({ host })}
        maxLength={64} hint={t("目标设备的回环或内网 IP", "Loopback or private IP on the remote network")} />
      <TextField label={t("目标端口", "Target port")} field="port" disabled={pending} value={value.port} onValue={port => change({ port })}
        inputMode="numeric" maxLength={5} hint={data.persistent ? t("留空使用本地端口", "Defaults to local port") : undefined} />
    </div>
    {data.persistent ? <Toggle label={t("随远控会话运行", "Run with the remote session")} checked={value.session} onChange={session => change({ session })}
      hint={t("关闭后可独立运行。", "Turn off to run independently.")} /> :
      <p className="hint">{value.session ? t("会话结束时停止。", "Stops when the session ends.") : t("授权结束时自动停止。", "Stops when authorization expires.")}</p>}
    <div className="flex flex-wrap justify-end gap-2">
      <Button variant="outline" disabled={pending} onClick={() => void send({ kind: "dismiss" })}>{t("取消", "Cancel")}</Button>
      {data.persistent && <Button variant="outline" disabled={pending || !valid} onClick={() => void save(false)}>{t("保存", "Save")}</Button>}
      <Button disabled={pending || !valid} onClick={() => void save(true)}>{data.persistent ? t("保存并启用", "Save and start") : t("启动映射", "Start mapping")}</Button>
    </div>
  </Card>
}

function SwitchRoute({ device, rule, related }: { device: MappingDevice; rule?: MappingRule; related: MappingRule[] }) {
  const { t, run, confirm, pending } = useDesktop()
  const first = rule ?? related[0]!
  const mixed = !rule && related.some(item => item.route !== first.route)
  const { value, change, dirty, clear } = useDraft({ route: first.route, mixed })
  const apply = async () => {
    if (!rule || rule.enabled) {
      const prompt = rule ? t("切线会重新打开映射，继续吗？", "Reopen this mapping on another route?") :
        t("切换此设备的全部映射线路？", "Switch all mappings for this device?")
      if (!await confirm(prompt, device.name)) return
    }
    if (await run({ kind: "switchMapping", data: { id: rule?.id, device: device.id, route: value.route } })) clear()
  }
  return <div className="grid items-end gap-2 md:grid-cols-[1fr_auto]">
    <RouteSelector device={device} route={value.route} mixed={value.mixed} onChange={route => change({ route, mixed: false })} />
    <Button variant="outline" disabled={pending || !dirty || value.mixed} onClick={() => void apply()}>{t("切换线路", "Switch route")}</Button>
  </div>
}

function Rule({ data, rule }: { data: MappingState; rule: MappingRule }) {
  const { t, run, pending, confirm } = useDesktop()
  const device = data.devices.find(item => item.id === rule.device)
  const change = async (step: MappingStep) => {
    if (step === "remove" && !await confirm(t("移除这条映射规则？", "Remove this mapping?"), rule.name)) return
    if (step === "stop" && !await confirm(t("断开通过此映射建立的连接？", "Disconnect clients using this mapping?"), rule.name)) return
    await run({ kind: "changeMapping", data: { id: rule.id, step } })
  }
  return <Card title={rule.name} hint={rule.detail ?? undefined}>
    <p className="break-words">{rule.session ? t("随远控会话", "With session") : data.persistent ? t("独立运行", "Independent") : t("临时映射", "Temporary mapping")} · {rule.status}</p>
    {device && device.routes.length > 1 && <SwitchRoute device={device} rule={rule} related={[rule]} />}
    <div className="flex flex-wrap gap-2">
      {rule.enabled ? <Button variant="outline" disabled={pending} onClick={() => void change("stop")}>{t("停止映射", "Stop")}</Button> :
        data.persistent && <Button disabled={pending || !device} onClick={() => void change("start")}>{t("启用", "Start")}</Button>}
      {data.persistent && <Button variant="outline" disabled={pending || rule.enabled} onClick={() => void change("edit")}>{t("编辑", "Edit")}</Button>}
      {(data.persistent || !rule.enabled) && <Button variant="destructive" disabled={pending} onClick={() => void change("remove")}>{t("移除", "Remove")}</Button>}
    </div>
  </Card>
}

function Access({ data }: { data: MappingAccess }) {
  const { t, run, pending, confirm } = useDesktop()
  const act = async (step: MappingAccessStep, id?: string, name?: string) => {
    if (step === "disable" && !await confirm(t("停止本机映射服务？", "Stop local hosting?"))) return
    if (["revoke", "forget"].includes(step) && !await confirm(t("撤销这项授权？", "Revoke this access?"), name)) return
    await run({ kind: "mappingPermission", data: { step, id } })
  }
  return <Card title={t("本机映射授权", "Local authorization")} hint={data.status}>
    <Toggle label={t("允许远端申请映射", "Accept mapping requests")} checked={data.enabled} onChange={on => void act(on ? "enable" : "disable")} />
    {data.pending.map(item => <div key={item.id} className="flex flex-wrap items-center gap-2">
      <span className="min-w-0 flex-1 wrap-anywhere">{item.name}</span>
      <Button variant="outline" disabled={pending} onClick={() => void act("deny", item.id)}>{t("拒绝", "Deny")}</Button>
      <Button disabled={pending} onClick={() => void act("review", item.id)}>{t("在本机确认", "Review locally")}</Button>
    </div>)}
    {([data.allowed, data.trusted] as const).map((items, i) => items.map(item => <div key={item.id} className="flex items-center gap-2">
      <span className="min-w-0 flex-1 wrap-anywhere">{item.name}</span>
      <Button variant="outline" disabled={pending} onClick={() => void act(i ? "forget" : "revoke", item.id, item.name)}>
        {i ? t("撤销设备授权", "Revoke device") : t("撤销目标授权", "Revoke target")}</Button>
    </div>))}
  </Card>
}

export function PortMappings({ data }: { data: MappingState }) {
  const { t, run, pending } = useDesktop()
  const available = data.devices.length > 0
  return <div className="page">
    {data.error && <p role="alert" className="text-destructive">{data.error}</p>}
    {data.editor ? <Editor data={data} form={data.editor} /> : <>
      <Card title={t("TCP 端口映射", "TCP port mappings")} hint={available ?
        t("关闭页面不会中断已启动的映射。", "Leaving this page keeps active mappings running.") :
        data.persistent ? t("请先保存一台设备。", "Save a device first.") : t("请先连接设备或开启同账号共享。", "Connect to a device or enable sharing on your account.")}>
        <Button disabled={!available || pending} onClick={() => void run({ kind: "addMapping" })}><Plus />{t("添加规则", "Add rule")}</Button>
        {!data.rules.length && <p className="hint flex items-center gap-2"><Cable size={16} />{t("暂无映射", "No mappings")}</p>}
      </Card>
      {data.devices.filter(d => d.routes.length > 1).map(device => {
        const related = data.rules.filter(r => r.device === device.id)
        return related.length > 0 && <Card title={device.name} key={device.id}
          hint={t("批量切换此设备的全部映射，运行中的规则将重新打开。", "Switch all mappings for this device and reopen active rules.")}>
          <SwitchRoute device={device} related={related} />
        </Card>
      })}
      {data.rules.map(rule => <Rule key={rule.id} rule={rule} data={data} />)}
      {data.access && <Access data={data.access} />}
    </>}
  </div>
}
