import { useDesktop, useDraft } from "@/lib/controller"
import type { Effect, KeyPolicy, PrivacyState, UnlockState } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card, Select, TextField, Toggle } from "./Controls"

function Unlock({ data }: { data: UnlockState }) {
  const { t, run, pending, confirm } = useDesktop()
  const { value, change, clear } = useDraft({ credential: data.credential, password: "", automatic: data.automatic }, data.credential)
  const remove = async () => {
    if (await confirm(t("删除此设备在本机保存的锁屏密码？", "Remove the saved lock screen password for this device?"))) {
      await run({ kind: "removeUnlock", data: { id: data.credential } })
    }
  }
  return <Card title={t("自动解锁", "Automatic unlock")} hint={data.status}>
    <TextField field="password" label={t("锁屏密码", "Lock screen password")} type="password" autoComplete="new-password"
      value={value.password} onValue={password => change({ password })}
      hint={data.saved ? t("已保存，留空保持原密码。", "Leave blank to keep the saved password.") :
        data.account ? t("存入本机钥匙串，绑定此账号和已验证设备。", "Stored in the local keychain for this account and verified device.") :
          t("存入本机钥匙串，绑定当前配对记录。", "Stored in the local keychain for this pairing.")} />
    <Toggle label={t("连接时自动解锁", "Unlock when connecting")} checked={value.automatic} onChange={automatic => change({ automatic })} />
    <div className="flex flex-wrap gap-2">
      <Button disabled={pending} onClick={async () => {
        const success = await run({ kind: "saveUnlock", data: value })
        if (success) clear()
        else change({ password: "" })
      }}>{t("保存解锁设置", "Save unlock settings")}</Button>
      {data.saved && <>
        <Button variant="outline" disabled={pending || !data.available} onClick={() => void run({ kind: "unlockNow", data: { id: data.credential } })}>{t("立即解锁", "Unlock now")}</Button>
        <Button variant="ghost" className="text-destructive" disabled={pending} onClick={() => void remove()}>{t("删除密码", "Delete password")}</Button>
      </>}
    </div>
  </Card>
}

export function SessionPrivacy({ data }: { data: PrivacyState }) {
  const { t, run, pending } = useDesktop()
  const effect = (effect: Effect, label: string, checked: boolean, available = true) =>
    <Toggle label={label} checked={checked} disabled={data.locked || !available} onChange={enabled => void run({ kind: "setEffect", data: { effect, enabled } })} />
  if (data.ended) return <p className="page">{t("此远程会话已结束。", "This session has ended.")}</p>
  return <div className="page">
    <Card title={data.name} hint={data.status}>
      {effect("mute", t("被控静音", "Mute host"), data.muted)}
      {effect("curtain", t("防窥模式", "Privacy curtain"), data.curtain)}
      {effect("dim", t("内屏调暗", "Dim built-in display"), data.dim, data.canDim)}
      {effect("lock", t("断开锁屏", "Lock on disconnect"), data.lock, data.canLock)}
      <p className="hint">{t("成功启用的选项随记录保存。软件遮罩可能无法遮住系统安全界面或 Mission Control，本机可按 Ctrl+Option+Esc 退出。调暗仅限内建屏幕，异常退出可能无法锁屏。",
        "Confirmed choices are saved. The curtain may not cover system prompts or Mission Control. Ctrl+Option+Esc exits locally. Dimming affects the built-in display only. Locking requires a running host.")}</p>
    </Card>
    <Card title={data.keyboardTitle} hint={data.keyboardDetail}>
      <p>{data.keyboardStatus}</p>
      {data.overrideKeys && <Select field="preference" label={t("此设备的快捷键", "Shortcuts on this device")} value={data.overrideKeys}
        disabled={pending} onChange={key => void run({ kind: "setKeyboard", data: { preference: key as KeyPolicy } })}>
        <option value="inherit">{t("跟随全局设置", "Use default")}</option>
        <option value="forward">{t("发送到远端", "Forward to remote")}</option>
        <option value="local">{t("留在本机", "Keep local")}</option>
      </Select>}
      {data.missingPermission && <Button variant="outline" disabled={pending} onClick={() => void run({ kind: "showKeyboardPermissions" })}>{t("查看所需权限", "Review permissions")}</Button>}
    </Card>
    {!!data.desktopActions.length && <Card title={t("远程桌面操作", "Remote desktop actions")} hint={data.desktopStatus}>
      <div className="flex flex-wrap gap-2">{data.desktopActions.map(item => <Button key={item.id} variant="outline" disabled={pending || data.unavailable}
        onClick={() => void run({ kind: "desktopAction", data: { id: item.id } })}>{item.name}</Button>)}</div>
    </Card>}
    {data.unlock ? <Unlock data={data.unlock} /> : <p className="hint">{t("自动解锁需要已验证的配对或同账号设备。", "Automatic unlock requires a verified paired or personal device.")}</p>}
  </div>
}
