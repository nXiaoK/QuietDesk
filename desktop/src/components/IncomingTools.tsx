import { useEffect, useRef, useState } from "react"
import { Dialog } from "radix-ui"
import { ArrowLeft, Send } from "lucide-react"
import type { DrawingState, HostGrant, HostSession, HostSessionRequest } from "@/lib/rpc"
import { CommandErrors, useDesktop, useDraft } from "@/lib/controller"
import { Button } from "./ui/button"
import { Card, FieldError, Select, TextField, Toggle } from "./Controls"
import { AnnotationBoard, HoldToTalk } from "./SessionInput"
import { Thumbnail } from "./PrivateImage"

function useTool(data: HostSession) {
  const { run } = useDesktop()
  return (step: HostSessionRequest["step"], args?: Omit<HostSessionRequest, "step" | "key">) =>
    run({ kind: "hostSession", data: { key: data.key, step, ...args } })
}

function Chat({ data }: { data: HostSession }) {
  const { t, pending } = useDesktop()
  const tool = useTool(data)
  const { value, change, clear } = useDraft({ text: "" })
  const history = useRef<HTMLDivElement>(null)
  const pinned = useRef(true)
  useEffect(() => {
    const panel = history.current
    if (pinned.current && panel) panel.scrollTop = panel.scrollHeight
  }, [data.messages])
  async function send() {
    if (!value.text.trim() || pending || !data.chatReady) return
    if (await tool("sendChat", { text: value.text })) clear()
  }
  return <Card title={t("会话聊天", "Session chat")} hint={data.chatReady ? undefined : t("等待对方同意聊天", "Waiting for the other participant")}>
    <div className="max-h-64 space-y-2 overflow-auto" role="log" aria-live="polite" ref={history} onScroll={event => {
      const panel = event.currentTarget
      pinned.current = panel.scrollHeight - panel.scrollTop - panel.clientHeight < 32
    }}>
      {data.messages.map((message, index) => <div key={index} className={message.incoming ? "mr-9" : "ml-9 text-right"}>
        <span className="hint block truncate">{message.incoming ? data.name : t("我", "Me")}</span>
        <p dir="auto" className={"inline-block max-w-full select-text rounded-xl px-3 py-2 text-start whitespace-pre-wrap wrap-anywhere " +
          (message.incoming ? "bg-secondary" : "bg-selected text-selection-ink")}>{message.text}</p>
      </div>)}
    </div>
    {data.chatReady && <div className="flex items-end gap-2">
      <textarea className="min-h-16 min-w-0 flex-1 resize-y rounded-lg border p-2" aria-label={t("发送内容", "New message")}
        placeholder={t("回车发送，Shift+回车换行", "Enter to send, Shift+Enter for a new line")}
        maxLength={4096} value={value.text} disabled={pending} onChange={e => change({ text: e.currentTarget.value })}
        onKeyDown={event => {
          if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) { event.preventDefault(); void send() }
        }} />
      <Button disabled={pending || !value.text.trim()} onClick={() => void send()}><Send />{t("发送", "Send")}</Button>
    </div>}
    <FieldError field="text" />
  </Card>
}

function Drawing({ data, board }: { data: HostSession; board: DrawingState }) {
  const { t, pending, state } = useDesktop()
  const tool = useTool(data)
  const { value, change, clear, dirty } = useDraft({ text: board.label })
  return <Card title={t("画面标注", "Annotations")}
    hint={t("标注基于本次共享画面。在共享屏幕打开工作台时，对方也可能看到这里。", "Annotations follow the shared image. The workspace may be visible if it is on the shared display.")}>
    {board.thumbnail ? <AnnotationBoard token={board.token ?? state.document!.scope} label={t("会话标注图层", "Annotation layer")} data={board} /> :
      <p className="hint">{t("等待已授权的实时画面，标注已暂停。", "Waiting for an authorized live image. Drawing is paused.")}</p>}
    {board.pointersAvailable && <Toggle label={t("使用指针", "Use pointer")} checked={board.pointing}
      onChange={enabled => void tool("setPointer", { enabled })} />}
    {board.pointing && <>
      <TextField field="caption" label={t("指针标签", "Pointer label")} value={value.text} onValue={text => change({ text })} />
      <Button size="sm" disabled={!dirty || pending} onClick={async () => { if (await tool("setCaption", value)) clear() }}>{t("更新标签", "Change label")}</Button>
    </>}
    <Button variant="outline" size="sm" disabled={pending || !board.thumbnail} onClick={() => void tool("clearDrawing", board.token ? { id: board.token } : undefined)}>{t("清除我的标注", "Clear my annotations")}</Button>
  </Card>
}

