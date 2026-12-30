import type { PlazaEntry } from "./rpc"

// Keep counters as decimal strings at the boundary. Even a large balance
// must not lose a byte when a user edits an unrelated preference.
export function trafficSize(value: string | number | bigint) {
  const text = String(value)
  if (!/^\d{1,24}$/.test(text)) return "—"
  const count = BigInt(text)
  const gb = count >= 1073741824n
  const scale = gb ? 1073741824n : 1048576n
  const hundredths = (count * 100n + scale / 2n) / scale
  if (count && !hundredths) return "<0.01 MB"
  return (Number(hundredths) / 100).toLocaleString("en-US", { maximumFractionDigits: 2 }) + (gb ? " GB" : " MB")
}

export function thresholdBytes(value: string, unit: string) {
  if (!/^\d{1,7}(?:\.\d{1,6})?$/.test(value) || !["MB", "GB"].includes(unit)) return
  const [whole, part = ""] = value.split(".")
  const numbers = BigInt(whole + part.padEnd(6, "0"))
  const bytes = (numbers * (unit === "GB" ? 1073741824n : 1048576n) + 500000n) / 1000000n
  if (bytes > 0 && bytes <= 1099511627776n) return String(bytes)
}

export function thresholdText(value: string) {
  const unit = Number(value) % 1073741824 === 0 ? "GB" : "MB"
  const size = Number(value) / (unit === "GB" ? 1073741824 : 1048576)
  return { amount: String(Number(size.toFixed(6))), unit }
}

export function filterPlaza(list: PlazaEntry[], region: string, limit: number, load: number, uptime: number, by: string) {
  const matches = list.filter(item => (!region || item.region === region)
    && (!limit || (item.rttUs != null && item.rttUs <= limit * 1000))
    && (!load || (item.load != null && item.load <= load * 10))
    && (!uptime || (item.uptime7 != null && item.uptime7 >= uptime * 10)))
  return matches.sort((a, b) => by === "rtt" ? (a.rttUs ?? Infinity) - (b.rttUs ?? Infinity) :
    by === "load" ? (a.load ?? Infinity) - (b.load ?? Infinity) :
    by === "uptime" ? (b.uptime30 ?? -1) - (a.uptime30 ?? -1) : Number(b.favorite) - Number(a.favorite))
}

export function percent(value: number | null | undefined) {
  return value == null ? "—" : (value / 10).toFixed(1) + "%"
}
