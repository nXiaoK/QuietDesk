import { Fingerprint, Globe, Link2, Monitor } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { AccountLogin, AccountStep } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, TextField } from "./Controls"

export function SignIn({ data, busy }: { data: AccountLogin; busy: boolean }) {
  const { t, run, confirm } = useDesktop()
  const server = useDraft({ url: data.url })
  const login = useDraft({ username: "", password: "", totp: "" })
  const link = useDraft({ link: "" })
  const act = (step: AccountStep) => run({ kind: "accountAction", data: { step } })
  const pin = data.pin
  const blocked = !data.configured || busy || server.dirty
  const clear = async () => {
    if (await confirm(t("清除账号服务器配置？", "Clear server configuration?"), data.url) && await act("clearServer")) {
      server.clear()
      login.clear()
    }
  }
  async function trust() {
    if (pin && await confirm(t("已通过可信渠道核对服务器指纹？", "Verified this fingerprint through a trusted channel?"),
      [pin.url, pin.fingerprint].join("\n"), t("确认信任", "Trust"))) await act("trust")
  }
  if (pin && !data.pending) return <Card title={t("核对服务器指纹", "Verify server fingerprint")} hint={pin.url} extra={<Fingerprint size={26} />}>
    <code className="block select-text rounded-lg bg-surface p-3 break-all">{pin.fingerprint}</code>
    <div className="flex justify-end gap-2">
      <Button variant="outline" disabled={busy} onClick={() => void act("reject")}>{t("取消", "Cancel")}</Button>
      <Button disabled={busy} onClick={() => void trust()}>{t("信任服务器", "Trust server")}</Button>
    </div>
  </Card>
  return <>
    {data.verify && <Card title={t("两步验证", "Two-factor authentication")}>
      <Button disabled={busy} onClick={() => void act("verify")}><Globe />{t("在网页开启", "Configure in browser")}</Button>
    </Card>}
    {data.pending ? <Card title={t("正在登录", "Signing in")} hint={data.message || undefined}>
      {data.code && <code className="block select-text text-2xl font-semibold tracking-widest">{data.code}</code>}
      {data.expires && <p className="hint">{t("有效期至", "Expires")} {new Date(data.expires * 1000).toLocaleString()}</p>}
      <Button variant="outline" disabled={busy} onClick={() => void act("cancelLogin")}>{t("取消登录", "Cancel sign-in")}</Button>
    </Card> : <>
      <Card title={t("账号服务器", "Account server")}>
        <form className="flex flex-wrap items-end gap-2" onSubmit={async event => {
          event.preventDefault()
          if (!busy && await run({ kind: "setAccountServer", data: { url: server.value.url.trim() } })) server.clear()
        }}>
          <div className="min-w-48 flex-1">
            <TextField label={t("服务地址", "Server URL")} field="url" value={server.value.url} onValue={url => server.change({ url })}
              placeholder="https://example.com" disabled={busy} maxLength={512} />
          </div>
          {data.canClear && <Button type="button" variant="outline" disabled={busy} onClick={() => void clear()}>{t("清除", "Clear")}</Button>}
          <Button type="submit" variant={data.configured && !server.dirty ? "outline" : "default"} disabled={busy}>{t("连接服务器", "Connect")}</Button>
        </form>
        {server.dirty && <p className="hint">{t("请先连接新地址，再登录。", "Connect to the new server before signing in.")}</p>}
      </Card>
      <Card title={t("密码登录", "Password sign-in")} hint={data.hint ?? undefined}>
        <form className="space-y-4" onSubmit={async event => {
          event.preventDefault()
          if (!blocked && await run({ kind: "signIn", data: login.value })) login.clear()
        }}>
          <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
            <TextField label={t("账号", "Username")} field="username" value={login.value.username} disabled={busy}
              onValue={username => login.change({ username })} maxLength={254} />
            <TextField label={t("密码", "Password")} field="password" type="password" disabled={busy} maxLength={512}
              value={login.value.password} onValue={password => login.change({ password })} />
          </div>
          <TextField label={t("两步验证码", "Authenticator code")} field="totp" type="password" disabled={busy} maxLength={32}
            hint={t("启用两步验证时填写", "Only if enabled")} value={login.value.totp} onValue={totp => login.change({ totp })} />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" disabled={blocked}>{t("登录", "Sign in")}</Button>
            {data.register && <Button type="button" disabled={blocked} variant="outline" onClick={() => void act("register")}>{t("注册账号", "Register")}</Button>}
            {data.forgot && <Button type="button" disabled={blocked} variant="ghost" onClick={() => void act("forgot")}>{t("忘记密码", "Forgot password")}</Button>}
          </div>
        </form>
      </Card>
      <Card title={t("其他登录方式", "Other sign-in methods")}>
        <form className="space-y-3" onSubmit={async event => {
          event.preventDefault()
          if (!busy && await run({ kind: "signInLink", data: { link: link.value.link.trim() } })) link.clear()
        }}>
          <TextField field="link" type="password" label={t("登录链接", "Sign-in link")} maxLength={512} disabled={busy}
            value={link.value.link} onValue={value => link.change({ link: value })} />
          <div className="flex flex-wrap gap-2">
            <Button type="submit" disabled={busy || !link.value.link}><Link2 />{t("使用登录链接", "Use link")}</Button>
            <Button type="button" disabled={blocked} variant="outline" onClick={() => void act("deviceCode")}><Monitor />{t("生成设备码", "Get a device code")}</Button>
          </div>
        </form>
      </Card>
    </>}
  </>
}
