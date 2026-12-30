// Read-only, user-initiated Windows crash review. This command shares neither
// storage nor an account connection with the QuietDesk desktop client.
package main

import (
	"encoding/json"
	"errors"
	"os"
	"runtime"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"

	"quietdesk/account/cmd/quietdesk-crash-review/internal/report"
)

const (
	evtQueryChannelPath      = 0x1
	evtQueryReverseDirection = 0x200
	evtRenderEventXML        = 1
	query                    = `*[System[Provider[@Name='Application Error'] and EventID=1000 and TimeCreated[timediff(@SystemTime) <= 1209600000]] and EventData[Data='QuietDesk.exe' or Data='quietdesk.exe' or Data='QUIETDESK.EXE']]`
)

var (
	wevtapi   = windows.NewLazySystemDLL("wevtapi.dll")
	evtQuery  = wevtapi.NewProc("EvtQuery")
	evtNext   = wevtapi.NewProc("EvtNext")
	evtRender = wevtapi.NewProc("EvtRender")
	evtClose  = wevtapi.NewProc("EvtClose")
)

func wide(s string) *uint16 {
	p, _ := windows.UTF16PtrFromString(s)
	return p
}

func render(handle uintptr, buf []uint16, now time.Time) (report.Finding, bool) {
	defer evtClose.Call(handle)
	var bytes, count uint32
	ok, _, _ := evtRender.Call(0, handle, evtRenderEventXML, uintptr(2*len(buf)), uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(&bytes)), uintptr(unsafe.Pointer(&count)))
	if ok == 0 || bytes < 2 || bytes%2 != 0 || int(bytes/2) > len(buf) {
		return report.Finding{}, false
	}
	return report.ParseEvent(windows.UTF16ToString(buf[:bytes/2]), now)
}

func review() (report.Summary, error) {
	// EvtQuery and all uses of its handle must run on the same OS thread.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	out := report.Summary{Events: []report.Finding{}}
	for _, proc := range []*windows.LazyProc{evtQuery, evtNext, evtRender, evtClose} {
		if err := proc.Find(); err != nil {
			return out, err
		}
	}
	h, _, err := evtQuery.Call(0, uintptr(unsafe.Pointer(wide("Application"))), uintptr(unsafe.Pointer(wide(query))), evtQueryChannelPath|evtQueryReverseDirection)
	if h == 0 {
		return out, err
	}
	defer evtClose.Call(h)
	now := time.Now()
	buf := make([]uint16, 128<<10)
	for n := 0; n < 32 && len(out.Events) < report.MaxResults; n++ {
		var handle uintptr
		var returned uint32
		ok, _, err := evtNext.Call(h, 1, uintptr(unsafe.Pointer(&handle)), 3000, 0, uintptr(unsafe.Pointer(&returned)))
		if ok == 0 {
			if errors.Is(err, windows.ERROR_NO_MORE_ITEMS) {
				break
			}
			return out, err
		}
		if returned != 1 || handle == 0 {
			return out, errors.New("unexpected event count")
		}
		if item, valid := render(handle, buf, now); valid {
			out.Events = append(out.Events, item)
		} else {
			out.Partial = true
		}
	}
	return out, nil
}

func dialog(text string, flags uint32) int32 {
	result, _ := windows.MessageBox(0, wide(text), wide("QuietDesk · 本地闪退检查"), flags)
	return result
}

func main() {
	const idYes = 6
	asJSON := len(os.Args) == 2 && os.Args[1] == "--json"
	if len(os.Args) > 1 && !asJSON {
		os.Exit(2)
	}
	if !asJSON {
		prompt := "检查这台电脑最近 14 天的 QuietDesk 崩溃记录？\n\n只查询 Windows 应用程序日志里 QuietDesk.exe 的应用错误。系统日志可能包含同一台电脑上其他用户的事件。\n\n仅显示最近 5 条的日期、版本、模块分类、异常代码和程序内偏移量。不上传、不写文件，不改变系统设置。"
		if dialog(prompt, windows.MB_YESNO|windows.MB_DEFBUTTON2|windows.MB_ICONINFORMATION) != idYes {
			return
		}
	}
	out, err := review()
	if err != nil {
		if asJSON {
			_ = json.NewEncoder(os.Stdout).Encode(map[string]string{"error": "eventLogUnavailable"})
		} else {
			dialog("无法读取 Windows 应用程序日志，未能完成检查。无需为此修改权限。", windows.MB_ICONWARNING)
		}
		os.Exit(1)
	}
	if asJSON {
		if json.NewEncoder(os.Stdout).Encode(out) != nil {
			os.Exit(1)
		}
	} else {
		dialog(out.Message(), windows.MB_ICONINFORMATION)
	}
}
