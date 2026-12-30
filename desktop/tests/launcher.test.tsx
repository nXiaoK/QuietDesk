import { afterEach, expect, it, vi } from "vitest"
import { cleanup, fireEvent, render, screen } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import { parseTarget, portNumber } from "@/lib/target"
import type { Action, Snapshot } from "@/lib/workspace"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function launch(platform: Snapshot["platform"] = "mac", binding?: string, routes: { id: string, name: string }[] = []) {
  const state: Snapshot = {
    platform, version: "test", build: 1, computer: "fixture", language: "zh", signedIn: !!binding, preferences: [], busy: false,
    pages: ["devices", "account"], sessions: [], devices: [], sharing: { active: false, working: false, addresses: [] },
    document: { scope: "one", content: { kind: "launcher", data: {
      applications: platform === "mac", appOnly: false, directTools: true, viewOnly: false, binding, routes, handoff: [],
      lan: { adapters: [], busy: false, items: [{ id: "opaque", name: "nearby", endpoint: "192.0.2.1:5942" }] },
    } } },
  }
  const call = vi.fn(async (_action: Action) => state)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {} }} />)
  const input = await screen.findByLabelText<HTMLInputElement>("连接目标")
  return { user, input, call }
}

it("accepts direct hosts, grouped device IDs, IPv4, IPv6 and complete invitations only", () => {
  const good = [["::1", "::1", 5908], ["[::1]:65535", "::1", 65535], ["desk.local", "desk.local", 5908], ["192.0.2.3:1", "192.0.2.3", 1]]
  for (const [value, target, port] of good) expect(parseTarget(String(value))).toEqual({ kind: "address", target, port })
  for (const text of ["123 456 789", "123-456-789", "qd:123456789"]) expect(parseTarget(text)).toMatchObject({ kind: "deviceId", target: "123456789" })
  for (const port of ["", "0", "65536", "0xFF", "-1", "123 "]) expect(portNumber(port)).toBeNull()
  for (const address of ["", " ", "quietdesk://host", "host\nx", "https://host", "x@y", "a/b", "a#b", "host:0", "a:65536", "[host]:2",
    "192.0.2.999", "[::2", "012345678", "000", "quietdesk://[192.0.2.3]:1#fake", "quietdesk://host:1#x#y", "quietdesk://::1:5908#x"]) {
    expect(typeof parseTarget(address), address).toBe("string")
  }
})

it("scopes ID auth to the active account and keeps view and app-only choices", async () => {
  const { user, input, call } = await launch("mac", "member1")
  await user.type(input, "123-456-789")
  await user.type(screen.getByLabelText("连接密码或临时码"), "once")
  await user.click(screen.getByText("连接选项"))
  await user.click(screen.getByRole("switch", { name: "仅观看" }))
  await user.click(screen.getByRole("switch", { name: "仅应用" }))
  await user.click(screen.getByRole("button", { name: "观看" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "one", operation: { kind: "dial", data: {
    kind: "deviceId", target: "123456789", port: 5908, path: "automatic", secret: "once", applicationOnly: true,
    viewOnly: true, remember: true, mode: "desktop", binding: "member1",
  } } })
  expect(screen.getByLabelText<HTMLInputElement>("连接密码或临时码").value).toBe("")
})

it("masks and clears invitations and does not let a foreign URL become a target", async () => {
  const { user, input, call } = await launch("windows")
  const link = "quietdesk://[2001:db8::3]:5908#synthetic"
  fireEvent.change(input, { target: { value: link } })
  expect(input.type).toBe("password")
  await user.click(screen.getByRole("button", { name: "立即连接" }))
  expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({ kind: "invitation", target: link, secret: "" }) } }))
  expect(input.value).toBe("")
  fireEvent.change(input, { target: { value: "https://example.test" } })
  await user.click(screen.getByRole("button", { name: "立即连接" }))
  expect(call).toHaveBeenCalledTimes(2)
})

it("opens the Windows standalone file channel without sending an invitation twice or saving a pairing credential", async () => {
  const { user, input, call } = await launch("windows")
  const link = "quietdesk://desk.example:5908#synthetic"
  fireEvent.change(input, { target: { value: link } })
  await user.click(screen.getByText("连接选项"))
  expect(screen.queryByText("保存为映射设备")).toBeNull()
  await user.click(screen.getByRole("button", { name: "传输文件" }))
  expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({
    kind: "invitation", target: link, secret: "", mode: "files", applicationOnly: false,
  }) } }))
  expect(input.value).toBe("")
})

it("opens a temporary mapping without saving the Windows pairing code", async () => {
  const { user, input, call } = await launch("windows")
  const link = "quietdesk://desk.example:5908#synthetic"
  fireEvent.change(input, { target: { value: link } })
  await user.click(screen.getByText("连接选项"))
  await user.click(screen.getByRole("button", { name: "临时端口映射" }))
  expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({
    kind: "invitation", target: link, secret: "", mode: "mapping", applicationOnly: false,
  }) } }))
  expect(input.value).toBe("")
})

it("fills a Bonjour result without sending a credential or silently connecting", async () => {
  const { user, input, call } = await launch()
  await user.type(input, "old.local")
  await user.type(screen.getByLabelText("配对码"), "old-key")
  await user.click(screen.getByRole("button", { name: "填入地址" }))
  expect(input.value).toBe("192.0.2.1:5942")
  expect(screen.getByLabelText<HTMLInputElement>("配对码").value).toBe("")
  expect(call).toHaveBeenCalledTimes(1)
})
it("scopes Linux pairing storage consent to one explicit desktop connection", async () => {
  const { user, input, call } = await launch("linux")
  const address = (text: string) => fireEvent.change(input, { target: { value: text } })
  address("one.local")
  await user.click(screen.getByText("连接选项"))
  const save = () => screen.getByRole("switch", { name: "连接成功后在本机保存设备和配对码" })
  expect(save().getAttribute("aria-checked")).toBe("false")
  await user.click(save())
  address("two.local")
  expect(save().getAttribute("aria-checked")).toBe("false")
  await user.click(save())
  await user.click(screen.getByRole("button", { name: "传输文件" }))
  expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({ mode: "files", remember: false }) } }))
  await user.click(save())
  await user.click(screen.getByRole("button", { name: "立即连接" }))
  expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({ mode: "desktop", remember: true }) } }))
  expect(save().getAttribute("aria-checked")).toBe("false")
})

it.each([["立即连接", "desktop"], ["传输文件", "files"], ["临时端口映射", "mapping"]])(
  "binds the Linux %s relay choice to the signed-in account", async (label, mode) => {
    const { call, user } = await launch("linux", "current", [{ id: "selected", name: "My node" }])
    await user.click(screen.getByText("连接选项"))
    await user.click(screen.getByRole("switch", { name: "连接成功后在本机保存设备和配对码" }))
    await user.selectOptions(screen.getByLabelText("指定线路"), "relay")
    await user.selectOptions(screen.getByLabelText("中继节点"), "selected")
    await user.type(screen.getByLabelText("目标中继设备标识"), "peer")
    await user.type(screen.getByLabelText("配对码"), "synthetic")
    await user.click(screen.getByRole("button", { name: label }))
    expect(call).toHaveBeenLastCalledWith(expect.objectContaining({ operation: { kind: "dial", data: expect.objectContaining({
      binding: "current", node: "selected", path: "relay", device: "peer", mode, remember: false,
    }) } }))
  })
