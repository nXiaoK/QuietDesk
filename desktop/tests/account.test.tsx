import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { AccountLogin, AccountProfile, AccountState } from "@/lib/rpc"
import type { Update } from "@/lib/events"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

const login: AccountLogin = { url: "https://desk.xiaok.eu.org", configured: true, register: true, forgot: true, verify: false, pending: false }
const profile: AccountProfile = {
  name: "Preview", device: "Local", server: login.url, suspended: false, online: true,
  devices: [{ id: "self", local: true, platform: "macOS", name: "Local", nid: "123456789" }], telemetry: [],
}

function setup(data: Partial<AccountState>) {
  const state: Snapshot = {
    revision: 1, platform: "mac", version: "test", build: 1, computer: "fixture", language: "en", signedIn: !!data.profile, preferences: [], busy: false,
    pages: ["account", "settings"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "first", content: { kind: "account", data: { busy: false, unavailable: false, notices: [], ...data } } },
  }
  let update!: (event: Update) => void
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? state : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {}, subscribe: async publish => { update = publish; return () => {} } }} />)
  return { call, user, change: (scope: string) => act(() => update({ revision: 2, changes: [{ document: { value: { ...state.document!, scope } } }] })) }
}

it("probes the official service once and submits credentials without an address", async () => {
  const { call, user } = setup({ login })
  const field = await screen.findByLabelText<HTMLInputElement>("Password")
  await user.type(field, "entry")
  await user.type(screen.getByLabelText("Username"), "fixture")
  expect(screen.queryByLabelText("Server URL")).toBeNull()
  expect(screen.queryByRole("button", { name: "Trust server" })).toBeNull()
  const probe = { kind: "command", scope: "first", operation: { kind: "accountAction", data: { step: "probe" } } }
  expect(call).toHaveBeenCalledTimes(2)
  expect(call).toHaveBeenLastCalledWith(probe)
  await user.click(screen.getByRole("button", { name: "Retry connection" }))
  expect(call).toHaveBeenCalledTimes(3)
  expect(call).toHaveBeenLastCalledWith(probe)
  expect(screen.getByRole("button", { name: "Register" })).toBeTruthy()
  expect(screen.getByRole("button", { name: "Forgot password" })).toBeTruthy()
  expect(screen.getByRole("button", { name: "Get a device code" })).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "Sign in" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "first", operation: { kind: "signIn",
    data: { username: "fixture", password: "entry", totp: "" } } })
  expect(field.value).toBe("")
})

it("discards an unsent credential when ownership changes and never submits a server fingerprint", async () => {
  const { user, change } = setup({ login })
  await user.type(await screen.findByLabelText("Password"), "old")
  change("second")
  expect(screen.getByLabelText<HTMLInputElement>("Password").value).toBe("")
  cleanup()
  const next = setup({ login: { ...login, url: "https://desk.xiaok.eu.org.invalid" } })
  expect(await screen.findByRole("alert")).toBeTruthy()
  expect(screen.queryByLabelText("Password")).toBeNull()
  expect(next.call).toHaveBeenCalledTimes(1)
})

it("requires confirmation for the exact enrollment, does not allow self-removal or expose the one-time link", async () => {
  const { call, user } = setup({ profile: { ...profile, approval: { id: "pending", name: "New device" },
    enrollment: { key: "qr", qr: "0".repeat(441), expires: 2000000000 } } })
  expect(await screen.findByRole("img", { name: "Sign-in QR" })).toBeTruthy()
  expect(screen.queryByRole("button", { name: "Remove" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Copy sign-in link" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "first", operation: { kind: "accountAction", data: { step: "copyEnrollment", id: "qr" } } })
  await user.click(screen.getByRole("button", { name: "Approve" }))
  expect(call).toHaveBeenCalledTimes(2)
  await user.click(screen.getByRole("button", { name: "Confirm" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "first", operation: { kind: "authorizeEnrollment", data: { id: "pending", approve: true } } })
})

it("keeps incoming bodies private until explicitly received and limits note actions by state", async () => {
  const { call, user } = setup({ profile: { ...profile, notes: [
    { id: "note", device: "Example", incoming: true, status: "pending", message: "unopened" },
  ] } })
  expect(await screen.findByText("Example")).toBeTruthy()
  expect(screen.queryByText("unopened")).toBeNull()
  expect(screen.queryByRole("button", { name: "Send" })).toBeNull()
  await user.click(screen.getByRole("button", { name: "Receive" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "first", operation: { kind: "sessionNote", data: { id: "note", step: "open" } } })
})
