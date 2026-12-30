import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { AssistState } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function setup(change: Partial<AssistState>) {
  const state: Snapshot = {
    platform: "mac", version: "test", build: 1, computer: "fixture", language: "en", signedIn: true, preferences: [], busy: false,
    pages: ["assistance", "files"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "assistance", data: {
      available: true, invitation: false, status: "Synthetic", viewing: false, camera: false, control: false, ...change,
    } } },
  }
  const call = vi.fn(async (_action: Action) => state)
  let guard!: () => Promise<boolean>
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {}, subscribe: async (_, close) => { guard = close; return () => {} } }} />)
  await screen.findByText("Synthetic")
  return { call, user, guard }
}

it("redacts an invitation on blur and protects escape, native close and navigation while assisting", async () => {
  const { call, user, guard } = await setup({ current: "run", invitation: true, qr: "1".repeat(441) })
  expect(screen.getByRole("img", { name: "Assistance QR" })).toBeTruthy()
  fireEvent.blur(window)
  expect(screen.queryByRole("img", { name: "Assistance QR" })).toBeNull()
  await user.keyboard("{Escape}")
  expect(await screen.findByText("End this assistance session?")).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "Cancel" }))
  let pending!: Promise<boolean>
  act(() => { pending = guard() })
  await user.click(await screen.findByRole("button", { name: "Cancel" }))
  expect(await pending).toBe(false)
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(screen.getByRole("button", { name: "File center" }))
  expect(await screen.findByRole("dialog")).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "End assistance" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "open", page: "files" })
})

it("binds stopping assistance to the specific current session", async () => {
  const { call, user } = await setup({ current: "live", camera: true })
  expect(screen.getByRole("button", { name: "Show camera" })).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "End assistance" }))
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(await screen.findByRole("button", { name: "Confirm" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: {
    kind: "assistAction", data: { step: "stop", current: "live" },
  } })
})
