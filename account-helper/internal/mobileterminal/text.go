package mobileterminal

import (
	"unicode"
	"unicode/utf8"
)

// Text-only PTY. Escape sequences (including OSC clipboard and hyperlinks)
// never become UI actions. Keep a bounded tail even without line breaks.
type transcript struct {
	lines     []rune
	pending   []byte
	escape    byte
	cr, dirty bool
}

func control(r rune) bool { return unicode.IsControl(r) || unicode.In(r, unicode.Cf) }

func (t *transcript) append(data []byte) {
	if len(t.pending) > 0 {
		data = append(t.pending, data...)
		t.pending = nil
	}
	for len(data) > 0 {
		if !utf8.FullRune(data) {
			t.pending = append(t.pending, data...)
			break
		}
		r, n := utf8.DecodeRune(data)
		data = data[n:]
		switch t.escape {
		case 1:
			switch r {
			case '[':
				t.escape = 2
			case ']', 'P', '^', '_', 'X':
				t.escape = 3
			default:
				t.escape = 0
			}
			continue
		case 2:
			if r >= 0x40 && r <= 0x7e {
				t.escape = 0
			}
			continue
		case 3, 4:
			if r == 7 || r == 0x9c || (t.escape == 4 && r == '\\') {
				t.escape = 0
			} else if r == 27 {
				t.escape = 4
			} else {
				t.escape = 3
			}
			continue
		}
		switch r {
		case 27:
			t.escape = 1
			continue
		case 0x9b:
			t.escape = 2
			continue
		case 0x9d, 0x90, 0x9e, 0x9f:
			t.escape = 3
			continue
		case '\r':
			t.cr = true
			continue
		case '\b':
			if len(t.lines) > 0 && t.lines[len(t.lines)-1] != '\n' {
				t.lines = t.lines[:len(t.lines)-1]
				t.dirty = true
			}
			continue
		case '\n', '\t':
		default:
			if control(r) {
				continue
			}
		}
		if t.cr && r != '\n' {
			for len(t.lines) > 0 && t.lines[len(t.lines)-1] != '\n' {
				t.lines = t.lines[:len(t.lines)-1]
			}
		}
		t.cr = false
		if len(t.lines) >= 16384 {
			t.lines = t.lines[:copy(t.lines, t.lines[4096:])]
		}
		t.lines = append(t.lines, r)
		t.dirty = true
	}
}

func (t *transcript) text() string {
	t.dirty = false
	return string(t.lines)
}
