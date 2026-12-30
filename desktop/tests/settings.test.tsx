import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Navigation, Snapshot } from "@/lib/workspace"
import type { Update } from "@/lib/events"
import { record } from "@/lib/recorder"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

function settings(): Snapshot {
  return {
    revision: 1, platform: "mac", language: "zh-Hans", computer: "test", version: "preview", build: 1, busy: false,
    sessions: [], devices: [], preferences: [], sharing: { active: false, working: false, addresses: [] }, signedIn: false,
    pages: ["settings", "quality", "files"], document: { scope: "scope1", content: { kind: "settings", data: {
      qualities: [], bindings: [{ id: "openFileTransfer", name: "打开文件传输" }], canClear: true,
      exceptions: [], exceptionLimit: 20, sessions: [],
      mac: { scaling: "fitWindow", resize: false, cursor: false, audio: false, idle: true },
    } } },
  }
}

async function mount() {
  let guard!: () => Promise<boolean>
  let navigate!: (request: Navigation) => void
  let publish!: (event: Update) => void
  const initial = settings()
  const call = vi.fn(async (action: Action) => {
    if (action.kind === "refresh") return initial
    if (action.kind === "command" && action.operation.kind === "assignShortcut" && action.operation.data.chord?.key === 100) {
      throw { code: "invalid", field: "chord", message: "保留键测试" }
    }
    if (action.kind === "dismiss") return { ...initial, revision: 3, document: null }
    return undefined
  })
  render(<App host={{ call, presented: async () => {}, subscribe: async (onUpdate, allowClose, open) => { navigate = open; guard = allowClose; publish = onUpdate; return () => {} } }} />)
  await screen.findByLabelText("打开文件传输")
  return { call, publish, guard, navigate, user: userEvent.setup({ writeToClipboard: false }) }
}

it("records physical keys and ignores repeats, modifiers and composition", () => {
  const key = (code: string, more = {}) => new KeyboardEvent("keydown", { code, ctrlKey: true, ...more })
  for (const e of [key("KeyA", { repeat: true }), key("KeyA", { isComposing: true }), key("ControlLeft")]) expect(record(e, true)).toBeUndefined()
  expect(record(key("KeyA"), true)?.chord.key).toBe(0)
  expect(record(key("KeyA"), false)?.chord.key).toBe(65)
  expect(record(key("KeyA", { metaKey: true }), false)).toBeNull()
  expect(record(key("F20", { ctrlKey: false }), true)?.chord.key).toBe(90)
})

it("retains focused recorder state on native changes and sends the scoped typed command", async () => {
  const { call, publish, user } = await mount()
  const target = screen.getByLabelText<HTMLInputElement>("打开文件传输")
  await user.click(target)
  fireEvent.keyDown(target, { key: "t", code: "KeyT", metaKey: true, ctrlKey: true })
  act(() => publish({ revision: 2, changes: [{ sessions: { value: [{ id: "a", title: "test" }] } }] }))
  expect(document.activeElement).toBe(target)
  expect(target.value).toContain("⌘")
  await user.click(screen.getByRole("button", { name: "保存" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope1", operation: { kind: "assignShortcut",
    data: { id: "openFileTransfer", chord: { key: 17, ctrl: true, meta: true, shift: false, alt: false } } } })
  expect(screen.queryByText("取消录制")).toBeNull()
})

it("shows native shortcut field errors next to the recorder and cancels without writing", async () => {
  const { user, call } = await mount()
  const target = screen.getByLabelText<HTMLInputElement>("打开文件传输")
  await user.click(target)
  fireEvent.keyDown(target, { key: "F8", code: "F8" })
  await user.click(screen.getByRole("button", { name: "保存" }))
  expect(within(target.parentElement!).getByRole("alert").textContent).toEqual("保留键测试")
  await user.click(screen.getByRole("button", { name: "取消录制" }))
  expect(call).toHaveBeenCalledTimes(2)
})

it("protects unsaved settings, closes the modal first and returns one level", async () => {
  const { call, user } = await mount()
  await user.click(screen.getByRole("switch", { name: "低延迟光标" }))
  await user.keyboard("{Escape}")
  expect(await screen.findByRole("dialog")).toBeTruthy()
  await user.keyboard("{Escape}")
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(call).toHaveBeenCalledTimes(1)
  expect(screen.getByRole("switch", { name: "低延迟光标" }).getAttribute("aria-checked")).toBe("true")
  await user.click(screen.getByRole("button", { name: "返回" }))
  await user.click(await screen.findByRole("button", { name: "放弃修改" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "dismiss" })
})

it("guards a native window close and keeps edits after cancellation", async () => {
  const { guard, user } = await mount()
  expect(await guard()).toBe(true)
  await user.click(screen.getByRole("switch", { name: "低延迟光标" }))
  let pending!: Promise<boolean>
  act(() => { pending = guard() })
  expect(await screen.findByRole("dialog")).toBeTruthy()
  expect(await guard()).toBe(false)
  await user.click(screen.getByRole("button", { name: "取消" }))
  expect(await pending).toBe(false)
  expect(screen.getByRole("switch", { name: "低延迟光标" }).getAttribute("aria-checked")).toBe("true")
  act(() => { pending = guard() })
  await user.click(await screen.findByRole("button", { name: "放弃修改" }))
  expect(await pending).toBe(true)
})

it("keeps a dirty page intact on rejected menu navigation and returns only the native request id", async () => {
  const { user, call, navigate } = await mount()
  const id = "10101010-0000-4444-bbbb-123456789abc"
  await user.click(screen.getByRole("switch", { name: "低延迟光标" }))
  await act(async () => navigate({ page: "files", id }))
  await user.click(await screen.findByRole("button", { name: "取消" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "answerNavigation", id, accept: false })
  expect(screen.getByRole("switch", { name: "低延迟光标" }).getAttribute("aria-checked")).toBe("true")
  await act(async () => navigate({ page: "files" }))
  await user.click(await screen.findByRole("button", { name: "放弃修改" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "open", page: "files" })
})

it("asks before opting in to beta, preserves the channel on cancel and sends the live target", async () => {
  const initial = settings()
  initial.pages = ["updates"]
  initial.document = { scope: "scope2", content: { kind: "updates", data: {
    target: "live1", channel: "stable", connected: false, details: "0.8.5", steps: ["apply", "useBeta"],
    restarts: false, automatic: { check: true, install: false },
  } } }
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  render(<App host={{ call, presented: async () => {}, subscribe: async () => () => {} }} />)
  const user = userEvent.setup({ writeToClipboard: false })
  const join = await screen.findByRole("button", { name: "加入测试渠道" })
  await user.click(join)
  expect(screen.getByRole("dialog").textContent).toContain("不会自动降级")
  await user.click(screen.getByRole("button", { name: "取消" }))
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(join)
  await user.click(screen.getByRole("button", { name: "确认加入" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "scope2",
    operation: { kind: "updateApp", data: { step: "useBeta", target: "live1" } } })
})
