import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Update } from "@/lib/events"
import type { Action, Snapshot } from "@/lib/workspace"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

it("preserves the filter and unchanged tiles on a single frame, and hides every preview on blur", async () => {
  const a = { id: "one", name: "Test A", image: "/9j/AAAA", status: "Live", retry: false, control: true, active: true }
  const b = { ...a, id: "two", name: "Test B" }
  const state: Snapshot = {
    revision: 1, platform: "mac", version: "test", build: 1, computer: "fixture", language: "en", signedIn: true, preferences: [], busy: false,
    pages: ["wall"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "wall", data: {
      limit: 16, edge: 480, fps: 2, focused: true, tiles: [a, b], devices: [
        { id: "next", name: "other", nid: "123456789", platform: "macOS", enabled: true, watching: false },
      ],
    } } },
  }
  const user = userEvent.setup({ writeToClipboard: false })
  let publish!: (event: Update) => void
  const call = vi.fn(async (_action: Action) => state)
  render(<App host={{ call, presented: async () => {}, subscribe: async cb => { publish = cb; return () => {} } }} />)
  const image = await screen.findByRole("img", { name: "Test A" })
  const filter = screen.getByRole<HTMLInputElement>("searchbox")
  await user.type(filter, "other")
  act(() => publish({ revision: 2, changes: [{ wallTiles: { scope: "one", upsert: [{ ...b, image: null, active: false, status: "Revoked" }] } }] }))
  expect(filter.value).toBe("other")
  expect(document.activeElement).toBe(filter)
  expect(screen.queryByRole("img", { name: "Test B" })).toBeNull()
  expect(screen.getByRole("img", { name: "Test A" })).toBe(image)
  act(() => publish({ revision: 3, changes: [{ wallTiles: { scope: "old", upsert: [b] } }] }))
  expect(screen.queryByRole("img", { name: "Test B" })).toBeNull()
  fireEvent.blur(window)
  expect(screen.queryByRole("img", { name: "Test A" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Add" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "wallAction", data: { step: "add", id: "next" } } })
})
