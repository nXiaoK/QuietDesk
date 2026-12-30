import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { RelayHub, TrafficState } from "@/lib/rpc"
import type { Update } from "@/lib/events"
import { filterPlaza, thresholdBytes, trafficSize } from "@/lib/traffic"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

const hub: RelayHub = {
  updated: 5000, available: "9007199254740993", held: "1048576", earned: "31457280", spent: "0",
  platformDaily: "10737418240", platformRemaining: "8589934592", platformReported: true, enabled: true, consume: false,
  canConsume: true, canRegister: true, canShare: true, consumptionRevision: 9,
  preferences: { revision: 8, region: "", threshold: "524288000", ownOnly: false },
  mine: [{ id: "ra", name: "Home", region: "Osaka", carrier: "", registered: true, canProbe: true, checking: false,
    checked: 20, udp: false, kbps: "0", monthly: "0", committed: "0", concurrent: 0, startMinute: 0, endMinute: 0,
    shared: false, verified: false, state: "private", revision: 3 }],
  plaza: [
    { id: "rb", nickname: "Relay RB", region: "Paris", carrier: "", udp: false, favorite: false },
    { id: "rc", nickname: "Relay RC", region: "Tokyo", carrier: "Fiber", udp: true, favorite: false, rttUs: 45000, load: 380, uptime7: 960, uptime30: 940 },
  ], leaders: [{ alias: "ab01345678", bytes: "1073741824" }],
}

async function mount(changes: Partial<TrafficState> = {}, language = "zh-Hans") {
  const data: TrafficState = { connected: true, loading: false, proxy: false, deploying: false, hub, options: [
    { id: "rf", name: "Platform RF", catalog: "platform", platform: true, enabled: true, state: "ready", peers: [] },
  ], ...changes }
  const initial: Snapshot = {
    revision: 1, platform: "windows", version: "test", build: 1, computer: "fixture", language, signedIn: true,
    preferences: [], busy: false, pages: ["lines", "account", "benchmark"], sessions: [],
    sharing: { active: false, working: false, addresses: [] }, devices: [],
    document: { scope: "scope", content: { kind: "lines", data } },
  }
  let publish!: (event: Update) => void
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  const presented = vi.fn(async () => {})
  render(<App host={{ call, presented, subscribe: async cb => { publish = cb; return () => {} } }} />)
  await waitFor(() => expect(presented).toHaveBeenCalledOnce())
  return { user, call, push: (revision: number, next: Partial<TrafficState>) => act(() => publish({
    revision, changes: [{ document: { value: { scope: "scope", content: { kind: "lines", data: { ...data, ...next } } } } }],
  })) }
}

it("keeps large byte strings intact and never treats an absent performance sample as a good result", () => {
  expect(trafficSize(hub.available)).toBe("8,388,608 GB")
  expect(trafficSize("1")).toBe("<0.01 MB")
  expect(trafficSize("0")).toBe("0 MB")
  expect(thresholdBytes("0.5", "GB")).toBe("536870912")
  expect(thresholdBytes("1024", "GB")).toBe("1099511627776")
  for (const value of ["", "-1", "1.2.3", "1e9", "0", "1024.1"]) expect(thresholdBytes(value, "GB")).toBeUndefined()
  for (const [latency, load, uptime] of [[50, 0, 0], [0, 50, 0], [0, 0, 95]] as const)
    expect(filterPlaza(hub.plaza, "", latency, load, uptime, "favorite").map(n => n.id)).toEqual(["rc"])
})

it("persists region filters across live balance events and favorites with preference revision only", async () => {
  const { user, call, push } = await mount()
  expect(screen.getByText("8,388,608 GB")).toBeTruthy()
  const region = screen.getByLabelText("地区筛选")
  await user.selectOptions(region, "Tokyo")
  expect(screen.queryByText("Relay RB")).toBeNull()
  push(2, { hub: { ...hub, available: "536870912" } })
  expect(screen.getByText("512 MB")).toBeTruthy()
  expect(screen.getByLabelText("地区筛选")).toBe(region)
  expect(screen.queryByText("Relay RB")).toBeNull()
  await user.click(screen.getByRole("button", { name: "收藏 Relay RC" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "favoriteRelay", data: { id: "rc", enabled: true, revision: 8 } } })
  await user.selectOptions(screen.getByLabelText("优先地区"), "Tokyo")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "preferRegion", data: { region: "Tokyo", revision: 8 } } })
})