function Peripherals({ data }: { data: HostSession }) {
  const { t, confirm, pending } = useDesktop()
  const { serial, print, camera, reverse } = data
  const tool = useTool(data)
  const [port, choose] = useState("")
  const valid = serial?.ports.some(row => row.id === port)
  return <>
    {reverse && <Card title={t("反向共享", "Reverse sharing")} hint={reverse.notice ?? undefined}>
      <div className="flex flex-wrap gap-2">
        {reverse.phase === "idle" ? <Button disabled={pending} onClick={() => void tool("inviteReverse")}>{t("邀请对方共享屏幕", "Invite to share screen")}</Button> :
          <Button variant="outline" disabled={pending} onClick={() => void tool("stopReverse")}>
            {reverse.phase === "invited" ? t("取消邀请", "Cancel invitation") : reverse.phase === "offered" ? t("拒绝", "Reject") : t("结束反向共享", "End reverse sharing")}
          </Button>}
        {reverse.phase === "offered" && <Button disabled={pending} onClick={() => void tool("acceptReverse")}>{t("审查观看权限", "Review viewing permissions")}</Button>}
      </div>
    </Card>}
    {camera && <Card title={t("摄像头", "Camera")} hint={camera.status ?? undefined}>
      <Button disabled={!camera.available || pending} onClick={() => void tool("chooseCamera")}>{camera.active ? t("切换摄像头", "Switch camera") : t("选择并共享摄像头", "Choose and share a camera")}</Button>
      {camera.active && <Button variant="destructive" disabled={pending} onClick={() => void tool("stopCamera")}>{t("立即停止", "Stop camera")}</Button>}
    </Card>}
    {serial && <Card title={t("串口转发", "Serial forwarding")} hint={serial.status}>
      {serial.idle ? <>
        <Button disabled={pending} variant="outline" onClick={() => void tool("loadPorts")}>{t("刷新设备", "Refresh devices")}</Button>
        {!!serial.ports.length && <>
          <Select label={t("本机串口", "Local port")} field="port" value={valid ? port : ""} onChange={choose}>
            <option value="" disabled>{t("请选择设备", "Select a device")}</option>
            {serial.ports.map(port => <option value={port.id} key={port.id}>{port.name}</option>)}
          </Select>
          <Button disabled={pending || !valid} onClick={() => void tool("startSerial", { id: port })}>{t("批准读取并发送请求", "Approve reading and request forwarding")}</Button>
        </>}
      </> : <Button variant="destructive" disabled={pending} onClick={() => void tool("stopSerial")}>{t("立即停止", "Stop")}</Button>}
    </Card>}
    {print && <Card title={t("PDF 打印", "PDF printing")} hint={print.status}>
      <Thumbnail image={print.thumbnail} label={t("首页预览", "First page")} />
      <div className="flex flex-wrap gap-2">
        {print.available && <Button disabled={pending} onClick={() => void tool("choosePdf")}>{t("选择 PDF 交给对方打印", "Choose PDF for remote printing")}</Button>}
        {print.queueAvailable && <Button variant="outline" disabled={pending} onClick={() => void tool("startQueue")}>{t("开启本次会话的打印队列", "Start a print queue")}</Button>}
        {print.job && <Button disabled={pending} onClick={() => void tool("sendJob", { id: print.job })}>{t("发送给对方", "Send to peer")}</Button>}
        {(print.queued || print.active) && <Button variant="destructive" disabled={pending} onClick={async () => {
          if (!print.queued || await confirm(t("关闭并丢弃打印队列？", "Discard this print queue?"))) await tool("stopPrint")
        }}>{print.queued ? t("关闭并丢弃队列", "Discard queue") : t("取消 PDF 任务", "Cancel job")}</Button>}
      </div>
    </Card>}
  </>
}

