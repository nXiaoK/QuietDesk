import { afterEach, expect, it, vi } from "vitest"
import { cleanup, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { MappingState } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

const devices = [{ id: "desk", name: "Desk", connected: true, routes: [{ id: "lan", name: "LAN" }, { id: "relay", name: "Relay" }] }]
const editor = { device: "desk", name: "", local: "8080", host: "127.0.0.1", port: "", session: true, editing: false }
const start = (data: MappingState) => {
  const state: Snapshot = {
    platform: data.persistent ? "mac" : "windows", version: "test", build: 1, computer: "fixture", language: "en", signedIn: false, preferences: [], busy: false,
    pages: ["mappings"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "mappings", data } },
  }
  const call = vi.fn(async (_action: Action) => state)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {} }} />)
  return { user, call }
}

it("uses a separate mapping route and lifetime and never posts hidden rule keys", async () => {
  const { user, call } = start({ persistent: true, devices, rules: [], editor })
  await user.selectOptions(await screen.findByLabelText("Route"), "relay")
  await user.click(screen.getByRole("switch"))
  await user.click(screen.getByRole("button", { name: "Save and start" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "saveMapping", data: {
    form: { ...editor, route: "relay", session: false }, start: true,
  } } })
})

it("asks before switching every mapping and sends one scoped operation", async () => {
  const { user, call } = start({ persistent: true, devices, rules: [
    { device: "desk", id: "a", session: false, name: "Service A", status: "Listening", enabled: true, route: "lan" },
    { device: "desk", id: "b", session: false, name: "Service B", status: "Stopped", enabled: false },
  ] })
  await user.selectOptions((await screen.findAllByLabelText("Route"))[0]!, "relay")
  await user.click(screen.getAllByRole("button", { name: "Switch route" })[0]!)
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(await screen.findByRole("button", { name: "Confirm" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "switchMapping", data: {
    device: "desk", route: "relay",
  } } })
})

it("discards only the active editor on Escape and keeps authorization-bound mappings separate", async () => {
  const { user, call } = start({ persistent: false, devices: [{ ...devices[0]!, routes: [] }], rules: [], editor })
  expect(await screen.findByText("Stops when the session ends.")).toBeTruthy()
  expect(screen.queryByRole("button", { name: "Save" })).toBeNull()
  await user.type(screen.getByLabelText("Target port"), "80")
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(await screen.findByRole("button", { name: "Discard" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "leaveMapping" } })
})
