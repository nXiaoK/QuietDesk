import { afterEach, expect, it, vi } from "vitest"
import { cleanup, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { Content } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function mount(content: Content, platform: Snapshot["platform"] = "mac") {
  const initial: Snapshot = {
    platform, version: "test", build: 1, computer: "fixture", language: "zh-Hans", signedIn: true,
    preferences: [], busy: false, pages: ["access", "permissions", "quality"], sessions: [], sharing: { active: true, working: false, addresses: [] }, devices: [],
    document: { scope: "scope", content },
  }
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {} }} />)
  await screen.findByLabelText("返回")
  return { user, call }
}

it("checks PIN and expiry before confirmation, clears both secrets and omits disabled boot entry", async () => {
  const { user, call } = await mount({ kind: "access", data: {
    key: "owner", configured: false, expired: false, canExpire: true, blocked: false, note: "isolated fixture",
    boot: { enabled: false, canEnable: false, canDisable: false, note: "unsupported fixture" },
  } })
  expect(screen.queryByText("启用开机无人值守")).toBeNull()
  const first = screen.getByLabelText<HTMLInputElement>("六位安全密码")
  const second = screen.getByLabelText<HTMLInputElement>("确认安全密码")
  const button = screen.getByRole<HTMLButtonElement>("button", { name: "保存授权" })
  await user.type(first, "012345")
  await user.type(second, "654321")
  expect(button.disabled).toBe(true)
  await user.clear(second)
  await user.type(second, "012345")
  const expiry = screen.getByLabelText<HTMLInputElement>("本地到期时间")
  expect(expiry.type).toBe("datetime-local")
  await user.type(expiry, "2021-01-02T12:23")
  expect(button.disabled).toBe(true)
  await user.clear(expiry)
  await user.click(button)
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(await screen.findByRole("button", { name: "确认" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "changeAccess", data: {
    key: "owner", step: "save", pin: "012345", confirm: "012345", expiresAt: undefined,
  } } })
  expect(first.value + second.value).toBe("")
})

it("does not report Caps Lock running when permission is effective but the listener is down", async () => {
  const { user, call } = await mount({ kind: "permissions", data: { capture: true, accessibility: true, monitoring: true,
    allowsControl: true, capsEnabled: true, capsRunning: false, active: false } })
  expect(screen.getByText(/Caps Lock 监听尚未就绪/)).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "重新检测并重试监听" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: { kind: "checkPermission", data: { action: "recheck" } } })
})

it("keeps login management locked while allowing quality edits independently", async () => {
  const { user, call } = await mount({ kind: "quality", data: {
    quality: { preset: "custom", edge: 1280, fps: 30, bitrate: 8 }, presets: [{ id: "custom", name: "Custom" }],
    edges: [1280, 1920], frameRates: [30, 60], bitrates: [8, 12], editable: false, needsApproval: true,
    background: { login: false, preventSleep: false, autoShare: false, bonjour: true, minimize: true },
  } })
  expect(screen.getByRole<HTMLButtonElement>("switch", { name: "登录启动" }).disabled).toBe(true)
  await user.selectOptions(screen.getByLabelText("帧率上限"), "60")
  await user.click(screen.getByText("保存画质"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: {
    kind: "setQuality", data: { preset: "custom", edge: 1280, fps: 60, bitrate: 8 },
  } })
})

it("requires explicit consent to enable automatic Linux sharing and sends no login change on cancel", async () => {
  const background = { login: false, autoShare: false, minimize: false, preventSleep: false, bonjour: false }
  const { user, call } = await mount({ kind: "quality", data: {
    quality: { preset: "standard" }, presets: [{ id: "standard", name: "Default" }],
    edges: [1280], frameRates: [15], bitrates: [3], editable: true, needsApproval: false, background,
  } }, "linux")
  await user.click(await screen.findByLabelText("启动后自动开启本机共享"))
  await user.click(screen.getByLabelText("允许 Bonjour 局域网发现"))
  await user.click(screen.getByText("保存后台设置"))
  await user.click(await screen.findByText("取消"))
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(screen.getByText("保存后台设置"))
  await user.click(await screen.findByText("确认"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope", operation: {
    kind: "setBackground", data: { ...background, autoShare: true, bonjour: true },
  } })
})
