import { useEffect, useState } from "react"
import { Clipboard, ShieldCheck } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { InstallMethod, TrafficState } from "@/lib/rpc"
import { Card, Select, TextField } from "./Controls"
import { Button } from "./ui/button"
import { useSensitive } from "./PrivateImage"

export function NodeDeployment({ data }: { data: TrafficState }) {
  const { t, send, run, pending } = useDesktop()
  const { value, change, clear } = useDraft({ name: "", address: "", region: "", carrier: "" })
  const [method, choose] = useState<InstallMethod>("docker")
  const [errors, report] = useState<Record<string, string>>({})
  const result = useSensitive(data.deployment)
  useEffect(() => { if (result) clear() }, [result?.id])
  const locked = data.loading || pending
  const issue = () => {
    const name = value.name.trim(), address = value.address.trim()
    const region = value.region.trim(), carrier = value.carrier.trim()
    const issues: Record<string, string> = {}
    if (!name || [...name].length > 40) issues.name = t("请输入 1 至 40 字的名称。", "Enter a name of 1–40 characters.")
    const endpoint = /^(?:tls:\/\/)?(?:[\p{L}\p{N}._-]+|\[[a-fA-F0-9:.]+\])(?::([0-9]{1,5}))?$/u.exec(address)
    if (!endpoint || (endpoint[1] && (+endpoint[1] < 1 || +endpoint[1] > 65535)))
      issues.address = t("请填写公网域名或 IP 与端口。", "Enter a public host and port.")
    for (const [key, field] of Object.entries({ region, carrier }))
      if (!/^[\p{L}\p{N} ·_-]{0,32}$/u.test(field)) issues[key] = t("请使用文字、数字、空格或 - _ ·，限 32 字。", "Use up to 32 letters, digits, spaces or - _ ·.")
    report(issues)
    if (!Object.keys(issues).length) void run({ kind: "deployRelay", data: { name, address, region, carrier } })
  }
  return <Card title={t("添加我的节点", "Add a relay")}
    hint={t("节点默认仅自用。运行命令后，中继会在本地生成密钥并自动注册。", "Private by default. Run the command to generate local keys and register the relay.")}>
    {result ? <>
      <Select label={t("部署方式", "Installation")} field="method" value={method} onChange={s => choose(s as InstallMethod)}>
        <option value="docker">Docker</option><option value="systemd">systemd</option>
        <option value="binary">quietdesk-relay</option>
      </Select>
      {method === "systemd" && <p className="hint">{t("将当前版本的 quietdesk-relay 安装到 /usr/local/bin，使用管理员权限执行。节点会立即启动并随系统开机自启。",
        "Install the current quietdesk-relay in /usr/local/bin and run as root. The relay starts now and at boot.")}</p>}
      <div className="rounded-lg border bg-surface p-4">
        <code className="block text-xs leading-relaxed wrap-anywhere">{result[method]}</code>
      </div>
      <p className="hint"><ShieldCheck size={15} className="mr-2 inline" />{t("一次性令牌仅在复制时填入，失焦后清除。请只在自己的中继服务器上运行，注意清理命令历史。有效期至 ", "The one-use token is filled in on copy and cleared on blur. Only run on your own relay. Clear shell history. Expires ")}
        {new Date(result.expires * 1000).toLocaleString()}</p>
      <div className="flex flex-wrap gap-2">
        <Button disabled={locked} onClick={() => void run({ kind: "copyDeployment", data: { id: result.id, method } })}><Clipboard />{t("复制完整命令", "Copy full command")}</Button>
        <Button variant="outline" disabled={locked} onClick={() => void run({ kind: "readHub" })}>{t("检查注册状态", "Check registration")}</Button>
        <Button variant="ghost" onClick={() => void send({ kind: "dismiss" })}>{t("完成", "Done")}</Button>
      </div>
    </> : <form className="space-y-4" onSubmit={e => { e.preventDefault(); issue() }}>
      <TextField field="name" label={t("节点名称", "Relay name")} value={value.name} onValue={name => change({ name })} maxLength={40} error={errors.name} />
      <TextField field="address" label={t("连接地址", "Public endpoint")} value={value.address} onValue={address => change({ address })}
        maxLength={272} placeholder="relay.example.com:7443" error={errors.address} />
      <div className="grid grid-cols-2 gap-3">
        <TextField field="region" label={t("地区（选填）", "Region (optional)")} value={value.region} onValue={region => change({ region })} maxLength={32} error={errors.region} />
        <TextField field="carrier" label={t("运营商（选填）", "Carrier (optional)")} value={value.carrier} onValue={carrier => change({ carrier })} maxLength={32} error={errors.carrier} />
      </div>
      <p className="hint">{t("公开互助时地区和运营商将展示在广场。不要填写个人信息。再次签发会使同地址的旧令牌失效。", "Region and carrier are public when sharing. Omit personal details. A new command invalidates any previous token for this address.")}</p>
      <Button type="submit" disabled={locked || !data.hub?.canRegister}>{t("生成部署命令", "Generate command")}</Button>
    </form>}
  </Card>
}
