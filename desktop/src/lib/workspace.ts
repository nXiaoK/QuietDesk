import type { Document, FileRead, FileBlock, Operation, VisitPrompt } from "./rpc"
import type { Update } from "./events"
import { Channel, invoke, isTauri } from "@tauri-apps/api/core"

export type Page = "devices" | "newConnection" | "byId" | "sharing" | "relay"
  | "mappings" | "benchmark" | "account" | "files" | "settings" | "permissions" | "updates" | "history" | "lines" | "proxy"
  | "access" | "identity" | "quality" | "wall" | "assistance"
export type Preference = "autoReconnect" | "mediaTcpOnly" | "defaultViewOnly" | "diagnostics"
  | "networkHud" | "clipboard" | "systemShortcuts" | "capsLock"
export type Device = {
  id: string
  name: string
  endpoint: string
  platform?: string | null
  source: "saved" | "account"
  online?: boolean | null
  favorite: boolean
  connectable: boolean
  files: boolean
  keywords?: string[]
}
export type Snapshot = {
  revision?: number
  platform: "mac" | "windows" | "linux"
  language: string
  version: string
  build: number
  computer: string
  account?: string | null
  signedIn: boolean
  devices: Device[]
  sessions: { id: string; title: string; status?: string | null }[]
  sharing: {
    active: boolean
    working: boolean
    port?: number | null
    addresses: string[]
    capture?: boolean | null
    control?: boolean | null
    viewers?: string[]
    prompt?: VisitPrompt | null
  }
  preferences: { key: Preference; value: boolean; effective?: boolean | null }[]
  pages: Page[]
  busy: boolean
  shortcuts?: { cycle: string; connect: string; files: string; talkSession?: string } | null
  notice?: { id: string; source: string; text: string } | null
  document?: Document | null
}
export type Navigation = { page: Page; id?: string }

export type Action =
  | { kind: "answerNavigation"; id: string; accept: boolean }
  | { kind: "refresh" }
  | { kind: "connect"; id: string; viewOnly: boolean }
  | { kind: "moveSaved"; id: string; target: string; after: boolean }
  | { kind: "inspect" | "transfer" | "focusSession" | "endSession" | "dismissNotice"; id: string }
  | { kind: "open"; page: Page }
  | { kind: "dismiss" }
  | { kind: "command"; scope: string; operation: Operation }
  | { kind: "setPreference"; key: Preference; value: boolean }

export interface Host {
  readDirectory?: (scope: string, query: FileRead) => Promise<FileBlock>
  call: (action: Action) => Promise<Snapshot | Update | undefined>
  subscribe?: (receive: (event: Update) => void, allowClose: () => Promise<boolean>, navigate: (page: Navigation) => void) => Promise<() => void>
  presented: () => Promise<void>
  talk?: (session: string | null) => Promise<void>
}

export const desktop: Host = {
  async subscribe(receive, allowClose, navigate) {
    if (!isTauri()) throw "browser"
    const updates = new Channel<Update>()
    updates.onmessage = receive
    const navigation = new Channel<Navigation>()
    navigation.onmessage = navigate
    const closing = new Channel<number>()
    let live = true
    closing.onmessage = id => {
      void allowClose().catch(() => false).then(accept => invoke("answer_close", { id, accept: live && accept })).catch(() => {})
    }
    await invoke("subscribe", { updates, closing, navigation })
    return () => { live = false; updates.onmessage = () => {}; closing.onmessage = () => {}; navigation.onmessage = () => {} }
  },
  async readDirectory(scope, data) {
    if (!isTauri()) throw "browser"
    const action: Action = { kind: "command", scope, operation: { kind: "readDirectory", data } }
    const result = await invoke<{ rows: FileBlock }>("workspace", { action })
    return result.rows
  },
  async call(action) {
    if (!isTauri()) throw "browser"
    const result = await invoke<{ state?: Snapshot; update?: Update }>("workspace", { action })
    return result.state ?? result.update ?? undefined
  },
  presented: () => invoke("presented"),
  talk: session => invoke("talk", { session }),
}

export function filterDevices(devices: Device[], query: string, group: "all" | "saved" | "account" | "favorite") {
  const term = query.trim().toLocaleLowerCase()
  return devices.filter(device =>
    (group === "all" || (group === "favorite" ? device.favorite : device.source === group)) &&
    [device.name, device.endpoint, device.platform, ...device.keywords ?? []].some(part => part?.toLocaleLowerCase().includes(term))
  )
}

const windowsKeys: Record<string, string> = {
  Escape: "Esc", " ": "Space", PageUp: "PgUp", PageDown: "PgDn",
  ArrowLeft: "Left", ArrowRight: "Right", ArrowUp: "Up", ArrowDown: "Down",
  Insert: "Ins", Delete: "Del",
}

export function matchesShortcut(event: KeyboardEvent, shortcut: string) {
  const parts = shortcut.toLowerCase().split("+").map(part => part.trim())
  const key = parts.pop()
  const actual = /^Digit[0-9]$/.test(event.code) ? event.code.slice(-1) : windowsKeys[event.key] ?? event.key
  return !event.metaKey && !event.repeat && !event.isComposing &&
    event.altKey === parts.includes("alt") && event.ctrlKey === parts.includes("ctrl") &&
    event.shiftKey === parts.includes("shift") && actual.toLowerCase() === key
}
