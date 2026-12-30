import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { HostState, HostSession } from "@/lib/rpc"
import type { Update } from "@/lib/events"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function mount(active: boolean, changes: Partial<HostState> = {}, capture = true) {
  const host: HostState = {
    status: "fixture", settings: { port: 5908, control: true }, displays: [], locked: active, changingDisplay: false, canStop: active,
    passwordNeeded: false, lockArmed: false, badge: { key: "one", nid: "123 456 789", canReveal: true, reason: "", lockedUntil: 0, busy: false },
    pairing: { available: true, endpoints: [{ address: "192.0.2.1", label: "192.0.2.1:5908" }], canRestore: true },
    visitors: [], trusted: [], canPresent: false, presenting: false, audience: 0, maximum: 0, ...changes,
  }
  const initial: Snapshot = {
    revision: 1, platform: changes.desktopShare ? "linux" : "mac", version: "test", build: 1, computer: "fixture", language: "zh-Hans", signedIn: true,
    preferences: [], busy: false, pages: ["access", "permissions", "identity", "quality", "sharing"], sessions: [],
    sharing: { active, capture, control: true, working: false, addresses: [] }, devices: [],
    document: { scope: "host", content: { kind: "sharing", data: host } },
  }
  let publish!: (event: Update) => void
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {}, subscribe: async cb => { publish = cb; return () => {} } }} />)
  await screen.findByText(changes.desktopShare ? "临时配对码" : "123 456 789")
  return { user, call, host, push: (revision: number, data: HostState) => act(() => publish({
    revision, changes: [{ document: { value: { scope: "host", content: { kind: "sharing", data } } } }],
  })) }
}

it("uses host-confirmed state for the switch, preserves port 5908, and confirms a stop", async () => {
  const { user, call } = await mount(false)
  const button = screen.getByRole("switch", { name: "开启共享" })
  await user.click(button)
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
    kind: "configureHost", data: { start: true, settings: { control: true, port: 5908 } },
  } })
  expect(button.getAttribute("aria-checked")).toBe("false")
  cleanup()
  const second = await mount(true)
  await second.user.click(screen.getByRole("switch", { name: "停止共享" }))
  await second.user.click(await screen.findByRole("button", { name: "取消" }))
  expect(second.call).toHaveBeenCalledTimes(1)
  await second.user.click(screen.getByRole("switch", { name: "停止共享" }))
  await second.user.click(await screen.findByRole("button", { name: "确认" }))
  expect(second.call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: { kind: "endHost" } })
})

it("takes the missing permission directly to System Settings without granting it", async () => {
  const { user, call } = await mount(false, {}, false)
  expect(screen.getByRole<HTMLButtonElement>("switch", { name: "开启共享" }).disabled).toBe(true)
  await user.click(screen.getByText("打开系统设置"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: { kind: "checkPermission", data: { action: "screenRecording" } } })
  expect(screen.getByRole("alert").textContent).toContain("屏幕录制未生效")
})

it("uses the intended address, requires QR confirmation and removes the image on revocation", async () => {
  const { user, call, host, push } = await mount(true)
  await user.click(screen.getByText("二维码"))
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(await screen.findByRole("button", { name: "确认" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: { kind: "setPairing",
    data: { step: "showQr", address: "192.0.2.1", port: 5908, secret: undefined } } })
  push(2, { ...host, pairing: { ...host.pairing, qr: "01".repeat(220) + "1", qrAddress: "192.0.2.1" } })
  expect(await screen.findByRole("img", { name: "连接二维码" })).toBeTruthy()
  fireEvent.blur(window)
  expect(screen.queryByRole("img", { name: "连接二维码" })).toBeNull()
  fireEvent.focus(window)
  expect(screen.queryByRole("img", { name: "连接二维码" })).toBeNull()
  push(3, host)
  await waitFor(() => expect(screen.queryByRole("img", { name: "连接二维码" })).toBeNull())
})

it("binds control handoff to the selected viewer and previous input owner", async () => {
  const viewer = { id: "a", name: "first", status: "view", canChange: true, controls: false, tools: true, note: false, display: false }
  const { user, call } = await mount(true, { visitors: [viewer, { ...viewer, id: "b", name: "second", controls: true }] })
  await user.click(screen.getByText("允许控制"))
  await user.click(await screen.findByRole("button", { name: "确认" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
    kind: "changeViewer", data: { id: "a", step: "grant", expectedOwner: "b" },
  } })
})

it("receives chat without remounting a draft, withholds drawing until a live frame, and backs out one layer", async () => {
  const tools: HostSession = {
    key: "visit", name: "Test device", ended: false, grants: [{ grant: "chat", enabled: true }], messages: [], chatReady: true,
    canMatch: false, canRestore: false, canNote: false, recordingRequested: false, recordingActive: false,
    drawing: { width: 480, height: 270, pointing: false, pointersAvailable: false, label: "", local: [], remote: [], pointers: [] },
  }
  const { user, call, host, push } = await mount(true, { tools })
  const dialog = within(screen.getByRole("dialog"))
  expect(dialog.queryByLabelText("会话标注图层")).toBeNull()
  const input = dialog.getByLabelText<HTMLTextAreaElement>("发送内容")
  await user.type(input, "draft")
  push(2, { ...host, tools: { ...tools, messages: [{ text: "incoming", incoming: true }] } })
  expect(dialog.getByText("incoming")).toBeTruthy()
  expect(input.value).toBe("draft")
  fireEvent.keyDown(input, { key: "Enter" })
  await waitFor(() => expect(input.value).toBe(""))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
    kind: "hostSession", data: { key: "visit", step: "sendChat", text: "draft" },
  } })
  await user.keyboard("{Escape}")
  await waitFor(() => expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
    kind: "hostSession", data: { key: "visit", step: "back" },
  } }))
})

