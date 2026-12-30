import { useDesktop, useDraft } from "@/lib/controller"
import type { ProxyState, ProxyStatus } from "@/lib/rpc"
import { Card, Select, TextField, Toggle } from "./Controls"
import { Button } from "./ui/button"

export function ProxySettings({ data }: { data: ProxyState }) {
  const { t } = useDesktop()
  return <div className="page">
    <p className="hint">{t("三个范围独立设置。启用后由代理解析目标域名，请只使用可信的代理和网络。", "Each scope is independent. Proxies resolve hostnames when enabled. Use a trusted proxy and network.")}</p>
    {data.profiles.map(current => <ScopeEditor key={current.profile.scope} current={current} />)}
  </div>
}

function ScopeEditor({ current }: { current: ProxyStatus }) {
  const { t, run, pending } = useDesktop()
  const { value, change, clear, dirty } = useDraft({ ...current.profile, username: "", password: "" })
  const { username, password, ...profile } = value
  const { scope, enabled, authentication } = profile
  const title = { account: t("账号服务", "Account services"), relay: t("应用中继", "App relays"), direct: t("设备直连", "Direct connections") }[scope]
  const empty = { username: "", password: "" }
  return <Card title={title}>
    {current.unreadable && <p role="alert" className="text-destructive">{t("无法读取已保存的代理，请重新配置。", "The saved proxy cannot be read. Enter a replacement.")}</p>}
    <form aria-label={title} className="space-y-4" onSubmit={async e => {
      e.preventDefault()
      if (!dirty || pending) return
      const credentials = enabled && authentication ? { username, password } : empty
      if (await run({ kind: "saveProxy", data: { profile, ...credentials } })) clear()
    }}>
      <Toggle label={t("此范围必经代理", "Require a proxy")} checked={enabled}
        onChange={enabled => change({ enabled, ...empty })} />
      {enabled && <>
        <div className="grid grid-cols-[1fr_2fr_1fr] gap-3">
          <Select label={t("协议", "Protocol")} field={scope + "-kind"} value={profile.kind} disabled={pending}
            onChange={kind => change({ kind: kind === "socks5" ? "socks5" : "connect" })}>
            <option value="connect">HTTP CONNECT</option><option value="socks5">SOCKS5</option>
          </Select>
          <TextField label={t("代理域名或 IP", "Proxy host")} field={scope + "-host"} disabled={pending}
            value={profile.host} onValue={host => change({ host })} maxLength={254} />
          <TextField label={t("端口", "Port")} field={scope + "-port"} disabled={pending} inputMode="numeric"
            value={profile.port} onValue={port => change({ port })} maxLength={5} />
        </div>
        <Toggle label={t("使用账号认证", "Authenticate")} checked={authentication}
          onChange={authentication => change({ authentication, ...empty })}
          hint={authentication ? t("保存时需要重新输入用户名和密码。", "Re-enter both credentials when saving.") : undefined} />
        {authentication && <div className="grid grid-cols-2 gap-3">
          <TextField label={t("用户名", "Username")} field={scope + "-username"} disabled={pending}
            value={username} onValue={username => change({ username })} maxLength={255} />
          <TextField label={t("密码", "Password")} field={scope + "-password"} type="password" disabled={pending}
            value={password} onValue={password => change({ password })} maxLength={255} />
        </div>}
      </>}
      {(dirty || enabled) && <div className="flex justify-end gap-2">
        {dirty && <Button type="button" variant="outline" disabled={pending} onClick={clear}>{t("还原", "Revert")}</Button>}
        <Button disabled={!dirty || pending} type="submit">{t("保存代理设置", "Save proxy")}</Button>
      </div>}
    </form>
  </Card>
}
