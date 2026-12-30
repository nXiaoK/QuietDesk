import { Mic, ShieldQuestion } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import { useSensitive } from "./PrivateImage"
import type { HostState, PromptChoice } from "@/lib/rpc"
import { Button } from "./ui/button"
import { Card } from "./Controls"

export function VisitRequest() {
  const { state, run, t, pending } = useDesktop()
  const request = state.sharing.prompt
  if (!request) return null
  const answer = (choice: PromptChoice) => void run({ kind: "answerVisitor", data: { id: request.id, choice } })
  const mic = request.microphone
  return <section role="alert" key={request.id} className="flex flex-wrap items-center gap-2 border-b bg-selected px-5 py-3">
    {mic ? <Mic size={19} /> : <ShieldQuestion size={19} />}
    <div className="min-w-48 flex-1">
      <p className="font-medium wrap-anywhere">{request.peer}</p>
      <p className="hint">{request.target ? t("允许此设备通过本机连接 ", "Allow this device to connect through this computer to ") + request.target + "?" :
        request.mapping ? t("来自同账号设备。请选择本次允许的访问类型，端口映射还需逐个批准目标。", "Choose one type of access for your device. Each forwarding destination needs separate approval.") :
        mic ? t("请求将远端麦克风用作本机应用的输入。", "Allow remote microphone input to local apps?") :
        t("已通过配对，请确认本次桌面访问。", "Paired device requesting desktop access.")}</p>
    </div>
    <Button size="sm" variant="outline" disabled={pending} onClick={() => answer(mic ? "stopMicrophone" : "deny")}>{t("拒绝", "Deny")}</Button>
    {request.target ? <Button size="sm" disabled={pending} onClick={() => answer("allowTarget")}>{t("仅允许此目标", "Allow this target")}</Button> :
      mic ? <Button size="sm" disabled={pending} onClick={() => answer("allowMicrophone")}>{t("允许麦克风", "Allow microphone")}</Button> :
      <>
        <Button size="sm" variant="outline" disabled={pending} onClick={() => answer("view")}>{t("仅允许观看", "Allow viewing only")}</Button>
        {request.folder && <Button size="sm" variant="outline" className="max-w-full" disabled={pending} onClick={() => answer("files")}>
          <span className="truncate">{t("仅读写 ", "Files only in ") + request.folder}</span>
        </Button>}
        {request.mapping && <Button size="sm" variant="outline" disabled={pending} onClick={() => answer("mapping")}>{t("仅允许申请端口映射", "Request port mapping only")}</Button>}
        {request.allowInput && <Button size="sm" disabled={pending} onClick={() => answer("control")}>{t("允许本次控制", "Allow control once")}</Button>}
      </>}
  </section>
}

export function LocalPairing({ data }: { data: HostState }) {
  const { run, pending, t } = useDesktop()
  const local = data.desktopShare
  const code = useSensitive(local?.code)
  return <Card title={t("临时配对码", "Temporary pairing code")}
    hint={t("每次来访都需批准。停止共享后本次配对码失效。", "Approve each visit. Stopping sharing invalidates this code.")}>
    {data.pairing.available ? <div className="flex flex-wrap items-center gap-3">
      <code className="mr-auto select-text text-lg wrap-anywhere">{code ?? "••••••••"}</code>
      <Button variant="outline" size="sm" disabled={pending} onClick={() => void run({ kind: "revealPairing", data: { enabled: !code } })}>
        {code ? t("隐藏", "Hide") : t("显示配对码", "Show pairing code")}
      </Button>
    </div> : <p className="hint">{t("开启共享会自动生成配对码。", "Starting sharing generates a pairing code.")}</p>}
    {local?.wayland && <p className="hint">{t("批准后，在系统对话框中选择要共享的屏幕。", "After approval, choose a screen in the system dialog.")}</p>}
    {local?.microphone && <p className="hint">{local.microphone}</p>}
    {local?.micSession && <Button variant="outline" size="sm" disabled={pending}
      onClick={() => local.micSession && void run({ kind: "answerVisitor", data: { id: local.micSession, choice: "stopMicrophone" } })}>
      {t("停止麦克风", "Stop microphone")}</Button>}
  </Card>
}
