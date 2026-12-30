import { useEffect, useEffectEvent } from "react"
import { CalendarCheck, Check, ExternalLink } from "lucide-react"
import { useDesktop } from "@/lib/controller"
import type { CheckInSummary, CheckInBonus, CheckInReceipt } from "@/lib/rpc"
import type { Translate } from "@/lib/use-workspace"
import { trafficSize } from "@/lib/traffic"
import { cn } from "@/lib/utils"
import { Button } from "./ui/button"

function reward(extra: CheckInBonus, t: Translate) {
  return [
    extra.exchangeBytes !== "0" && t("互助", "Mutual") + " +" + trafficSize(extra.exchangeBytes),
    extra.platformDailyBytes !== "0" && t("平台", "Platform") + " +" + trafficSize(extra.platformDailyBytes),
    extra.boostGroup && extra.boostGroup + " " + extra.boostHours + " h",
  ].filter(Boolean).join(" · ")
}

function message(code: string, t: Translate) {
  switch (code) {
    case "email_required": return t("请先验证邮箱", "Verify your email first")
    case "device_required": return t("请先绑定一台有效设备", "Link an active device first")
    case "recent_online": return t("近期没有在线设备", "Recent device activity required")
    case "account_age": return t("注册时长尚未达到要求", "Account is too new to check in")
    case "group_restricted": return t("当前分组未开放签到", "Check-in is unavailable for your tier")
    case "frozen": return t("钱包已冻结", "Wallet frozen")
    case "debt": return t("有待处理的追偿", "Pending recovery")
    case "wallet_cap": return t("已达余额上限", "Balance cap reached")
    case "daily_global_cap": return t("已达全站日上限", "Site daily cap reached")
    case "monthly_cap": return t("已达账号月上限", "Monthly cap reached")
    case "exchange_disabled": return t("互助交易所未开启", "Traffic exchange is off")
    case "budget_exhausted": return t("签到预算不足", "Insufficient reward budget")
    case "kept_higher": return t("保留已有更高等级", "Higher tier kept")
    case "kept_longer": return t("保留已有更长有效期", "Longer expiry kept")
    default: return t("请在网页查看详情", "See the web console for details")
  }
}

function receipt(r: CheckInReceipt, t: Translate) {
  const credits = [
    r.exchangeBytes !== "0" && t("互助", "Mutual") + " +" + trafficSize(r.exchangeBytes),
    r.platformBytes !== "0" && t("平台", "Platform") + " +" + trafficSize(r.platformBytes),
    r.boostUntil > 0 && r.boostGroup + t(" 至 ", " until ") + new Date(r.boostUntil * 1000).toLocaleString(),
  ].filter(Boolean)
  return credits.length ? credits.join(" · ") : t("本次仅记录签到天数", "Check-in recorded without extra credit")
}

function offer(s: CheckInSummary, t: Translate) {
  if (s.reasonCode) return message(s.reasonCode, t)
  const range = trafficSize(s.minBytes) + (s.minBytes === s.maxBytes ? "" : " – " + trafficSize(s.maxBytes))
  const values = [
    s.maxBytes !== "0" && t("互助 ", "Mutual ") + range,
    s.platformBytes !== "0" && t("平台 +", "Platform +") + trafficSize(s.platformBytes),
  ].filter(Boolean)
  return values.length ? t("今日预计 · ", "Estimated today · ") + values.join(" · ") : t("今日可签到", "Ready to check in")
}

function reset(s: CheckInSummary) {
  const offset = s.timezoneOffsetMinutes
  const zone = "UTC" + (offset < 0 ? "−" : "+") + Math.floor(Math.abs(offset) / 60) + (offset % 60 ? ":30" : "")
  return new Date((s.nextAt + offset * 60) * 1000).toISOString().slice(5, 16).replace("T", " ") + " (" + zone + ")"
}

