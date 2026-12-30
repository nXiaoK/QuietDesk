import { afterEach, expect, it, vi } from "vitest"
import { cleanup, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { BenchmarkState } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

function setup(change: Partial<BenchmarkState> = {}) {
  const state: Snapshot = {
    platform: "mac", version: "test", build: 1, computer: "fixture", language: "en", signedIn: false, preferences: [], busy: false,
    pages: ["benchmark"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "benchmark", data: {
      kind: "session", title: "Synthetic", targets: [], running: false, durations: [15, 30, 60], duration: 30, finished: 0,
      routes: [{ id: "opaque", name: "Direct", relay: false, selected: true, phase: "ready", connectable: true }], notes: [],
      archive: { scopes: [{ id: "current", name: "Desk" }], filter: "current", everything: false, revision: "selection",
        offset: 0, total: 1, assessment: ["Summary"], results: [{ id: "test", name: "Test", date: "today", entries: [] }] },
      ...change,
    } } },
  }
  const call = vi.fn(async (_action: Action) => state)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {} }} />)
  return { call, user }
}

it("requires explicit consent for a real session test and scoped history changes", async () => {
  const { call, user } = setup()
  await user.click(await screen.findByRole("button", { name: /Start test/ }))
  expect(screen.getByRole("dialog").textContent).toContain("Relay credit")
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(screen.getByRole("button", { name: "Start" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "benchmarkAction", data: { step: "start" } } })
  await user.click(screen.getByRole("button", { name: "Clear device history" }))
  expect(call).toHaveBeenCalledTimes(2)
  await user.click(screen.getByRole("button", { name: "Confirm" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: {
    kind: "benchmarkAction", data: { step: "clearRuns", revision: "selection" },
  } })
})

it("reports measured probe time without attributing any FPS, traffic or media latency", async () => {
  const { call, user } = setup({ kind: "reachability", running: true,
    routes: [{ id: "relay", name: "Relay", relay: true, selected: true, phase: "measuring", attempts: 4, replies: 3,
      rtt: 8.36, jitter: 1.6, elapsed: 4, duration: 10, connectable: false }] })
  expect((await screen.findByText(/Probe time 8.4 ms/)).textContent).toContain("3/4")
  expect(screen.queryByText(/RTT|FPS|Mbps/)).toBeNull()
  expect(screen.queryByText("Connect on this route")).toBeNull()
  await user.click(screen.getByRole("button", { name: "Skip route" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "benchmarkAction", data: { step: "skip", id: "relay" } } })
})
