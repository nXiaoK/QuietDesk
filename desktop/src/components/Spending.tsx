import { useDesktop } from "@/lib/controller"
import type { SpendingPrompt } from "@/lib/rpc"
import { trafficSize } from "@/lib/traffic"
import { Button } from "./ui/button"
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "./ui/dialog"

// Each approval is issued by the route owner. Only an ID and a decision
// return to the host. The renderer cannot set or replay the charge amount.
export function Spending({ quote }: { quote: SpendingPrompt }) {
  const { run, pending, t } = useDesktop()
  const answer = (accept: boolean) => {
    if (!pending) void run({ kind: "answerSpending", data: { id: quote.id, accept } })
  }
  const route = quote.platform ? t("平台日配额", "Platform quota") : t("互助流量 · 1∶1", "Community traffic · 1:1")
  const amount = quote.estimate == null ? t("端口映射总量未知，按实际用量结算。", "Port forwarding has no fixed total. Actual usage is charged.") :
    quote.estimate === "0" ? t("当前仅浏览目录，传输文件前将单独确认。", "Browse directories only. File transfers require a separate confirmation.") :
    t("预计传输 ", "Estimated transfer ") + trafficSize(quote.estimate)
  return <Dialog open onOpenChange={open => { if (!open) answer(false) }}>
    <DialogContent aria-busy={pending}>
      <DialogHeader>
        <DialogTitle>{quote.second ? t("再次确认用量", "Confirm usage again") : t("确认使用中继流量", "Use metered traffic?")}</DialogTitle>
        <DialogDescription>{amount}</DialogDescription>
      </DialogHeader>
      <div className="space-y-2 rounded-lg bg-surface p-4 text-sm tabular-nums">
        <strong>{route}</strong>
        <div className="flex justify-between"><span>{t("互助余额", "Balance")}</span>{trafficSize(quote.available)}</div>
        <div className="flex justify-between"><span>{t("平台剩余", "Platform remaining")}</span>
          {quote.daily === "0" ? t("不限额", "Unlimited") : trafficSize(quote.remaining)}</div>
      </div>
      {quote.second && <p role="alert" className="text-sm font-medium text-destructive">
        {t("本次用量可能超过设定阈值 ", "Usage may exceed your limit of ") + trafficSize(quote.threshold)}
      </p>}
      <DialogFooter>
        <Button variant="outline" disabled={pending} onClick={() => answer(false)}>{t("取消", "Cancel")}</Button>
        <Button disabled={pending} onClick={() => answer(true)}>{quote.second ? t("确认使用", "Confirm usage") : t("继续", "Continue")}</Button>
      </DialogFooter>
    </DialogContent>
  </Dialog>
}
