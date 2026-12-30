import type { Chord } from "./rpc"

// KeyboardEvent.code is physical. Do not turn an IME result, keyboard label
// or a browser's legacy keyCode into an Apple virtual key code.
const macKeys: Record<string, number> = {
  KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9,
  IntlBackslash: 10, KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17,
  Digit1: 18, Digit2: 19, Digit3: 20, Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24, Digit9: 25,
  Digit7: 26, Minus: 27, Digit8: 28, Digit0: 29, BracketRight: 30, KeyO: 31, KeyU: 32, BracketLeft: 33,
  KeyI: 34, KeyP: 35, Enter: 36, KeyL: 37, KeyJ: 38, Quote: 39, KeyK: 40, Semicolon: 41,
  Backslash: 42, Comma: 43, Slash: 44, KeyN: 45, KeyM: 46, Period: 47, Tab: 48, Space: 49, Backquote: 50,
  Backspace: 51, Escape: 53, F17: 64, NumpadDecimal: 65, NumpadMultiply: 67, NumpadAdd: 69,
  NumLock: 71, NumpadDivide: 75, NumpadEnter: 76, NumpadSubtract: 78, F18: 79, F19: 80, NumpadEqual: 81,
  Numpad0: 82, Numpad1: 83, Numpad2: 84, Numpad3: 85, Numpad4: 86, Numpad5: 87, Numpad6: 88,
  Numpad7: 89, F20: 90, Numpad8: 91, Numpad9: 92, IntlYen: 93, IntlRo: 94, NumpadComma: 95,
  F5: 96, F6: 97, F7: 98, F3: 99, F8: 100, F9: 101, Lang2: 102, F11: 103, Lang1: 104, F13: 105,
  F16: 106, F14: 107, F10: 109, F12: 111, F15: 113, Insert: 114, Home: 115, PageUp: 116,
  Delete: 117, F4: 118, End: 119, F2: 120, PageDown: 121, F1: 122, ArrowLeft: 123, ArrowRight: 124,
  ArrowDown: 125, ArrowUp: 126,
}
const vk: Record<string, number> = {
  Tab: 9, Enter: 13, NumpadEnter: 13, Escape: 27, Space: 32, PageUp: 33, PageDown: 34,
  End: 35, Home: 36, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, Insert: 45, Delete: 46,
}

export function record(event: KeyboardEvent, mac: boolean) {
  if (event.repeat || event.isComposing || /^(Meta|Shift|Control|Alt|CapsLock)/.test(event.code)) return
  const code = event.code
  const fn = /^F([1-9]|1[0-9]|20)$/.test(code)
  const name = code.replace(/^(Key|Digit)/, "")
  const key = mac ? macKeys[code] : /^(Key[A-Z]|Digit[0-9])$/.test(code) ? name.charCodeAt(0) :
    fn && Number(code.slice(1)) <= 12 ? 111 + Number(code.slice(1)) : vk[code]
  if (key == null || (!mac && event.metaKey) || (!fn && !event.ctrlKey && !event.altKey && !(mac && (event.metaKey || event.shiftKey)))) return null
  const chord: Chord = { key, ctrl: event.ctrlKey, alt: event.altKey, shift: event.shiftKey, meta: event.metaKey }
  const display = [chord.ctrl && "Ctrl", chord.alt && (mac ? "⌥" : "Alt"), chord.shift && "Shift", chord.meta && "⌘", name].filter(Boolean).join(" + ")
  return { chord, display }
}
