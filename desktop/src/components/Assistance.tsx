import { useEffect, useState } from "react"
import { Camera, Copy, Monitor, QrCode } from "lucide-react"
import { useDesktop, useUnsaved } from "@/lib/controller"
import type { AssistState, AssistStep } from "@/lib/rpc"
import { Card, TextField } from "./Controls"
import { QR } from "./PrivateImage"
import { Button } from "./ui/button"

export function Assistance({ data }: { data: AssistState }) {
  const { state, pending, t, run, confirm } = useDesktop()
  const [code, setCode] = useState("")
  const current = data.current
  useUnsaved(!current && code.length > 0)
  useEffect(() => { setCode("") }, [current, state.document?.scope, data.available])
  const action = async (step: AssistStep) => {
    if (step === "stop" && !await confirm(t("结束此次协助？", "End this assistance session?"),
      t("当前协助连接和邀请将失效。", "The current session and invitation will close."))) return
    if (step === "create" && code && !await confirm(t("清除已输入的协助码并生成邀请？", "Clear this code and generate an invitation?"))) return
    if (await run({ kind: "assistAction", data: { step, current, code: step === "claim" ? code.trim() : undefined } })) setCode("")
  }
  return <div className="page">
    <Card title={current ? t("协助会话", "Assistance session") : t("协助邀请", "Assistance invitation")}>
      <p role="status" className="wrap-anywhere">{data.status}</p>
      {current ? <>
        <p className="hint">{t("离开本页将结束协助。", "Leaving this page ends assistance.")}</p>
        <div className="flex flex-wrap items-center gap-2">
          {(data.viewing || data.camera) && <Button disabled={pending} onClick={() => void action("present")}>
            {data.camera ? <Camera /> : <Monitor />}{data.camera ? t("查看现场摄像", "Show camera") : t("显示画面", "Show video")}</Button>}
          {data.viewing && !data.camera && <span className="hint">{data.control ? t("已获准键鼠控制", "Keyboard and mouse control granted") : t("仅观看", "View only")}</span>}
          <Button variant="destructive" className="ms-auto" disabled={pending} onClick={() => void action("stop")}>{t("结束协助", "End assistance")}</Button>
        </div>
      </> : data.available && <form className="space-y-4" onSubmit={e => { e.preventDefault(); if (!pending && code.trim()) void action("claim") }}>
        <TextField field="code" label={t("求助者提供的协助码", "Invitation code")} type="password" disabled={pending} value={code} maxLength={80}
          hint={t("可输入 16 位协助码或扫码得到的邀请内容。", "Enter a 16-character code or paste the scanned invitation.")} onValue={setCode} />
        <div className="flex flex-wrap gap-2">
          <Button disabled={!code.trim() || pending} type="submit">{t("领取邀请", "Claim invitation")}</Button>
          <Button variant="outline" disabled={pending} type="button" onClick={() => void action("create")}>{t("生成邀请", "Generate invite")}</Button>
        </div>
      </form>}
    </Card>
    {data.invitation && current && <Card title={t("协助码", "Assistance code")}
      hint={t("请通过可信渠道交给求助者。二维码将在 60 秒后或窗口失焦时隐藏。", "Share through a trusted channel. The QR code hides after 60 seconds or when this window loses focus.")}>
      <QR label={t("协助二维码", "Assistance QR")} bits={data.qr} />
      <div className="flex flex-wrap gap-2">
        <Button variant="outline" disabled={pending} onClick={() => void action(data.qr ? "hide" : "reveal")}><QrCode />
          {data.qr ? t("隐藏", "Hide") : t("显示二维码", "Show QR code")}</Button>
        <Button variant="outline" disabled={pending} onClick={() => void action("copy")}><Copy />{t("复制协助码", "Copy code")}</Button>
      </div>
    </Card>}
  </div>
}