it("requires separate spending and share confirmations and does not show unconfirmed state", async () => {
  const { user, call } = await mount()
  const consent = screen.getByRole("switch", { name: "允许互助消费" })
  await user.click(consent)
  await user.click(within(screen.getByRole("dialog")).getByText("确认"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "changeConsume", data: { enabled: true, consent: true, revision: 9 } } })
  expect(consent.getAttribute("aria-checked")).toBe("false")
  await user.click(screen.getByRole("switch", { name: "公开互助" }))
  expect(screen.getByRole("dialog").textContent).toContain("20 Mbps")
  await user.click(within(screen.getByRole("dialog")).getByText("确认"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "publishRelay", data: { id: "ra", enabled: true, consent: true, revision: 3 } } })
  await user.click(screen.getByRole("switch", { name: "Platform RF" }))
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenCalledTimes(3)
})

it("rejects invalid limits and submits human units as exact bytes", async () => {
  const { user, call } = await mount({}, "en")
  const edit = screen.getByLabelText("Second confirmation")
  expect((edit as HTMLInputElement).value).toBe("500")
  await user.clear(edit)
  const save = screen.getByRole("button", { name: "Save limits" })
  expect(save.hasAttribute("disabled")).toBe(true)
  await user.type(edit, "0.5")
  await user.selectOptions(screen.getByLabelText("Unit"), "GB")
  await user.click(save)
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "changeGuard", data: { threshold: "536870912", ownOnly: false, revision: 8 } } })
})

it("validates deployment fields, copies only by host key, and clears the preview on blur", async () => {
  const { user, call, push } = await mount({ deploying: true })
  const generate = screen.getByRole("button", { name: "生成部署命令" })
  await user.click(generate)
  expect(screen.getByText("请输入 1 至 40 字的名称。")).toBeTruthy()
  expect(call).toHaveBeenCalledTimes(1)
  await user.type(screen.getByLabelText("节点名称"), "North")
  await user.type(screen.getByLabelText("连接地址"), "test.example:7443")
  await user.click(generate)
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "deployRelay", data: { name: "North", address: "test.example:7443", region: "", carrier: "" } } })
  push(2, { deployment: { id: "r1", expires: 1234567890, docker: "•• | docker run", binary: "•• | quietdesk-relay", systemd: "•• | quietdesk-relay enroll --install-systemd r1" } })
  await user.selectOptions(screen.getByLabelText("部署方式"), "systemd")
  expect(screen.getByText(/开机自启/)).toBeTruthy()
  await user.click(screen.getByText("复制完整命令"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "copyDeployment", data: { id: "r1", method: "systemd" } } })
  fireEvent.blur(window)
  expect(screen.queryByText("复制完整命令")).toBeNull()
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "hideDeployment" } })
})

it("only offers routing priority on a supporting server and never combines it with spending", async () => {
  const { user, call, push } = await mount()
  expect(screen.queryByRole("switch", { name: "质量优先" })).toBeNull()
  push(2, { hub: { ...hub, qualityFirst: false, priorityRevision: 7 } })
  const quality = await screen.findByRole("switch", { name: "质量优先" })
  await user.click(quality)
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "changePriority", data: { enabled: true, revision: 7 } } })
  expect(quality.getAttribute("aria-checked")).toBe("false")
  expect(screen.getByRole("switch", { name: "允许互助消费" }).getAttribute("aria-checked")).toBe("false")
})

const offer = {
  enabled: true, date: "2026-12-29", timezoneOffsetMinutes: 480, nextAt: 1798560000, signed: false, reasonCode: "",
  streak: 2, longestStreak: 5, totalDays: 9, monthCount: 6, cycleDay: 3, cycleLength: 7,
  minBytes: "52428800", maxBytes: "157286400", platformBytes: "209715200", platformUnlimited: false, group: "lv0",
  groupBps: 1000, webPOWBits: 0,
  milestones: [{ day: 7, exchangeBytes: "1073741824", platformDailyBytes: "0", boostGroup: "lv1", boostHours: 24 }],
}

