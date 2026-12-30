import { afterEach, describe, expect, it, vi } from "vitest"
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import { QR } from "@/components/PrivateImage"
import { filterDevices, matchesShortcut, type Action, type Host, type Snapshot } from "@/lib/workspace"

afterEach(cleanup)

// jsdom does not lay out the hidden native form field used by Radix Switch.
vi.stubGlobal("ResizeObserver", class {
  observe() {}
  unobserve() {}
  disconnect() {}
})

// Isolated test model. Vite only bundles the src entry graph.
function fixture(): Snapshot {
  return {
    platform: "mac", language: "zh-Hans", version: "test", build: 1, computer: "合成测试",
    preferences: [{ key: "autoReconnect", value: true }], signedIn: false, busy: false,
    devices: [
      { id: "a", name: "Alpha", endpoint: "192.0.2.1", source: "saved", favorite: false, files: true, connectable: true },
      { id: "b", name: "Beta", endpoint: "ID 1", source: "account", favorite: true, online: false, files: false, connectable: false },
    ],
    sessions: [{ id: "id1", title: "Session" }],
    sharing: { active: true, working: false, addresses: [] },
    pages: ["account", "devices", "newConnection", "settings", "sharing"],
  }
}

async function mount(snapshot = fixture(), perform?: Host["call"]) {
  if (!snapshot.document) snapshot.document = { scope: "launcher1", content: { kind: "launcher", data: {
    viewOnly: false, applications: snapshot.platform === "mac", appOnly: false, directTools: true, routes: [], handoff: ["rdp", "vnc", "ssh"],
    lan: { busy: false, items: [], adapters: [] },
  } } }
  const call = vi.fn(async (action: Action) => {
    if (action.kind === "refresh" || !perform) return snapshot
    return perform(action)
  })
  const presented = vi.fn(async () => {})
  render(<App host={{ call, presented }} />)
  await waitFor(() => expect(presented).toHaveBeenCalledOnce())
  return { call, user: userEvent.setup({ writeToClipboard: false }) }
}

