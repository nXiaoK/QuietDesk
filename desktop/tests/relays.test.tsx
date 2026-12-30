import { afterEach, expect, it, vi } from "vitest"
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { RelaySettings } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

const base: RelaySettings = { localId: "device", enabled: false, canToggle: true, editable: true, locked: false,
  changed: false, canMeasure: false, measuring: false, viewOnly: true, nodes: [], manualDial: false }

async function mount(data: RelaySettings, platform: "mac" | "windows" = "mac", direct = true) {
  const initial: Snapshot = { platform, language: "zh-Hans", version: "test", build: 1, computer: "fixture", signedIn: false,
    preferences: [], busy: false, pages: ["relay", "settings", "lines"], sessions: [],
    sharing: { active: false, working: false, addresses: [] }, devices: [],
  }
  const current: Snapshot = { ...initial, document: { scope: "relay1", content: { kind: "relay", data } } }
  const call = vi.fn(async (action: Action) => {
    if (action.kind === "refresh") return direct ? current : initial
    if (action.kind === "open" && action.page === "relay") return current
    if (action.kind === "dismiss") return initial
    return
  })
  const presented = vi.fn(async () => {})
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented }} />)
  await waitFor(() => expect(presented).toHaveBeenCalledOnce())
  return { user, call }
}

it.each(["mac", "windows"] as const)("keeps the offline relay under advanced settings and returns one level on %s", async platform => {
  const { user, call } = await mount({ ...base, editable: platform === "mac", manualDial: platform === "windows" }, platform, false)
  await user.click(screen.getByRole("button", { name: "设置与账号" }))
  const expand = screen.getByText("高级网络设置")
  expect(expand.closest("details")?.open).toBe(false)
  await user.click(expand)
  await user.click(screen.getByRole("button", { name: "离线手动中继" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "open", page: "relay" })
  expect(screen.getByRole("button", { current: "page" }).textContent).toContain("设置")
  await user.click(screen.getByRole("switch", { name: "启用本机中继登记" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "relayRegistration", data: { enabled: true } } })
  if (platform === "mac") {
    await user.click(screen.getByText("保存中继配置"))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "changeRelay", data: { action: "save" } } })
  }
  await user.click(screen.getByRole("button", { name: "返回" }))
  expect(screen.getByText("高级网络设置")).toBeTruthy()
})

it("uses per-field errors and preserves an unsent relay access code on refresh, clearing it on success", async () => {
  const { user, call } = await mount({ ...base, editor: { adding: true, address: "demo.invalid", name: "Demo", endpoint: "tls://demo.invalid:443", fetching: false } })
  const input = screen.getByLabelText<HTMLInputElement>("服务器接入码")
  expect(input.type).toBe("password")
  await user.type(input, "synthetic")
  await user.click(screen.getByRole("button", { name: "刷新" }))
  expect(screen.getByLabelText("服务器接入码")).toBe(input)
  expect(input.value).toBe("synthetic")
  await user.click(screen.getByText("保存节点"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "storeRelay", data: { access: "synthetic" } } })
  expect(input.value).toBe("")
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "changeRelay", data: { action: "returnToAddress" } } })
})

it("binds confirmation to the current certificate fingerprint and backs out of the candidate first", async () => {
  const { user, call } = await mount({ ...base, editor: { adding: false, address: "demo.invalid", name: "Demo", endpoint: "tls://demo.invalid:443", candidate: "SHA_TEST", fetching: false } })
  expect(screen.getByText("保存节点").hasAttribute("disabled")).toBe(true)
  await user.click(screen.getByRole("button", { name: "信任此证书" }))
  expect(screen.getByRole("dialog").textContent).toContain("SHA_TEST")
  await user.click(within(screen.getByRole("dialog")).getByText("确认"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "changeRelay", data: { action: "acceptCertificate", id: "SHA_TEST" } } })
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "changeRelay", data: { action: "discardCertificate" } } })
})

it("cancels a relay removal without dismissing the editor and blocks leaving a modified list", async () => {
  const { user, call } = await mount({ ...base, changed: true, nodes: [{ id: "n1", name: "Test", address: "test.invalid", connect: false,
    synced: false, attempts: 1, failures: 1, capabilities: [] }] })
  await user.click(screen.getByText("移除"))
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  const cancelled = new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true })
  cancelled.preventDefault()
  fireEvent(window, cancelled)
  expect(call).toHaveBeenCalledTimes(1)
  await user.keyboard("{Escape}")
  expect(screen.getByRole("dialog").textContent).toContain("放弃未保存的修改")
  await user.click(screen.getByText("取消"))
  expect(call).toHaveBeenCalledTimes(1)
})

it("clears both manual credentials after submitting the Windows offline connection", async () => {
  const { user, call } = await mount({ ...base, editable: false, manualDial: true }, "windows")
  const access = screen.getByLabelText<HTMLInputElement>("服务器接入码")
  const code = screen.getByLabelText<HTMLInputElement>("配对码")
  expect(code.type).toEqual("password")
  expect(access.type).toEqual("password")
  await user.type(access, "access")
  await user.type(code, "pair")
  await user.type(screen.getByLabelText("中继服务地址"), "relay.invalid")
  await user.type(screen.getByLabelText("目标设备标识"), "synthetic")
  await user.click(screen.getByRole("button", { name: "连接" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "relay1", operation: { kind: "dialRelay",
    data: { address: "relay.invalid", access: "access", fingerprint: "", code: "pair", device: "synthetic", viewOnly: true } } })
  expect(code.value + access.value).toBe("")
})
