import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, renderHook, waitFor } from "@testing-library/react"
import { WorkspaceStream, type Update } from "@/lib/events"
import type { Action, Host, Snapshot } from "@/lib/workspace"
import { useWorkspace } from "@/lib/use-workspace"

afterEach(cleanup)

function initial(revision = 1): Snapshot {
  return {
    revision, platform: "mac", language: "en", version: "test", build: 1, signedIn: false, computer: "fixture",
    busy: false, pages: ["devices"], preferences: [], sessions: [], sharing: { active: false, working: false, addresses: [] },
    devices: ["a", "b"].map(id => ({ id, endpoint: id, name: id, source: "saved", favorite: false, connectable: true, files: true })),
  }
}

it("combines replies and channel events in revision order without replacing unchanged rows", () => {
  const stream = new WorkspaceStream()
  const base = initial()
  const changed = { ...base.devices[1]!, online: true }
  const event: Update = { revision: 3, changes: [{ devices: { upsert: [changed], remove: [], order: ["b", "a"] } }] }
  expect(stream.accept(event)).toBeUndefined()
  expect(stream.accept(base)).toBe(base)
  expect(stream.missing).toBe(true)
  const view = stream.accept({ revision: 2, changes: [{ sharing: { value: { ...base.sharing, active: true } } }] })!
  expect(view.sharing.active).toBe(true)
  expect(view.devices[0]).toBe(changed)
  expect(view.devices[1]).toBe(base.devices[0])
  expect(stream.missing).toBe(false)
  expect(stream.accept(event)).toBe(view)
  expect(stream.accept(base)).toBe(view)
  expect(stream.accept({ revision: 4, changes: [{ devices: { upsert: [], remove: ["a"] } }] })?.devices).toEqual([changed])
})

it("subscribes before bootstrap, never polls on focus and heals a gap without replaying the last command", async () => {
  let publish!: (event: Update) => void
  const off = vi.fn()
  const subscribe = vi.fn(async (receive: typeof publish) => { publish = receive; return off })
  let revision = 1
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial(revision) : undefined)
  const host: Host = { subscribe, call, presented: async () => {} }
  const { result, unmount } = renderHook(() => useWorkspace(host))
  await waitFor(() => expect(result.current.state?.revision).toBe(1))
  expect(subscribe.mock.invocationCallOrder[0]).toBeLessThan(call.mock.invocationCallOrder[0]!)
  window.dispatchEvent(new Event("focus"))
  await act(async () => { await result.current.send({ kind: "dismiss" }) })
  expect(call).toHaveBeenCalledTimes(2)
  revision = 5
  act(() => publish({ revision: 4, changes: [{ notice: {} }] }))
  await waitFor(() => expect(result.current.state?.revision).toBe(5))
  expect(call.mock.calls.map(([action]) => action.kind)).toEqual(["refresh", "dismiss", "refresh"])
  unmount()
  expect(off).toHaveBeenCalledOnce()
})
