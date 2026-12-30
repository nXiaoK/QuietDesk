import { previewSource, useSensitive } from "./PrivateImage"
import type { DrawingPoint, DrawingState } from "@/lib/rpc"
import { useCallback, useEffect, useRef, useState, type PointerEvent } from "react"
import { invoke, isTauri } from "@tauri-apps/api/core"
import { Mic } from "lucide-react"
import { Button } from "@/components/ui/button"

type Position = { x: number; y: number }
type Input = { kind: "press" | "release" } | ({ kind: "point" } & Position) | ({ kind: "draw"; start: boolean } & Position)
type Props = { label: string; token: string }

function gesture(token: string, input: Input) {
  if (isTauri()) void invoke("gesture", { token, input }).catch(() => {})
}

export function HoldToTalk({ token, label, disabled }: Props & { disabled?: boolean }) {
  const [pressed, setPressed] = useState(false)
  const timer = useRef<number | undefined>(undefined)
  const release = useCallback(() => {
    if (timer.current == null) return
    window.clearInterval(timer.current)
    timer.current = undefined
    setPressed(false)
    gesture(token, { kind: "release" })
  }, [token])
  const press = () => {
    if (disabled || timer.current != null) return
    setPressed(true)
    gesture(token, { kind: "press" })
    timer.current = window.setInterval(() => gesture(token, { kind: "press" }), 450)
  }
  useEffect(() => {
    if (disabled) release()
    window.addEventListener("blur", release)
    document.addEventListener("visibilitychange", release)
    return () => {
      window.removeEventListener("blur", release)
      document.removeEventListener("visibilitychange", release)
      release()
    }
  }, [disabled, release])
  return <Button type="button" variant={pressed ? "default" : "outline"} disabled={disabled} aria-pressed={pressed}
    className="touch-none select-none" onPointerDown={event => {
      if (!event.isPrimary || event.button !== 0) return
      event.currentTarget.setPointerCapture(event.pointerId)
      press()
    }} onPointerUp={release} onPointerCancel={release} onLostPointerCapture={release} onBlur={release}
    onKeyDown={event => {
      if (event.key === " " || event.key === "Enter") {
        event.preventDefault()
        if (!event.repeat) press()
      }
    }} onKeyUp={event => { if (event.key === " " || event.key === "Enter") release() }}>
    <Mic />{label}
  </Button>
}

export function boardPosition(bounds: DOMRect, x: number, y: number): Position | undefined {
  if (bounds.width <= 0 || bounds.height <= 0 || x < bounds.left || y < bounds.top || x >= bounds.right || y >= bounds.bottom) return
  return { x: Math.round((x - bounds.left) * 10000 / bounds.width), y: Math.round((y - bounds.top) * 10000 / bounds.height) }
}

export function AnnotationBoard({ token, label, data: board }: Props & { data: DrawingState }) {
  const preview = previewSource(useSensitive(board.thumbnail))
  const pen = useRef<{ id: number; last?: number } | null>(null)
  const canvas = useRef<HTMLCanvasElement>(null)
  useEffect(() => {
    const frame = canvas.current
    const model = board
    const context = frame?.getContext("2d")
    if (!frame || !context || !model) return
    const redraw = () => {
      const { width, height } = frame.getBoundingClientRect()
      if (width <= 0 || height <= 0) return
      const scale = Math.min(3, window.devicePixelRatio || 1)
      frame.width = Math.round(width * scale)
      frame.height = Math.round(height * scale)
      context.scale(scale, scale)
      context.lineWidth = 2
      context.lineCap = "round"
      context.lineJoin = "round"
      const paint = (layer: DrawingPoint[][], color: string) => {
        context.strokeStyle = color
        for (const line of layer) {
          const first = line[0]
          if (!first) continue
          context.beginPath()
          context.moveTo(width * first.x / 10000, height * first.y / 10000)
          for (const { x, y } of line) context.lineTo(width * x / 10000, height * y / 10000)
          context.stroke()
        }
      }
      paint(model.local, "#67e8f9")
      paint(model.remote, "#fb923c")
      context.font = "13px system-ui"
      for (const pointer of model.pointers) {
        const x = width * pointer.x / 10000
        const y = height * pointer.y / 10000
        context.beginPath()
        context.arc(x, y, 4, 0, Math.PI * 2)
        context.fillStyle = "#5eead4"
        context.fill()
        context.fillStyle = "#fff"
        context.fillText(pointer.label, Math.min(x + 8, width * 0.55), Math.max(y, 16), width * 0.44)
      }
    }
    redraw()
    const observer = new ResizeObserver(redraw)
    observer.observe(frame)
    return () => observer.disconnect()
  }, [board])
  useEffect(() => { pen.current = null }, [token, board?.pointing, board?.width, board?.height])
  if (!preview || board.width <= 0 || board.height <= 0) return null
  const draw = (event: PointerEvent<HTMLCanvasElement>) => {
    const stroke = pen.current
    if (!stroke || stroke.id !== event.pointerId) return
    const point = boardPosition(event.currentTarget.getBoundingClientRect(), event.clientX, event.clientY)
    if (!point) { stroke.last = undefined; return }
    if (stroke.last != null && event.timeStamp - stroke.last < (board.pointing ? 62 : 19)) return
    gesture(token, board.pointing ? { kind: "point", ...point } : { kind: "draw", ...point, start: stroke.last == null })
    stroke.last = event.timeStamp
  }
  const stop = () => { pen.current = null }
  return <div className="private-thumbnail relative mx-auto w-full overflow-hidden rounded-lg"
    style={{ aspectRatio: board.width / board.height, maxWidth: 420 * board.width / board.height }}>
    <img className="pointer-events-none absolute inset-0 size-full" alt="" draggable={false} src={preview} />
    <canvas aria-label={label} ref={canvas} className="absolute inset-0 size-full cursor-crosshair touch-none"
    onPointerDown={event => {
      if (!event.isPrimary || event.button !== 0) return
      event.currentTarget.setPointerCapture(event.pointerId)
      pen.current = { id: event.pointerId }
      draw(event)
    }}
    onPointerMove={draw} onPointerUp={stop} onPointerCancel={stop} onLostPointerCapture={stop} />
  </div>
}