export function CheckInStrip({ summary: s, locked }: { summary: CheckInSummary; locked: boolean }) {
  const { t, run } = useDesktop()
  const r = s.receipt
  const days = Math.min(s.cycleLength || 7, 7)
  const first = Math.max(1, Math.min(s.cycleDay - 3, s.cycleLength ? s.cycleLength - days + 1 : s.cycleDay))
  const next = s.milestones?.find(m => m.day > s.cycleDay)
  const progress = t("连签 ", "Streak ") + s.streak + t(" 天 · 本月 ", " days · This month ") + s.monthCount + t(" 天", " days")
  const notes = [
    r?.transferID,
    (r?.platformUnlimited ?? s.platformUnlimited) && t("平台不限额", "Unlimited platform quota"),
    (r?.platformBytes ?? s.platformBytes) !== "0" && t("平台配额按 UTC 日结算", "Platform quota resets at midnight UTC"),
    r?.boostGroup && !r.boostUntil && message(r.boostOutcome, t),
    ...(r?.limits ?? s.limits ?? []).map(code => message(code, t)),
  ].filter(Boolean)
  // Use the current login scope without postponing the deadline on every host update.
  const refresh = useEffectEvent(() => { void run({ kind: "readHub" }) })
  useEffect(() => {
    if (locked) return
    const now = Date.now()
    const site = s.nextAt * 1000
    const utc = (Math.floor(now / 86400000) + 1) * 86400000
    // Back off only when the local clock is already ahead of the server's next reset.
    const siteTimer = window.setTimeout(refresh, site > now ? site - now + 1000 : 60000)
    const utcTimer = utc < site ? window.setTimeout(refresh, utc - now + 1000) : undefined
    return () => {
      window.clearTimeout(siteTimer)
      window.clearTimeout(utcTimer)
    }
  }, [s.nextAt, locked])
  return <section className="panel space-y-3 p-5 tabular-nums" aria-label={t("每日签到", "Daily check-in")}>
    <div className="flex flex-wrap items-center justify-between gap-2">
      <div className="flex flex-wrap items-center gap-2">
        <CalendarCheck size={17} className="text-primary" />
        <h2 className="text-[15px] font-semibold">{t("每日签到", "Daily check-in")}</h2>
        <span className="rounded-md bg-selected px-2 py-1 text-xs text-selection-ink">{progress}</span>
      </div>
      <Button size="sm" variant="ghost" disabled={locked} onClick={() => void run({kind: "webTarget", data: {section: "checkin"}})}>
        {t("日历与明细", "Calendar and details")}<ExternalLink />
      </Button>
    </div>
    {!r && <ol className="flex flex-wrap gap-1.5" aria-label={t("连签进度", "Streak progress")}>
      {Array.from({length: days}, (_, i) => {
        const day = first + i
        const milestone = s.milestones?.find(m => m.day === day)
        const done = day < s.cycleDay
        return <li key={day} aria-current={day === s.cycleDay ? "step" : undefined}
          className={cn("flex min-w-20 flex-1 flex-col items-center justify-center gap-1 rounded-lg border px-1 py-2 text-center text-xs wrap-anywhere",
            done ? "bg-selected text-selection-ink" : milestone ? "bg-accent" : "bg-surface text-muted-foreground",
            day === s.cycleDay && "border-primary text-primary")}>
          <strong>{day === s.cycleDay ? t("今日", "Today") + " · " : ""}D{day}</strong>
          {done ? <Check size={14} aria-label={t("已签到", "Checked in")} /> :
            <span className="text-balance">{milestone ? reward(milestone, t) : t("基础", "Base")}</span>}
        </li>
      })}
    </ol>}
    <div className="flex flex-wrap items-center justify-between gap-3">
      <div className="min-w-0 flex-1 basis-64 space-y-1 wrap-anywhere" aria-live="polite">
        <p className="text-sm font-medium">{r ? receipt(r, t) : offer(s, t)}</p>
        {!!notes.length && <p className="hint">{notes.join(" · ")}</p>}
        {s.nextMonthly && <p className="hint">{t("月累计 ", "Monthly ") + s.nextMonthly.day + t(" 天 · ", " days · ") + reward(s.nextMonthly,t)}</p>}
        {r && next && <p className="hint">{t("下个连签奖励", "Next streak reward")} · D{next.day} · {reward(next,t)}</p>}
        <p className="hint">{t("下次刷新", "Next reset")} · {reset(s)}</p>
      </div>
      <Button className="ml-auto" variant={s.signed ? "secondary" : "default"} disabled={locked || s.signed || !!s.reasonCode}
        aria-busy={locked} onClick={() => void run({ kind: "checkIn" })}>
        {s.signed ? <><Check />{t("今日已签到", "Checked in today")}</> : t("今日签到", "Check in today")}
      </Button>
    </div>
  </section>
}
