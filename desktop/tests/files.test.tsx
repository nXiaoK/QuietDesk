import { afterEach, expect, it, vi } from "vitest"
import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { App } from "@/App"
import type { Action, Snapshot } from "@/lib/workspace"
import type { FileCenter, FilePane, FileRead, FileRow, FileQueue } from "@/lib/rpc"
import type { Update } from "@/lib/events"

afterEach(cleanup)
vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} })
const file = (name: string, size: string): FileRow => ({ name, size, type: "file", label: "TXT", modified: 1700000000, transferable: true })
const pane = (id: string, count: number): FilePane => ({ id, count, path: "/" + id, busy: false, truncated: false,
  up: true, back: false, refresh: true, create: true, pick: false, receive: true, locations: [] })
const queue = (done: number): FileQueue => ({ count: 1, offset: 0, tasks: [
  { id: "task", name: "movie", upload: true, progress: "transferring", total: "500", transferred: String(done), steps: ["pause", "cancel"] },
] })

async function mount(platform: Snapshot["platform"] = "mac", count = 2, modify?: (data: FileCenter) => void) {
  const data: FileCenter = {
    session: { id: "job", title: "Home", ready: true, distribution: false, status: "Connected", allowBatch: true,
      local: pane("source", count), remote: pane("destination", 2), price: { platform: false, available: "1073741824", threshold: "524288000" } },
    targets: [], sessions: [], approvals: [], history: [], historyCount: 0, historyOffset: 0,
    queue: queue(32), actions: ["center"], busy: false,
  }
  modify?.(data)
  const initial: Snapshot = {
    revision: 1, platform, version: "test", build: 1, computer: "fixture", language: "zh-Hans", signedIn: true,
    preferences: [], busy: false, pages: ["files", "devices"], sessions: [],
    sharing: { active: false, working: false, addresses: [] }, devices: [],
    document: { scope: "session", content: { kind: "files", data } },
  }
  const sheets = { local: count === 2 ? [file("notes.txt", "200"), file("draft.txt", "10")] :
    Array.from({ length: count }, (_, i) => file("record-" + i, String(i + 1))),
    remote: [{ name: "文档", type: "directory" as const, size: "0", transferable: true, label: "Folder" }, file("copy.txt", "1024")] }
  const read = vi.fn(async (_scope: string, { side, directory, offset }: FileRead) =>
    ({ directory, offset, rows: sheets[side].slice(offset, offset + 512) }))
  let publish!: (event: Update) => void
  const call = vi.fn(async (action: Action) => action.kind === "refresh" ? initial : undefined)
  const user = userEvent.setup({ writeToClipboard: false })
  render(<App host={{ call, readDirectory: read, presented: async () => {}, subscribe: async cb => { publish = cb; return () => {} } }} />)
  if (data.session) {
    await screen.findByText("copy.txt")
    await waitFor(() => expect(read).toHaveBeenCalledTimes(Math.ceil(count / 512) + 1))
  } else await screen.findByText("打开文件传输")
  return { user, call, read, push: (revision: number, value: FileQueue, scope = "session") =>
    act(() => publish({ revision, changes: [{ fileQueue: { scope, value } }] })) }
}

it.each(["mac", "windows", "linux"] as const)("sorts all rows and never sends names or paths from %s", async platform => {
  const { user, call } = await mount(platform)
  const list = within(screen.getByRole("table", { name: "本机 文件" }))
  await user.click(list.getByRole("button", { name: "大小" }))
  expect(list.getAllByRole("row")[1]!.textContent).toContain("draft.txt")
  await user.click(list.getByRole("button", { name: "大小" }))
  expect(list.getAllByRole("row")[1]!.textContent).toContain("notes.txt")
  await user.click(screen.getByText("文档"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "browseFiles",
    data: { side: "remote", directory: "destination", action: "enter", index: 0 } } })
  await user.click(screen.getByText("copy.txt"))
  await user.click(screen.getByRole("button", { name: /下载 · 1/ }))
  const dialog = screen.getByRole("dialog")
  expect(dialog.textContent).toContain("/source")
  expect(dialog.textContent).toContain("1∶1")
  await user.click(within(dialog).getByRole("button", { name: "下载" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "transferItems",
    data: { side: "remote", directory: "destination", destination: "source", selection: "2" } } })
})

