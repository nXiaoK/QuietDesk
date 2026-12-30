import type { FileQueue, WallTile } from "./rpc"
import type { Device, Snapshot } from "./workspace"

export type Change =
  | { devices: { upsert: Device[]; remove: string[]; order?: string[] | null } }
  | { context: Pick<Snapshot, "signedIn" | "account" | "busy" | "pages"> }
  | { sessions: { value: Snapshot["sessions"] } }
  | { sharing: { value: Snapshot["sharing"] } }
  | { preferences: { value: Snapshot["preferences"] } }
  | { notice: { value?: Snapshot["notice"] } }
  | { shortcuts: { value?: Snapshot["shortcuts"] } }
  | { wallTiles: { scope: string; upsert: WallTile[] } }
  | { fileQueue: { scope: string; value: FileQueue } }
  | { document: { value?: Snapshot["document"] } }

export type Update = { revision: number; changes: Change[] }

function apply(state: Snapshot, change: Change): Snapshot {
  if ("devices" in change) {
    const { upsert, remove, order } = change.devices
    const rows = new Map(state.devices.map(row => [row.id, row]))
    for (const id of remove) rows.delete(id)
    for (const row of upsert) rows.set(row.id, row)
    const devices = order ? order.flatMap(id => rows.get(id) ?? []) : Array.from(rows.values())
    return { ...state, devices }
  }
  if ("context" in change) return { ...state, account: null, ...change.context }
  if ("sessions" in change) return { ...state, sessions: change.sessions.value }
  if ("sharing" in change) return { ...state, sharing: change.sharing.value }
  if ("preferences" in change) return { ...state, preferences: change.preferences.value }
  if ("shortcuts" in change) return { ...state, shortcuts: change.shortcuts.value }
  if ("notice" in change) return { ...state, notice: change.notice.value }
  if ("wallTiles" in change) {
    const doc = state.document
    if (doc?.scope !== change.wallTiles.scope || doc.content.kind !== "wall") return state
    const patches = new Map(change.wallTiles.upsert.map(item => [item.id, item]))
    const tiles = doc.content.data.tiles.map(item => patches.get(item.id) ?? item)
    return { ...state, document: { ...doc, content: { kind: "wall", data: { ...doc.content.data, tiles } } } }
  }
  if ("fileQueue" in change) {
    const doc = state.document
    if (doc?.scope !== change.fileQueue.scope || doc.content.kind !== "files") return state
    return { ...state, document: { ...doc, content: { kind: "files", data: { ...doc.content.data, queue: change.fileQueue.value } } } }
  }
  return { ...state, document: change.document.value }
}

// The command promise and event channel may complete in either order. Keep
// events until contiguous or superseded by a newer snapshot. Never replay an RPC.
export class WorkspaceStream {
  private current?: Snapshot
  private buffered = new Map<number, Update>()
  private overflow = false

  accept(message: Snapshot | Update): Snapshot | undefined {
    const old = this.current
    if ("changes" in message) {
      if (message.revision <= (old?.revision ?? 0)) return old
      if (this.buffered.size >= 32) {
        this.overflow = true
        this.buffered.clear()
      }
      this.buffered.set(message.revision, message)
    } else {
      if (message.revision != null && message.revision < (old?.revision ?? 0)) return old
      this.current = message
      this.overflow = false
      for (const key of this.buffered.keys()) if (key <= (message.revision ?? 0)) this.buffered.delete(key)
    }
    while (this.current) {
      const revision: number = (this.current.revision ?? 0) + 1
      const update = this.buffered.get(revision)
      if (!update) break
      this.current = { ...update.changes.reduce(apply, this.current), revision }
      this.buffered.delete(revision)
    }
    return this.current
  }

  get missing() {
    return this.overflow || this.buffered.size > 0
  }
}
