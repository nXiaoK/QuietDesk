import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { Update } from "@/lib/events"
import type { IdentityState } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function mount() {
  const data: IdentityState = {
    badge: { key: "member", nid: "123 456 789", canReveal: true, reason: "", lockedUntil: 0, busy: false },
    rules: { permission: "confirm", verify: "temp", codeStyle: "alnum8", rotate: "afterSession", lockAfterSession: false },
    restrictions: [{ field: "codeStyle", value: "digits6", reason: "服务要求更强的验证码" }],
    passwordSet: true, canSet: true, minimum: 8, entries: [], mode: "blacklist", loaded: true,
    visits: [{ account: "Synthetic", device: "Test device", id: "visit", nid: "222222222", time: 1234, result: "approved" }], reports: true,
  }
  const initial: Snapshot = {
    revision: 1, platform: "windows", version: "test", build: 1, computer: "fixture", language: "zh-Hans", signedIn: true,
    preferences: [], busy: false, pages: ["identity"], sessions: [], sharing: { active: true, working: false, addresses: [] }, devices: [],
    document: { scope: "access", content: { kind: "identity", data } },
  }
  let push!: (event: Update) => void
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {}, subscribe: async update => { push = update; return () => {} } }} />)
  await screen.findByText("123 456 789")
  return { user, call, reveal(code: string | undefined, revision: number) {
    const badge = { ...data.badge!, code }
    act(() => push({ revision, changes: [{ document: { value: { scope: "access", content: { kind: "identity", data: { ...data, badge } } } } }] }))
  } }
}

it("enforces restrictions and keeps temporary codes out of copy and refresh commands", async () => {
  const { user, call, reveal } = await mount()
  expect(screen.getByRole<HTMLOptionElement>("option", { name: "6 位数字" }).disabled).toBe(true)
  fireEvent.blur(window)
  fireEvent.focus(window)
  await user.click(screen.getByRole("button", { name: "显示" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "access", operation: { kind: "identityCode", data: { key: "member", step: "show" } } })
  reveal("synthetic-code", 2)
  expect(screen.getByText("synthetic-code")).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "复制验证码" }))
  await user.click(screen.getByRole("button", { name: "刷新临时码" }))
  fireEvent.blur(window)
  expect(screen.queryByText("synthetic-code")).toBeNull()
  fireEvent.focus(window)
  expect(screen.queryByText("synthetic-code")).toBeNull()
  reveal(undefined, 3)
  reveal("fresh-code", 4)
  expect(screen.getByText("fresh-code")).toBeTruthy()
  expect(JSON.stringify(call.mock.calls)).not.toContain("synthetic-code")
})

it("clears typed passwords, confirms deletion and submits only a scoped visitor report", async () => {
  const { user, call } = await mount()
  const password = screen.getByLabelText<HTMLInputElement>("新密码")
  await user.type(password, "test")
  expect(screen.getByRole<HTMLButtonElement>("button", { name: "保存密码" }).disabled).toBe(true)
  await user.type(password, "-synthetic")
  await user.click(screen.getByRole("button", { name: "保存密码" }))
  expect(password.value).toBe("")
  await user.click(screen.getByRole("button", { name: "清除密码" }))
  await user.click(await screen.findByRole("button", { name: "取消" }))
  expect(call).toHaveBeenCalledTimes(2)
  await user.selectOptions(screen.getByLabelText("举报理由"), "fraud")
  await user.click(screen.getByRole("button", { name: "举报" }))
  expect(call).toHaveBeenCalledTimes(2)
  await user.click(await screen.findByRole("button", { name: "确认" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "access", operation: {
    kind: "reportVisitor", data: { key: "member", id: "visit", reason: "fraud" },
  } })
})
