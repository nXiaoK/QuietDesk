import { expect, it, vi } from "vitest"
import { fileRows, fileSize, readListing, selectionMask, type Row } from "@/lib/file-rows"
import type { FileRead, FileRow } from "@/lib/rpc"

function item(i: number): FileRow {
  return { name: "Row " + i, type: "file", size: String(9007199254740992n + BigInt(i)), label: "File", transferable: true }
}

it("loads every row in a 10000 item directory, preserves native indexes and encodes compact selections", async () => {
  let rows: Row[] = []
  const read = vi.fn(async (_: string, { directory, offset }: FileRead) => ({
    directory, offset, rows: Array.from({ length: Math.min(512, 10000 - offset) }, (_, i) => item(offset + i)),
  }))
  await readListing("scope", "remote", { count: 10000, id: "dir" }, read, new AbortController().signal, data => { rows = data })
  expect(read).toHaveBeenCalledTimes(20)
  expect(fileRows(rows, "ROW 9999", "name", true).map(i => i.index)).toEqual([9999])
  expect(fileRows(rows, "", "size", false)[0]?.index).toBe(9999)
  expect(fileRows(rows, "", "size", true)[0]?.index).toBe(0)
  expect(rows[0]?.index).toBe(0)
  expect(selectionMask(10000, rows.map(r => r.index))).toBe("f".repeat(2500))
  expect(selectionMask(6, [2, 0, 5])).toBe("52")
  expect(selectionMask(6, [0, 6])).toBeUndefined()
  expect(selectionMask(6, [])).toBeUndefined()
  expect(fileSize("0")).toBe("0 B")
  expect(fileSize(1536n)).toBe("1.5 KB")
})

it("rejects mismatched blocks, does not follow a stale path, and discards a late directory", async () => {
  const update = vi.fn()
  const abort = new AbortController()
  for (const block of [
    { directory: "other", offset: 0, rows: [item(1)] }, { directory: "dir", offset: 0, rows: [] },
    { directory: "dir", offset: 1, rows: [item(1)] }, { directory: "dir", offset: 0, rows: [item(1), item(2)] },
  ]) await expect(readListing("scope", "local", { count: 1, id: "dir" }, async () => block, abort.signal, update)).rejects.toThrow("stale")
  await readListing("scope", "local", { count: 1, id: "dir" }, async () => {
    abort.abort()
    return { directory: "dir", offset: 0, rows: [item(1)] }
  }, abort.signal, update)
  expect(update).not.toHaveBeenCalled()
})
