import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { DeviceCard, Document } from "@/lib/rpc"
import type { Action, Snapshot } from "@/lib/workspace"
import type { Update } from "@/lib/events"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })

async function mount(changes?: Partial<DeviceCard>) {
  let push!: (event: Update) => void
  const card: DeviceCard = {
    name: "Fixture", endpoint: "desk.local:5908", saved: true, favorite: false, canConnect: true, files: true, benchmark: true,
    mapping: true, needsCode: true, viewOnly: false, applications: true, appOnly: false, probing: false, routes: [],
    recent: [{ time: 1700500000, detail: "real timestamp fixture" }], ...changes,
  }
  const detail = (card: DeviceCard): Document => ({ scope: "detail", content: { kind: "devices", data: { card } } })
  const initial: Snapshot = {
    platform: "mac", version: "test", build: 1, computer: "isolated", language: "zh-Hans", signedIn: true,
    preferences: [], busy: false, pages: ["devices"], sessions: [], sharing: { active: false, working: false, addresses: [] },
    devices: [{ id: "one", name: "Fixture", endpoint: card.endpoint, source: "saved", favorite: false, connectable: true, files: true }],
    document: { scope: "root", content: { kind: "launcher", data: {
      applications: true, appOnly: false, directTools: true, viewOnly: false, routes: [], handoff: [],
      lan: { adapters: [], busy: false, items: [] },
    } } },
  }
  const call = vi.fn(async (action: Action) => {
    if (action.kind === "refresh") return { ...initial, revision: 1 }
    if (action.kind === "inspect") return { ...initial, document: detail(card), revision: 2 }
    if (action.kind === "dismiss") return { ...initial, revision: 10 }
    return undefined
  })
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, presented: async () => {}, subscribe: async onUpdate => { push = onUpdate; return () => {} } }} />)
  const search = await screen.findByLabelText<HTMLInputElement>("搜索设备")
  await user.type(search, "Fix")
  await user.click(screen.getByRole("button", { name: /^Fixture/ }))
  const dialog = await screen.findByRole("dialog")
  return { user, call, search, dialog, update: (changes: Partial<DeviceCard>) => {
    act(() => push({ revision: 3, changes: [{ document: { value: detail({ ...card, ...changes }) } }] }))
  } }
}

it("opens a row in place, preserves search on back, protects unsaved edits and drops revoked thumbnails", async () => {
  const { user, call, search, dialog, update } = await mount({ thumbnail: "/9j/AA==" })
  const drawer = within(dialog)
  expect(drawer.getByRole("img").getAttribute("src")).toMatch(/^data:image\/jpeg/)
  expect(drawer.getByText("real timestamp fixture")).toBeTruthy()
  const field = drawer.getByLabelText<HTMLInputElement>("设备名称")
  await user.type(field, " modified")
  update({ thumbnail: "https://example.invalid", status: "Disconnected" })
  expect(field.value).toBe("Fixture modified")
  expect(drawer.queryByRole("img")).toBeNull()
  await user.keyboard("{Escape}")
  const cancel = await screen.findByRole("button", { name: "取消" })
  await user.click(cancel)
  expect(field.value).toBe("Fixture modified")
  expect(call).not.toHaveBeenCalledWith({ kind: "dismiss" })
  await user.click(drawer.getByLabelText("关闭详情"))
  await user.click(await screen.findByRole("button", { name: "放弃修改" }))
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  expect(screen.getByLabelText("搜索设备")).toBe(search)
  expect(search.value).toBe("Fix")
  expect(call.mock.calls.map(([action]) => action.kind)).toEqual(["refresh", "inspect", "dismiss"])
})

it("keeps view-only on an explicit relay and confirms credential deletion", async () => {
  const { user, call, dialog } = await mount({ routes: [{ id: "relay", name: "node", latency: "15 ms" }] })
  const drawer = within(dialog)
  await user.click(drawer.getByRole("switch", { name: "仅观看" }))
  await user.click(drawer.getByText("使用此线路"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "detail", operation: { kind: "deviceAction",
    data: { task: "connect", node: "relay", viewOnly: true, applicationOnly: false, secret: "" } } })
  await user.click(drawer.getByText("移除记录"))
  await user.click(await screen.findByRole("button", { name: "取消" }))
  expect(call).toHaveBeenCalledTimes(3)
})

it("keeps the address book version and pin attached to the intended target", async () => {
  const { user, call, dialog } = await mount({
    saved: false, book: { key: "generation1", title: "Address book", isGroup: false, exists: true,
      busy: false, draft: false, conflict: false, value: { name: "Old", tags: [], group: "", pinned: false },
      groups: [{ id: "group-a", name: "Team" }] },
  })
  const drawer = within(dialog)
  await user.type(drawer.getByLabelText("备注名称"), " name")
  await user.selectOptions(drawer.getByLabelText("分组"), "group-a")
  await user.type(drawer.getByLabelText(/标签/), "One{Enter}Two")
  await user.click(drawer.getByRole("switch", { name: "置顶" }))
  await user.click(drawer.getByText("保存资料"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "detail", operation: { kind: "editBook",
    data: { key: "generation1", edit: "save", value: { name: "Old name", group: "group-a", tags: ["One", "Two"], pinned: true } } } })
})
