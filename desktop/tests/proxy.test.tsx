import { afterEach, expect, it, vi } from "vitest"
import { cleanup, render, screen, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { ProxyScope } from "@/lib/rpc"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

it("keeps independent drafts and clears proxy credentials when auth or a scope is disabled", async () => {
  const scopes: ProxyScope[] = ["account", "relay", "direct"]
  const state: Snapshot = {
    platform: "windows", version: "test", build: 1, computer: "fixture", language: "en", signedIn: false, preferences: [], busy: false,
    pages: ["proxy"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "proxy", data: { profiles: scopes.map(scope => ({
      profile: { scope, enabled: true, kind: "connect", host: "localhost", port: "8080", authentication: true }, unreadable: false,
    })) } } },
  }
  const call = vi.fn(async (_action: Action) => state)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {} }} />)
  const relay = within(await screen.findByRole("form", { name: "App relays" }))
  const direct = within(screen.getByRole("form", { name: "Direct connections" }))
  await user.type(direct.getByLabelText("Username"), "keep")
  await user.type(relay.getByLabelText("Password"), "secret")
  await user.click(relay.getByRole("switch", { name: "Authenticate" }))
  await user.click(relay.getByRole("switch", { name: "Authenticate" }))
  expect((relay.getByLabelText("Password") as HTMLInputElement).value).toBe("")
  await user.type(relay.getByLabelText("Username"), "secret")
  await user.click(relay.getByRole("switch", { name: "Require a proxy" }))
  await user.click(relay.getByRole("button", { name: "Save proxy" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "saveProxy", data: {
    profile: { scope: "relay", enabled: false, kind: "connect", host: "localhost", port: "8080", authentication: true },
    username: "", password: "",
  } } })
  expect((direct.getByLabelText("Username") as HTMLInputElement).value).toBe("keep")
})
