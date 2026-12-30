import { useEffect, useRef } from "react"
import { RefreshCw, Globe, Link2, Monitor } from "lucide-react"
import { useDesktop, useDraft } from "@/lib/controller"
import type { AccountLogin, AccountStep } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, TextField } from "./Controls"

export function SignIn({ data, busy }: { data: AccountLogin; busy: boolean }) {
  const { t, run } = useDesktop()
  const login = useDraft({ username: "", password: "", totp: "" })
  const link = useDraft({ link: "" })
  const act = (step: AccountStep) => run({ kind: "accountAction", data: { step } })
  const probed = useRef(false)
  const official = data.url === "https://desk.xiaok.eu.org"
  const blocked = !official || !data.configured || busy
  useEffect(() => {
    if (!official || busy || data.pending || probed.current) return
    probed.current = true
    void run({ kind: "accountAction", data: { step: "probe" } })
  }, [busy, data.pending, official, run])

  if (!official) return <p role="alert">{t("账号服务来源无效，请更新客户端。", "Invalid account service. Update QuietDesk to sign in.")}</p>
  return <>
    {data.verify && <Card title={t("两步验证", "Two-factor authentication")}>
      <Button disabled={busy} onClick={() => void act("verify")}><Globe />{t("在网页开启", "Configure in browser")}</Button>
    </Card>}
    {data.pending ? <Card title={t("正在登录", "Signing in")} hint={data.message || undefined}>
      {data.code && <code className="block select-text text-2xl font-semibold tracking-widest">{data.code}</code>}
      {data.expires && <p className="hint">{t("有效期至", "Expires")} {new Date(data.expires * 1000).toLocaleString()}</p>}
      <Button variant="outline" disabled={busy} onClick={() => void act("cancelLogin")}>{t("取消登录", "Cancel sign-in")}</Button>
    </Card> : <>
      <Card title={t("密码登录", "Password sign-in")} hint={data.hint ?? undefined}
        extra={<Button size="sm" variant="ghost" disabled={busy} onClick={() => void act("probe")}>
          <RefreshCw />{t("重试连接", "Retry connection")}</Button>}>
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
