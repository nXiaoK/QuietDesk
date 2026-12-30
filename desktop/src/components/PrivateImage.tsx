import { useEffect, useState } from "react"

// Redact immediately, before the host has a chance to respond to Blur. A
// missed event or a fast refocus must never resurrect an expired code.
export function useSensitive<T>(value: T) {
  const [hidden, hide] = useState(false)
  const present = !!value
  useEffect(() => {
    if (!present) { hide(false); return }
    const redact = () => hide(true)
    const visibility = () => { if (document.hidden) redact() }
    window.addEventListener("blur", redact)
    document.addEventListener("visibilitychange", visibility)
    return () => {
      window.removeEventListener("blur", redact)
      document.removeEventListener("visibilitychange", visibility)
    }
  }, [present])
  return hidden ? undefined : value
}

// The local controllers only produce bounded thumbnails and binary QR matrices.
// Never load a peer-supplied URL or markup into the workspace.
export function previewSource(image?: string | null) {
  const mime = image?.startsWith("/9j/") ? "image/jpeg" : image?.startsWith("iVBORw0KGgo") ? "image/png" : null
  const safe = !!mime && !!image && image.length <= 174764 && image.length % 4 === 0 && /^[A-Za-z0-9+/]+={0,2}$/.test(image)
  return safe ? "data:" + mime + ";base64," + image : null
}

export function Thumbnail({ image, label, empty }: { image?: string | null; label: string; empty?: string }) {
  const source = previewSource(useSensitive(image))
  if (!source && !empty) return null
  return <div className="mx-auto flex aspect-video max-w-[480px] items-center justify-center overflow-hidden rounded-lg bg-surface text-center">
    {source ? <img alt={label} className="private-thumbnail size-full bg-black object-contain" draggable={false} src={source} /> :
      <p className="hint max-w-64 p-4">{empty}</p>}
  </div>
}

export function QR({ bits, label }: { bits?: string | null; label: string }) {
  bits = useSensitive(bits)
  const size = Math.sqrt(bits?.length ?? 0)
  if (!bits || !Number.isInteger(size) || size < 21 || size > 185 || /[^01]/.test(bits)) return null
  const path = [...bits].map((bit, i) => bit === "1" ? "M" + i % size + " " + Math.floor(i / size) + "h1v1h-1Z" : "").join("")
  return <svg role="img" aria-label={label} className="private-qr mx-auto size-52 max-w-full rounded bg-white"
    shapeRendering="crispEdges" viewBox={"-4 -4 " + (size + 8) + " " + (size + 8)}><path d={path} fill="black" /></svg>
}