it.each([Date.parse("2026-12-29T16:00:00Z"), Date.parse("2026-12-29T00:00:00Z")])(
  "refreshes the scoped hub once across day boundary %s despite other workspace updates",
  async boundary => {
    const { call, push } = await mount()
    vi.useFakeTimers()
    try {
      vi.setSystemTime(boundary - 5000)
      const summary = { ...offer, nextAt: Date.parse("2026-12-29T16:00:00Z") / 1000 }
      call.mockClear()
      push(2, { hub: { ...hub, checkIn: summary } })
      await act(async () => { await vi.advanceTimersByTimeAsync(4999) })
      expect(call).not.toHaveBeenCalled()
      await act(async () => { await vi.advanceTimersByTimeAsync(100) })
      push(3, { hub: { ...hub, checkIn: summary } })
      await act(async () => { await vi.advanceTimersByTimeAsync(1001) })
      expect(call).toHaveBeenCalledExactlyOnceWith({ kind: "command", scope: "scope", operation: { kind: "readHub" } })
    } finally {
      vi.useRealTimers()
    }
  },
)

it("binds check-in and calendar commands to the current workspace, and waits for the actual receipt", async () => {
  const { user, call, push } = await mount()
  expect(screen.queryByText("每日签到")).toBeNull()
  push(2, {hub: {...hub, enabled:false, checkIn:offer}})
  expect(screen.getByText(/互助 50 MB – 150 MB/)).toBeTruthy()
  await user.click(screen.getByRole("button", {name:"日历与明细"}))
  expect(call).toHaveBeenLastCalledWith({kind:"command",scope:"scope",operation:{kind:"webTarget",data:{section:"checkin"}}})
  await user.click(screen.getByRole("button",{name:"今日签到"}))
  expect(call).toHaveBeenLastCalledWith({kind:"command",scope:"scope",operation:{kind:"checkIn"}})
  expect(screen.queryByText("今日已签到")).toBeNull()
  push(3, {loading:true,hub:{...hub,checkIn:offer}})
  expect(screen.getByRole("button",{name:"今日签到"}).hasAttribute("disabled")).toBe(true)
  push(4,{group:"lv0",hub:{...hub,available:"104857600",platformDaily:"1258291200",platformRemaining:"1258291200",
    checkIn:{...offer,signed:true,group:"lv1",streak:3,totalDays:10,monthCount:7,receipt:{
      date:offer.date,timezoneOffsetMinutes:480,at:1798545600,version:2,source:"device",streak:3,monthCount:7,cycleDay:3,
      group:"lv0",groupBps:1000,linearBps:0,drawBytes:"104857600",baseExchange:"104857600",basePlatform:offer.platformBytes,
      exchangeBytes:"104857600",platformBytes:offer.platformBytes,platformUnlimited:false,boostGroup:"lv1",boostUntil:1798632000,
      boostOutcome:"applied",transferID:"checkin:7:20816"
    }}}})
  expect(screen.getByRole("button",{name:"今日已签到"}).hasAttribute("disabled")).toBe(true)
  expect(screen.getByText("100 MB")).toBeTruthy()
  expect(screen.getByText(/互助 \+100 MB · 平台 \+200 MB/)).toBeTruthy()
  expect(screen.getByText(/checkin:7:20816/)).toBeTruthy()
  expect(screen.getByText(/等级 lv1/)).toBeTruthy()
  expect(screen.getByText(/1.17 GB \/ 1.17 GB/)).toBeTruthy()
})

it("shows eligibility and budget failures without granting a claim locally", async () => {
  const {push}=await mount({hub:{...hub,checkIn:{...offer,reasonCode:"email_required"}}},"en")
  expect(screen.getByText("Verify your email first")).toBeTruthy()
  expect(screen.getByRole("button",{name:"Check in today"}).hasAttribute("disabled")).toBe(true)
  push(2,{hub:{...hub,checkIn:{...offer,reasonCode:"budget_exhausted",limits:["budget_exhausted"]}}})
  expect(screen.getAllByText(/Insufficient reward budget/).length).toBeGreaterThan(0)
  push(3,{hub:{...hub,checkIn:null}})
  expect(screen.queryByText("Daily check-in")).toBeNull()
})
