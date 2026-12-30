import { afterEach, describe, expect, it, vi } from "vitest"
import { cleanup, fireEvent, render, screen } from "@testing-library/react"
import { invoke } from "@tauri-apps/api/core"
import { HoldToTalk, boardPosition } from "@/components/SessionInput"

vi.mock("@tauri-apps/api/core", () => ({ isTauri: () => true, invoke: vi.fn(async () => {}) }))

afterEach(() => {
  cleanup()
  vi.clearAllMocks()
  vi.useRealTimers()
})

describe("live session input", () => {
  it("maps points within the displayed annotation layer only", () => {
    const bounds = new DOMRect(100, 60, 800, 400)
    expect(boardPosition(bounds, 100, 60)).toEqual({ x: 0, y: 0 })
    expect(boardPosition(bounds, 500, 160)).toEqual({ x: 5000, y: 2500 })
    expect(boardPosition(bounds, 900, 60)).toBeUndefined()
    expect(boardPosition(bounds, 100, 460)).toBeUndefined()
    expect(boardPosition(new DOMRect(), 0, 0)).toBeUndefined()
  })
  it("renews a held press only while focused on the current session", () => {
    vi.useFakeTimers()
    const view = render(<HoldToTalk label="按住说话" token="first" />)
    const target = screen.getByRole("button")
    fireEvent.keyDown(target, { key: " " })
    vi.advanceTimersByTime(500)
    expect(invoke).toHaveBeenCalledTimes(2)
    expect(invoke).toHaveBeenLastCalledWith("gesture", { token: "first", input: { kind: "press" } })
    view.rerender(<HoldToTalk label="按住说话" token="second" />)
    expect(invoke).toHaveBeenLastCalledWith("gesture", { token: "first", input: { kind: "release" } })
    fireEvent.keyDown(target, { key: "Enter" })
    fireEvent.blur(window)
    vi.advanceTimersByTime(2000)
    expect(invoke).toHaveBeenCalledTimes(5)
    expect(invoke).toHaveBeenLastCalledWith("gesture", { token: "second", input: { kind: "release" } })
    view.rerender(<HoldToTalk label="按住说话" token="second" disabled />)
    fireEvent.keyDown(target, { key: " " })
    expect(invoke).toHaveBeenCalledTimes(5)
  })
})