export function IncomingTools({ data, back }: { data: HostSession; back: () => Promise<boolean> }) {
  const { t, confirm, pending, run, state, failure } = useDesktop()
  const tool = useTool(data)
  const labels: Record<HostGrant, string> = {
    chat: t("允许会话聊天", "Session chat"), screenshot: t("允许对方保存截图", "Allow screenshots"),
    annotation: t("允许画面标注", "Allow annotations"), speak: t("允许使用本机麦克风", "Enable local microphone"),
    listen: t("接收对方语音", "Receive peer voice"), files: t("允许本次配对码会话传输文件", "Allow pairing-code file transfers"),
    pen: t("允许压感笔输入", "Allow pen input"), touch: t("允许多点触控", "Allow multitouch"),
    summary: t("允许读取系统摘要", "Allow system summary"), recording: t("允许申请录制", "Allow recording requests"),
  }
  const close = () => { if (!pending) void back() }
  return <Dialog.Root open onOpenChange={open => { if (!open) close() }}>
    <Dialog.Portal>
      <Dialog.Overlay className="fixed inset-0 z-30 bg-black/20" />
      <Dialog.Content data-incoming-tools="" className="fixed inset-y-0 right-0 z-40 flex w-[510px] max-w-[88vw] flex-col border-l bg-background shadow-xl outline-none motion-safe:animate-in motion-safe:slide-in-from-right"
        onEscapeKeyDown={e => { e.preventDefault(); close() }}>
        <header className="flex items-start gap-3 border-b p-4">
          <button className="icon-button" aria-label={t("返回本机共享", "Back to sharing")} onClick={close}><ArrowLeft size={18} /></button>
          <div className="min-w-0">
            <Dialog.Title className="truncate font-semibold">{data.name}</Dialog.Title>
            <Dialog.Description className="hint">{data.status || t("本次会话工具和授权", "Tools and permissions for this session")}</Dialog.Description>
          </div>
        </header>
        <div className="min-h-0 flex-1 space-y-4 overflow-y-auto p-4">
          <CommandErrors>
            {failure?.message && <p role="alert" className="text-destructive">{failure.message}</p>}
            {data.recordingRequested && <Card title={t("录制申请", "Recording request")} hint={data.recordingAudio ? t("画面和远端声音", "Video and remote audio") : t("仅画面", "Video only")}>
              <Button disabled={pending} onClick={async () => {
                if (await confirm(t("同意本次录制？", "Approve this recording?"), data.name)) await tool("approveRecording")
              }}>{t("同意录制", "Allow")}</Button>
              <Button variant="outline" disabled={pending} onClick={() => void tool("denyRecording")}>{t("拒绝", "Deny")}</Button>
            </Card>}
            {data.recordingActive && <Button variant="destructive" disabled={pending} onClick={() => void tool("stopRecording")}>{t("停止对方录制", "Stop recording")}</Button>}
            {!!data.grants.length && <Card title={t("本次会话授权", "Session permissions")}>
              {data.grants.map(({ grant, enabled }) => <Toggle key={grant} label={labels[grant]} checked={enabled} onChange={async value => {
                if (value && ["screenshot", "recording"].includes(grant) && state.platform === "windows" &&
                  !await confirm(labels[grant], data.name)) return
                await run({ kind: "changeGrant", data: { key: data.key, grant, enabled: value } })
              }} />)}
            </Card>}
            {data.grants.some(g => g.grant === "chat" && g.enabled) && <Chat data={data} />}
            {data.drawing && <Drawing data={data} board={data.drawing} />}
            {data.talk && <Card title={t("语音对讲", "Push to talk")} hint={data.talk.status ?? undefined}>
              {data.grants.some(g => g.grant === "speak" && g.enabled) && <>
                <Select field="microphone" label={t("麦克风", "Microphone")} value={data.talk.selected ?? ""} onChange={id => void tool("microphone", { id: id || null })}>
                  <option value="">{t("系统默认", "System default")}</option>
                  {data.talk.devices.map(device => <option value={device.id} key={device.id}>{device.name}</option>)}
                </Select>
                <HoldToTalk token={state.document!.scope} label={data.talk.active ? t("按住说话", "Hold to talk") : t("等待通话权限", "Waiting for permission")} disabled={!data.talk.active} />
              </>}
            </Card>}
            {state.platform === "windows" && data.grants.some(g => g.grant === "speak" && g.enabled) && <p className="hint">{t("按住 F8 说话，松开停止。", "Hold F8 to speak. Release to stop.")}</p>}
            {(data.canMatch || data.canRestore) && <Button disabled={pending} variant="outline" onClick={() => void tool(data.canRestore ? "restoreDisplay" : "matchDisplay")}>
              {data.canRestore ? t("恢复原显示模式", "Restore display") : t("匹配本机显示模式", "Match display")}
            </Button>}
            {data.canNote && <Card title={t("会后留言", "Session note")} hint={t("授权和留言最多保留 7 天，可在账号页撤销。", "Revoke in Account. Notes and consent expire in seven days.")}>
              <Button variant="outline" disabled={pending} onClick={() => void tool("allowNote")}>{t("允许接收一条留言", "Allow one note")}</Button>
            </Card>}
            <Peripherals data={data} />
          </CommandErrors>
        </div>
      </Dialog.Content>
    </Dialog.Portal>
  </Dialog.Root>
}