it.each([
  [null,"Allow viewing only","view"],
  [{mapping:true,folder:"/fixture"},"Files only in /fixture","files"],
  [{mapping:true},"Request port mapping only","mapping"],
  [{target:"127.0.0.1:5908"},"Allow this target","allowTarget"],
] as const)("scopes each Linux visitor approval to the prompt and exact permission %j", async (extra,label,choice) => {
  const state: Snapshot = {
    platform: "linux", language: "en", version: "test", build: 1, signedIn: false, computer: "test", devices: [], sessions: [],
    preferences: [], pages: ["devices", "sharing"], busy: false,
    sharing: { active: true, working: false, addresses: [], prompt: { id: "one", peer: "Test", microphone: false, allowInput: false, ...extra } },
    document: { scope: "devices", content: { kind: "launcher", data: {
      viewOnly: false, applications: false, appOnly: false, directTools: false, routes: [], handoff: [], lan: { items: [], adapters: [], busy: false },
    } } },
  }
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? state : undefined)
  render(<App host={{ call, presented: async () => {} }} />)
  const user = userEvent.setup({ writeToClipboard: false })
  await user.click(await screen.findByText(label))
  if (choice==="allowTarget") {
    expect(screen.getByText(/127\.0\.0\.1:5908/)).toBeTruthy()
    expect(screen.queryByText("Allow viewing only")).toBeNull()
  }
  expect(screen.queryByText("Allow control once")).toBeNull()
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "devices", operation: { kind: "answerVisitor", data: { id: "one", choice } } })
})

it("removes ephemeral Linux codes on blur and preserves the separate microphone setting", async () => {
  const { user, call } = await mount(false, { desktopShare: { wayland: true, code: "SYNTHETIC" },
    settings: { port: 5908, control: false, bind: "127.0.0.1", sessionMic: true } })
  expect(screen.getByText("123 456 789")).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "刷新临时码" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
    kind: "identityCode", data: { key: "one", step: "rotate" },
  } })
  expect(screen.getByText("SYNTHETIC")).toBeTruthy()
  fireEvent.blur(window)
  expect(screen.queryByText("SYNTHETIC")).toBeNull()
  await user.click(screen.getByLabelText("共享选项"))
  expect(screen.getByLabelText<HTMLInputElement>("监听地址").value).toBe("127.0.0.1")
  await user.click(screen.getByLabelText("开启共享"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: { kind: "configureHost",
    data: { settings: { port: 5908, control: false, bind: "127.0.0.1", sessionMic: true }, start: true } } })
})

it("shows bounded Windows previews under the pen and redacts them on blur", async () => {
  const context = vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(null)
  try {
    const tools: HostSession = {
      key: "active", name: "Test device", ended: false, grants: [{ grant: "annotation", enabled: true }], messages: [], chatReady: false,
      canMatch: false, canRestore: false, canNote: false, recordingRequested: false, recordingActive: false,
      drawing: { token: "ink", width: 480, height: 270, pointing: false, pointersAvailable: false, label: "", local: [], remote: [], pointers: [], thumbnail: "https://example.org" },
    }
    const { host, push, user, call } = await mount(true, { tools })
    expect(screen.queryByLabelText("会话标注图层")).toBeNull()
    const frame = (thumbnail: string) => ({ ...host, tools: { ...tools, drawing: { ...tools.drawing!, thumbnail } } })
    push(2, frame("iVBORw0KGgo" + "A".repeat(174765)))
    expect(screen.queryByLabelText("会话标注图层")).toBeNull()
    push(3, frame("iVBORw0KGgo="))
    const board = await screen.findByLabelText("会话标注图层")
    expect(board.parentElement?.querySelector("img")?.getAttribute("src")).toBe("data:image/png;base64,iVBORw0KGgo=")
    await user.click(screen.getByText("清除我的标注"))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "host", operation: {
      kind: "hostSession", data: { key: "active", step: "clearDrawing", id: "ink" },
    } })
    fireEvent.blur(window)
    fireEvent.focus(window)
    expect(screen.queryByLabelText("会话标注图层")).toBeNull()
  } finally { context.mockRestore() }
})