it("requires a fresh internal drag ticket and confirms the current target before queuing", async () => {
  const { user, call } = await mount()
  const origin = screen.getByText("notes.txt")
  const target = screen.getByRole("region", { name: "远端" })
  await user.click(origin)
  await user.click(screen.getByText("draft.txt"))
  let ticket = ""
  const dataTransfer = { setData: (_type: string, id: string) => { ticket = id }, getData: () => ticket }
  fireEvent.drop(target, { dataTransfer })
  expect(screen.queryByRole("dialog")).toBeNull()
  fireEvent.dragStart(origin, { dataTransfer })
  expect(ticket).toMatch(/^[\da-f-]{36}$/)
  fireEvent.dragOver(target, { dataTransfer })
  fireEvent.drop(target, { dataTransfer })
  expect(call).toHaveBeenCalledTimes(1)
  const dialog = screen.getByRole("dialog")
  expect(dialog.textContent).toContain("/destination")
  await user.click(within(dialog).getByText("上传"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "transferItems",
    data: { side: "local", directory: "source", destination: "destination", selection: "3" } } })
  fireEvent.drop(target, { dataTransfer })
  expect(screen.queryByRole("dialog")).toBeNull()
})

it("renders a small window, filters item 9999 and retains the panes during Windows queue updates", async () => {
  const { user, call, push, read } = await mount("windows", 10000)
  const grid = screen.getByRole("table", { name: "本机 文件" })
  expect(within(grid).getAllByRole("row").length).toBeLessThan(50)
  const search = screen.getByLabelText("本机 筛选全部项目")
  fireEvent.change(search, { target: { value: "record-9999" } })
  await user.click(await screen.findByText("record-9999"))
  fireEvent.scroll(grid, { target: { scrollTop: 27 } })
  push(2, queue(180))
  expect(screen.getByRole("progressbar", { name: "movie" }).getAttribute("value")).toBe("180")
  expect(screen.getByLabelText("本机 筛选全部项目")).toBe(search)
  expect(screen.getByRole("table", { name: "本机 文件" })).toBe(grid)
  expect(grid.scrollTop).toBe(27)
  expect(screen.getByLabelText<HTMLInputElement>("选择 record-9999").checked).toBe(true)
  expect(read).toHaveBeenCalledTimes(21)
  push(3, queue(500), "other")
  expect(screen.getByRole("progressbar", { name: "movie" }).getAttribute("value")).toBe("180")
  await user.click(screen.getByText("暂停"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "fileTask", data: { id: "task", step: "pause" } } })
  await user.keyboard("{Escape}")
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "fileAction", data: { step: "center" } } })
})

it("requires confirmation for native OS drops and sends only the grant and folder generation", async () => {
  const { user, call } = await mount("mac", 2, data => { data.session!.drop = { id: "grant", names: ["one.txt"], local: true, remote: true } })
  await user.click(screen.getByText("上传到远端目录"))
  const prompt = screen.getByRole("dialog")
  expect(prompt.textContent).toContain("one.txt")
  expect(prompt.textContent).toContain("/destination")
  expect(call).toHaveBeenCalledTimes(1)
  await user.click(within(prompt).getByText("确认"))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: { kind: "dropFiles",
    data: { id: "grant", side: "remote", directory: "destination" } } })
})

it("keeps live progress visible and preserves selection when collapsing the transfer queue", async () => {
  const { user, push } = await mount()
  await user.click(await screen.findByText("notes.txt"))
  const toggle = screen.getByRole("button", { name: /传输队列/ })
  await user.click(toggle)
  expect(toggle.getAttribute("aria-expanded")).toBe("false")
  expect(screen.queryByText("暂停")).toBeNull()
  push(2, queue(220))
  expect(screen.getByRole("progressbar", { name: "movie" }).getAttribute("value")).toBe("220")
  await user.click(toggle)
  expect(screen.getByLabelText<HTMLInputElement>("选择 notes.txt").checked).toBe(true)
  expect(screen.getByText("暂停")).toBeTruthy()
})

it("only allows a native folder for the current Linux share and confirms its exact scope", async () => {
  const { user, call } = await mount("linux", 2, data => {
    data.session = null
    data.actions = []
    data.service = { enabled: false, limited: true, accepting: false, folder: "/fixture/共享", status: "已关闭" }
  })
  await user.click(screen.getByText(/本机文件服务 ·/))
  expect(screen.queryByText("用户目录与磁盘")).toBeNull()
  expect(screen.queryByText("桌面共享关闭时仍接收")).toBeNull()
  await user.click(screen.getByRole("switch", { name: "允许配对设备独立传输" }))
  await user.click(screen.getByRole("button", { name: "保存设置" }))
  expect(within(screen.getByRole("dialog")).getByText(/读写.*fixture/)).toBeTruthy()
  await user.click(screen.getByRole("button", { name: "确认" }))
  expect(call).toHaveBeenLastCalledWith({ kind: "command", scope: "session", operation: {
    kind: "fileService", data: { enabled: true, limited: true, accepting: false },
  } })
})