describe("workspace", () => {
  it("moves focus through device rows and connects exactly once on Mac Return", async () => {
    const state = fixture()
    state.devices[1]!.connectable = true
    const { user, call } = await mount(state)
    const alpha = screen.getByRole("button", { name: /^Alpha/ })
    const beta = screen.getByRole("button", { name: /^Beta/ })
    alpha.focus()
    await user.keyboard("{ArrowDown}")
    expect(document.activeElement).toBe(beta)
    fireEvent.keyDown(beta, { key: "Enter", isComposing: true })
    fireEvent.keyDown(beta, { key: "Enter", repeat: true })
    await user.keyboard("{Enter}")
    expect(call.mock.calls.filter(([a]) => a.kind === "connect")).toEqual([[{ kind: "connect", id: "b", viewOnly: false }]])
  })

  it("only accepts a local drag between unfiltered saved rows and uses their current IDs", async () => {
    const state = fixture()
    state.devices.push({ ...state.devices[0]!, id: "c", name: "Charlie" })
    const { user, call } = await mount(state)
    const origin = screen.getByRole("button", { name: /^Alpha/ })
    const other = screen.getByRole("button", { name: /^Beta/ })
    const target = screen.getByRole("button", { name: /^Charlie/ })
    let ticket = ""
    const dataTransfer = { setData: (_type: string, id: string) => { ticket = id }, getData: () => ticket }
    fireEvent.drop(target, { dataTransfer })
    fireEvent.dragStart(origin, { dataTransfer })
    fireEvent.drop(other, { dataTransfer })
    fireEvent.drop(target, { dataTransfer: { getData: () => "foreign" } })
    expect(call).toHaveBeenCalledTimes(1)
    fireEvent.dragStart(origin, { dataTransfer })
    fireEvent.dragOver(target, { dataTransfer })
    fireEvent.drop(target, { dataTransfer })
    await waitFor(() => expect(call).toHaveBeenLastCalledWith({ kind: "moveSaved", id: "a", target: "c", after: expect.any(Boolean) }))
    fireEvent.drop(target, { dataTransfer })
    await user.type(screen.getByLabelText("搜索设备"), "a")
    expect(origin.draggable).toBe(false)
    expect(call.mock.calls.filter(([a]) => a.kind === "moveSaved")).toHaveLength(1)
  })

  it("shows measured timeline values, preserves gaps and keeps samples out of submissions", async () => {
    const state = fixture()
    state.document = { scope: "report", content: { kind: "history", data: {
      reports: [], saving: false, clearable: false, bootReports: false, detail: {
        id: "diagnostics", name: "连接诊断报告", context: "synthetic", overview: { duration: 2, bytes: "1234", frames: 112 },
        drops: 0, idle: 0, paths: [], channels: [], segments: [], timeline: [
        { start: 0, end: 1, path: "directUDP", fps: 52, rtt: 9, udp: 5, loss: 0 },
        { start: 1, end: 2, path: "directTCP", fps: 60, rtt: 10 }
        ],
      },
    } } }
    const { call, user } = await mount(state)
    expect(screen.getByText("60.00 fps")).toBeTruthy()
    await user.click(screen.getByText("视频 RTT"))
    expect(screen.getByText("此区间没有采样")).toBeTruthy()
    fireEvent.change(screen.getByLabelText("采样区间"), { target: { value: "0" } })
    expect(screen.getByText("5.00 ms")).toBeTruthy()
    await user.click(screen.getByText("丢包率"))
    expect(screen.getByText("0.00 %")).toBeTruthy()
    await user.click(screen.getByText("全部记录"))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "report", operation: { kind: "diagnostic", data: { step: "list" } } })
  })

  it("binds JSON export to a native preview without including the data in a command", async () => {
    const state = fixture()
    state.document = { scope: "frozen", content: { kind: "history", data: {
      reports: [], saving: false, clearable: false, bootReports: false, preview: '{"synthetic":"unchanged"}',
    } } }
    const { call, user } = await mount(state)
    expect(screen.getByText('{"synthetic":"unchanged"}')).toBeTruthy()
    await user.click(screen.getByRole("button", { name: "导出 JSON…" }))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "frozen", operation: { kind: "diagnostic", data: { step: "exportJson" } } })
    await user.keyboard("{Escape}")
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "frozen", operation: { kind: "diagnostic", data: { step: "list" } } })
  })

  it("releases push-to-talk on key up, window blur or teardown without waiting for a response", async () => {
    const state = fixture()
    state.platform = "windows"
    state.shortcuts = { cycle: "Tab", connect: "Enter", files: "Ctrl+T", talkSession: "session-a" }
    const talk = vi.fn(() => new Promise<void>(() => {}))
    const presented = vi.fn(async () => {})
    const { unmount } = render(<App host={{ call: async () => state, presented, talk }} />)
    await waitFor(() => expect(presented).toHaveBeenCalledOnce())
    fireEvent.keyDown(window, { key: "F8" })
    fireEvent.keyDown(window, { key: "F8", repeat: true })
    fireEvent.keyUp(window, { key: "F8" })
    fireEvent.keyDown(window, { key: "F8" })
    fireEvent.blur(window)
    fireEvent.keyUp(window, { key: "F8" })
    fireEvent.keyDown(window, { key: "F8" })
    unmount()
    expect(talk.mock.calls).toEqual([["session-a"], [null], ["session-a"], [null], ["session-a"], [null]])
  })

  it("shows incoming control requests without opening another window", async () => {
    const state = fixture()
    state.sharing.viewers = ["工作室 · 申请控制", "会议室 · 仅观看"]
    const { call, user } = await mount(state)
    expect(screen.getByText(/工作室 · 申请控制/)).toBeTruthy()
    await user.click(screen.getByText("管理来访设备"))
    expect(call).toHaveBeenLastCalledWith({ kind: "open", page: "sharing" })
  })

  it("dismisses only the error that was actually displayed", async () => {
    const state = fixture()
    const { user, call } = await mount({ ...state, notice: { id: "e1", source: "sharing", text: "合成错误" } }, async () => state)
    expect(screen.getByRole("alert").textContent).toContain("合成错误")
    await user.click(screen.getByLabelText("关闭通知"))
    expect(call).toHaveBeenLastCalledWith({ kind: "dismissNotice", id: "e1" })
    expect(screen.queryByRole("alert")).toBeNull()
  })

  it("only displays local JPEG thumbnails, hides on blur and never posts image data", async () => {
    const state = fixture()
    const tile = { name: "预览", status: "live", retry: false, control: false, active: true }
    state.document = { scope: "screen", content: { kind: "wall", data: {
      focused: true, devices: [], limit: 16, edge: 480, fps: 2, tiles: [
        { ...tile, id: "one", image: "/9j/AA==" },
        { ...tile, id: "other", name: "外部图像", image: "https://example.invalid/a.jpg" },
      ],
    } } }
    const { user, call } = await mount(state)
    const image = screen.getByRole("img", { name: "预览" })
    expect(image.getAttribute("src")).toBe("data:image/jpeg;base64,/9j/AA==")
    expect(screen.getAllByRole("img")).toHaveLength(1)
    fireEvent.blur(window)
    expect(screen.queryByRole("img", { name: "预览" })).toBeNull()
    await user.click(screen.getByText("全部暂停"))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "screen", operation: { kind: "wallAction", data: { step: "pause" } } })
  })

  it("renders only bounded local QR matrices and sends no display data", async () => {
    const state = fixture()
    state.document = { scope: "profile", content: { kind: "account", data: {
      busy: false, unavailable: false, notices: [], profile: {
        name: "Preview", device: "Local", server: "test", suspended: false, online: true, devices: [], telemetry: [],
        enrollment: { key: "key", expires: 2000000000, qr: "10".repeat(220) + "1" },
      },
    } } }
    const { user, call } = await mount(state)
    render(<><QR label="长邀请" bits={"0".repeat(105 ** 2)} /><QR label="oversized" bits={"1".repeat(189 ** 2)} /><QR label="invalid" bits={"x".repeat(441)} /></>)
    expect(screen.getByRole("img", { name: "登录二维码" }).getAttribute("viewBox")).toBe("-4 -4 29 29")
    expect(screen.getByRole("img", { name: "长邀请" }).getAttribute("viewBox")).toBe("-4 -4 113 113")
    expect(screen.queryByRole("img", { name: "oversized" })).toBeNull()
    expect(screen.queryByRole("img", { name: "invalid" })).toBeNull()
    await user.click(screen.getByText("隐藏"))
    expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "profile", operation: { kind: "accountAction", data: { step: "hideEnrollment" } } })
  })

  it("filters without changing native device order or assuming saved devices are online", () => {
    const { devices } = fixture()
    expect(filterDevices(devices, " ALP ", "saved").map(item => item.id)).toEqual(["a"])
    expect(filterDevices(devices, "ID", "favorite").map(item => item.id)).toEqual(["b"])
    const tagged = devices.map(item => ({ ...item, keywords: item.id === "b" ? ["Mac Studio", "办公室", "relay.example"] : [] }))
    for (const term of [" STUDIO ", "办公室", "relay.EXAMPLE"]) {
      expect(filterDevices(tagged, term, "all").map(item => item.id)).toEqual(["b"])
      expect(filterDevices(tagged, term, "saved")).toHaveLength(0)
    }
    expect(devices[0]?.online).toBeUndefined()
  })

  it("targets a stable device id and never enables unavailable connections", async () => {
    const { call, user } = await mount()
    await user.click(screen.getByRole("button", { name: "仅观看 · Alpha" }))
    expect(call).toHaveBeenCalledWith({ kind: "connect", id: "a", viewOnly: true })
    await user.type(screen.getByRole("textbox", { name: "搜索设备" }), "Beta")
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "连接设备 · Beta" }).disabled).toBe(true)
    expect(screen.queryByRole("button", { name: "传输文件 · Beta" })).toBeNull()
  })

  it("leaves the accepted draft unchanged on cancel and clears the unsaved secret after failure", async () => {
    const { call, user } = await mount(fixture(), async () => { throw "invalid" })
    const input = screen.getByLabelText<HTMLInputElement>("连接目标")
    await user.type(input, "test.local:5909")
    await user.click(screen.getByLabelText("清空目标"))
    expect(call.mock.calls.map(([action]) => action.kind)).toEqual(["refresh"])
    await user.type(input, "example.test")
    await user.type(screen.getByLabelText("配对码"), "test")
    await user.click(screen.getByRole("button", { name: "立即连接" }))
    expect(call).toHaveBeenCalledWith({ kind: "command", scope: "launcher1", operation: { kind: "dial", data: {
      target: "example.test", port: 5908, secret: "test", viewOnly: false, applicationOnly: false,
      path: "direct", mode: "desktop", remember: true, kind: "address",
    } } })
    expect(screen.getByLabelText<HTMLInputElement>("配对码").value).toBe("")
    expect(input.value).toBe("example.test")
    expect(screen.getByRole("alert")).toBeTruthy()
  })

  it("shows only host-supported tools and waits for real settings to change", async () => {
    const { call, user } = await mount()
    expect(screen.queryByText("文件中心")).toBeNull()
    await user.click(screen.getByText("设置与账号"))
    const toggle = screen.getByRole("switch")
    await user.click(toggle)
    expect(call).toHaveBeenCalledWith({ kind: "setPreference", key: "autoReconnect", value: false })
    expect(toggle.getAttribute("aria-checked")).toBe("true")
  })

  it("opens the native sharing dashboard and requires confirmation before ending a session", async () => {
    const { call, user } = await mount()
    await user.click(screen.getByText("本机共享"))
    expect(call).toHaveBeenLastCalledWith({ kind: "open", page: "sharing" })
    await user.click(screen.getByText("会话与工具"))
    await user.click(screen.getByText("断开"))
    expect(call).not.toHaveBeenCalledWith({ kind: "endSession", id: "id1" })
    await user.click(screen.getByText("确认"))
    expect(call).toHaveBeenCalledWith({ kind: "endSession", id: "id1" })
  })

  it("keeps the Caps Lock request separate from the actual listener state", async () => {
    const state = fixture()
    state.preferences = [{key: "capsLock", value: true, effective: false}]
    const { user } = await mount(state)
    await user.click(screen.getByText("设置与账号"))
    expect(screen.getByRole("switch").getAttribute("aria-checked")).toBe("true")
    expect(screen.getByText("未生效")).toBeTruthy()
    expect(screen.queryByText("已生效")).toBeNull()
  })

  it("handles native shortcuts and suppresses repeated or composing events", () => {
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "ArrowLeft", ctrlKey: true }), "Ctrl+Left")).toBe(true)
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "PageUp", altKey: true }), "Alt+PgUp")).toBe(true)
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "!", code: "Digit1", ctrlKey: true, shiftKey: true }), "Ctrl+Shift+1")).toBe(true)
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "k", ctrlKey: true }), "Ctrl+K")).toBe(true)
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "k", ctrlKey: true, repeat: true }), "Ctrl+K")).toBe(false)
    expect(matchesShortcut(new KeyboardEvent("keydown", { key: "k", ctrlKey: true, isComposing: true }), "Ctrl+K")).toBe(false)
  })

  it("opens the Windows file center even without a selected target, except in dialogs", async () => {
    const state = fixture()
    state.platform = "windows"
    state.shortcuts = { cycle: "Ctrl+Alt+Tab", connect: "Ctrl+Enter", files: "Ctrl+Alt+T" }
    state.pages.push("files")
    state.devices = []
    const { user, call } = await mount(state)
    const filesKey = () => fireEvent.keyDown(window, { key: "t", ctrlKey: true, altKey: true })
    await user.click(screen.getByText("设置与账号"))
    filesKey()
    await waitFor(() => expect(call).toHaveBeenCalledWith({ kind: "open", page: "files" }))
    await user.click(screen.getAllByText("设备")[0]!)
    await user.click(screen.getByText("会话与工具"))
    await user.click(screen.getByText("断开"))
    expect(screen.getByRole("dialog")).toBeTruthy()
    filesKey()
    expect(call.mock.calls.filter(([action]) => action.kind === "open" && action.page === "files")).toHaveLength(1)
  })

  it("keeps six destinations and steps back from a new connection to the file center", async () => {
    const state = fixture()
    state.signedIn = true
    state.pages.push("lines", "files", "relay")
    const files: Snapshot = { ...state, document: { scope: "center", content: { kind: "files", data: {
      targets: [], sessions: [], approvals: [], history: [], historyCount: 0, historyOffset: 0,
      actions: [], busy: false, queue: { tasks: [], count: 0, offset: 0 },
    } } } }
    const { user, call } = await mount(state, async action => action.kind === "open" && action.page === "files" ? files : state)
    const nav = within(screen.getByRole("navigation"))
    expect(nav.getAllByRole("button").map(button => button.textContent)).toEqual(
      ["设备", "本机共享", "流量与节点", "文件中心", "会话与工具1", "设置与账号"])
    await user.click(nav.getByText("设置与账号"))
    expect(screen.getByText("账号与安全")).toBeTruthy()
    expect(screen.getByRole("button", { name: "自建中继" })).toBeTruthy()
    await user.click(nav.getByText("文件中心"))
    expect(screen.queryByLabelText("返回")).toBeNull()
    await user.click(await screen.findByRole("button", { name: "发起连接" }))
    expect(await screen.findByLabelText("连接目标")).toBeTruthy()
    await user.keyboard("{Escape}")
    expect(await screen.findByText("打开文件传输")).toBeTruthy()
    expect(call.mock.calls.slice(-3).map(([a]) => a)).toEqual([
      { kind: "open", page: "files" }, { kind: "open", page: "newConnection" }, { kind: "open", page: "files" },
    ])
    expect(screen.queryByLabelText("返回")).toBeNull()
  })

  it("guards connection drafts before starting a separate transfer", async () => {
    const { user, call } = await mount()
    await user.type(screen.getByLabelText("连接目标"), "example.test")
    await user.type(screen.getByLabelText("配对码"), "draft")
    await user.click(screen.getByLabelText("传输文件 · Alpha"))
    await user.click(await screen.findByRole("button", { name: "取消" }))
    expect(screen.getByLabelText<HTMLInputElement>("配对码").value).toBe("draft")
    expect(call).toHaveBeenCalledTimes(1)
  })

  it("does not duplicate a click while waiting for the host", async () => {
    const { call } = await mount(fixture(), () => new Promise(() => {}))
    const button = screen.getByRole("button", { name: "连接设备 · Alpha" })
    fireEvent.click(button)
    fireEvent.click(button)
    await waitFor(() => expect(call.mock.calls.filter(([action]) => action.kind === "connect")).toHaveLength(1))
  })
})
