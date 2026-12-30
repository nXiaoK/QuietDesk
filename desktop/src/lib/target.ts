import type { DialKind } from "./rpc"

export type Destination = { kind: DialKind; target: string; port: number }
export type InvalidTarget = "host" | "port" | "id" | "invitation"

export function portNumber(text: string) {
  return /^[0-9]{1,5}$/.test(text) && Number(text) >= 1 && Number(text) <= 65535 ? Number(text) : null
}

function ipv6(raw: string) {
  if (!/^[\da-f:.]+$/i.test(raw)) return false
  try { return new URL("http://[" + raw + "]").hostname.startsWith("[") }
  catch { return false }
}

function endpoint(text: string, requirePort: boolean): Destination | InvalidTarget {
  let address = text, port = requirePort ? "" : "5908"
  const v6 = /^\[([0-9a-f:.]+)\](?::(.*))?$/i.exec(text)
  if (v6) {
    address = v6[1]!
    port = v6[2] ?? port
    if (!ipv6(address)) return "host"
  } else if (text.indexOf(":") !== text.lastIndexOf(":")) {
    if (requirePort || !ipv6(text)) return "host"
  } else {
    const pos = text.indexOf(":")
    if (pos >= 0) { address = text.slice(0, pos); port = text.slice(pos + 1) }
    if (/^[\d.]+$/.test(address)) {
      const parts = address.split(".")
      if (parts.length !== 4 || parts.some(v => !/^(0|[1-9]\d{0,2})$/.test(v) || Number(v) > 255)) return "host"
    } else if (address.length > 253 || address.split(".").some(v => !/^[\p{L}\d](?:[\p{L}\p{M}\d-]{0,61}[\p{L}\d])?$/u.test(v))) return "host"
  }
  const number = portNumber(port)
  if (number == null) return "port"
  return { kind: "address", target: address, port: number }
}

// The native controller remains responsible for decoding and validating the
// pairing key. Never echo the credential or store it in a navigation target.
export function parseTarget(raw: string): Destination | InvalidTarget {
  const text = raw.trim()
  if (new TextEncoder().encode(text).length > 512 || /[\u0000-\u001f\u007f]/.test(text)) return "host"
  if (/^quietdesk:\/\//i.test(text)) {
    const parts = text.slice("quietdesk://".length).split("#")
    if (parts.length !== 2 || !parts[1]?.trim() || typeof endpoint(parts[0]!, true) === "string") return "invitation"
    return { kind: "invitation", target: text, port: 5908 }
  }
  if (/^qd:/i.test(text) || /^[0-9 -]+$/.test(text)) {
    const id = text.replace(/^qd:/i, "").replace(/[- ]/g, "")
    if (!/^[1-9]\d{8}$/.test(id)) return "id"
    return { kind: "deviceId", target: id, port: 5908 }
  }
  return endpoint(text, false)
}
