import type { FileBlock, FilePane, FileRead, FileRow, FileSide } from "./rpc"

export type Row = FileRow & { index: number }
export type Column = "name" | "size" | "modified" | "type"
export type DirectoryRead = (scope: string, query: FileRead) => Promise<FileBlock>

// Read each native generation once. Progress and unrelated workspace events
// never invalidate a directory or touch an in-progress selection.
export async function readListing(scope: string, side: FileSide, pane: Pick<FilePane, "count" | "id">,
  read: DirectoryRead, signal: AbortSignal, progress: (rows: Row[]) => void) {
  if (!Number.isInteger(pane.count) || pane.count < 0 || pane.count > 10_000) throw Error("invalid")
  const rows: Row[] = []
  while (!signal.aborted && rows.length < pane.count) {
    const offset = rows.length
    const block = await read(scope, { side, directory: pane.id, offset })
    if (signal.aborted) return
    if (block.directory !== pane.id || block.offset !== offset || !block.rows.length ||
        block.rows.length > 512 || rows.length + block.rows.length > pane.count) throw Error("stale")
    for (const row of block.rows) {
      if (!/^\d{1,20}$/.test(row.size)) throw Error("invalid")
      rows.push({ ...row, index: rows.length })
    }
    if (!offset || rows.length === pane.count || rows.length % 2048 === 0) progress(rows.slice())
  }
}

export function selectionMask(count: number, chosen: Iterable<number>) {
  if (!Number.isInteger(count) || count < 1 || count > 10_000) return
  const values = new Uint8Array(Math.ceil(count / 4))
  let any = false
  for (const id of chosen) {
    if (!Number.isInteger(id) || id < 0 || id >= count) return
    values[id >> 2] = values[id >> 2]! | (1 << (id & 3))
    any = true
  }
  if (any) return Array.from(values, x => x.toString(16)).join("")
}

const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" })
export function fileRows(rows: Row[], filter: string, sort: Column, asc: boolean) {
  const query = filter.trim().toLocaleLowerCase()
  const visible = rows.filter(item => !query || item.name.toLocaleLowerCase().includes(query))
  return visible.sort((a, b) => {
    const kind = Number(a.type === "file") - Number(b.type === "file")
    if (kind) return kind
    let value = 0
    if (sort === "type") value = collator.compare(a.label, b.label)
    if (sort === "modified") {
      if (a.modified == null || b.modified == null) {
        const missing = Number(a.modified == null) - Number(b.modified == null)
        if (missing) return missing
      } else value = a.modified - b.modified
    }
    if (sort === "size") {
      const first = BigInt(a.size), second = BigInt(b.size)
      value = first < second ? -1 : first > second ? 1 : 0
    }
    return (asc ? 1 : -1) * (value || collator.compare(a.name, b.name) || a.index - b.index)
  })
}

export function fileSize(value: string | bigint) {
  if (!/^\d{1,26}$/.test(String(value))) return "—"
  const n = BigInt(value)
  if (n < 1024n) return n + " B"
  const tier = n >= 1099511627776n ? 4 : n >= 1073741824n ? 3 : n >= 1048576n ? 2 : 1
  const scale = 1024n ** BigInt(tier)
  return Number((n * 10n + scale / 2n) / scale) / 10 + " " + ["B", "KB", "MB", "GB", "TB"][tier]
}
