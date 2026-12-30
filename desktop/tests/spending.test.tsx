import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { Update } from "@/lib/events"
import type { Document, SpendingPrompt } from "@/lib/rpc"

afterEach(cleanup)
const initial: SpendingPrompt = { id: "first", platform: false, available: "1073741824", daily: "0", remaining: "0",
  estimate: "734003200", threshold: "524288000", second: false }
async function mount(quote: SpendingPrompt) {
  const doc = (spending: SpendingPrompt): Document => ({ scope: "one", spending, content: { kind: "files", data: {
    targets: [], approvals: [], sessions: [], history: [], historyCount: 0, historyOffset: 0, actions: [], busy: false,
    queue: { count: 0, offset: 0, tasks: [] },
  } } })
  const state: Snapshot = { revision: 1, platform: "linux", computer: "fixture", language: "en", version: "1", build: 1,
    signedIn: true, busy: false, pages: ["files"], devices: [], sessions: [], preferences: [],
    sharing: { active: false, working: false, addresses: [] }, document: doc(quote) }
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? state : undefined)
  let receive!: (update: Update) => void
  render(<App host={{ call, presented: async () => {}, subscribe: async onUpdate => { receive = onUpdate; return () => {} } }} />)
  await screen.findByRole("dialog")
  return { user: userEvent.setup({ writeToClipboard: false }), call, replace: (next: SpendingPrompt) =>
    act(() => receive({ revision: 2, changes: [{ document: { value: doc(next) } }] })) }
}

it("separately addresses the extra approval with no editable amount or route on the wire", async () => {
  const { user, call, replace } = await mount(initial)
  expect(screen.getByText(/Estimated transfer 700 MB/)).toBeTruthy()
  await user.click(screen.getByText("Continue"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "answerSpending", data: { id: "first", accept: true } } })
  replace({ ...initial, id: "second", second: true })
  expect((await screen.findByRole("alert")).textContent).toContain("500 MB")
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "answerSpending", data: { id: "second", accept: false } } })
})

it("presents unknown port usage as unbounded rather than zero bytes", async () => {
  const { user, call } = await mount({ ...initial, platform: true, estimate: null, daily: "1073741824", remaining: "52428800" })
  expect(screen.getByText(/no fixed total/)).toBeTruthy()
  expect(screen.getByText("50 MB")).toBeTruthy()
  await user.click(screen.getByText("Cancel"))
  expect(call.mock.calls.at(-1)?.[0]).toMatchObject({ operation: { data: { id: "first", accept: false } } })
})
