// Package report reduces a Windows Application Error event to a local summary.
// Never include original event text or unrecognized module names in the result.
package report

import (
	"encoding/xml"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const MaxResults = 5

type Finding struct {
	Day       string `json:"utcDay"`
	Version   string `json:"version"`
	Module    string `json:"module"`
	Exception string `json:"exception"`
	Offset    string `json:"appOffset,omitempty"`
}

type Summary struct {
	Events  []Finding `json:"events"`
	Partial bool      `json:"partial"`
}

type event struct {
	XMLName xml.Name `xml:"Event"`
	System  struct {
		Channel  string
		EventID  int
		Provider struct {
			Name string `xml:"Name,attr"`
		}
		TimeCreated struct {
			SystemTime string `xml:"SystemTime,attr"`
		}
	}
	Data []struct {
		Name  string `xml:"Name,attr"`
		Value string `xml:",chardata"`
	} `xml:"EventData>Data"`
}

var versionPattern = regexp.MustCompile(`^[0-9]{1,5}(\.[0-9]{1,5}){2,3}$`)

func moduleGroup(s string) string {
	switch strings.ToLower(s) {
	case "quietdesk.exe":
		return "QuietDesk"
	case "ntdll.dll", "kernelbase.dll", "kernel32.dll", "ucrtbase.dll":
		return "runtime"
	case "dxgi.dll", "d3d11.dll", "d3d12.dll", "dcomp.dll", "dwmapi.dll", "d2d1.dll":
		return "graphics"
	case "mf.dll", "mfcore.dll", "mfplat.dll", "msmpeg2venc.dll", "msmpeg2vdec.dll":
		return "media"
	case "audioses.dll", "mmdevapi.dll":
		return "audio"
	case "user32.dll", "gdi32.dll", "gdi32full.dll", "win32u.dll", "comctl32.dll":
		return "window"
	default:
		return "other"
	}
}

func exceptionCode(s string) string {
	switch code := strings.TrimPrefix(strings.ToLower(s), "0x"); code {
	case "c0000005", "c00000fd", "c000001d", "c0000094", "c0000374", "c0000409", "c0000602", "e06d7363", "80000003", "40000015":
		return "0x" + code
	default:
		return "other"
	}
}

// Accept only the application crash provider. Older records use positional
// data. Never fall back to positions for partially named or ambiguous data.
func ParseEvent(raw string, now time.Time) (Finding, bool) {
	var e event
	if len(raw) > 512<<10 || xml.Unmarshal([]byte(raw), &e) != nil ||
		e.System.Channel != "Application" || e.System.Provider.Name != "Application Error" || e.System.EventID != 1000 {
		return Finding{}, false
	}
	t, err := time.Parse(time.RFC3339Nano, e.System.TimeCreated.SystemTime)
	if err != nil || t.After(now) || now.Sub(t) > 14*24*time.Hour {
		return Finding{}, false
	}
	fields := map[string]string{}
	for _, data := range e.Data {
		if data.Name == "" {
			continue
		}
		if _, ok := fields[data.Name]; ok {
			return Finding{}, false
		}
		fields[data.Name] = data.Value
	}
	if len(fields) == 0 && len(e.Data) >= 8 {
		fields["AppName"], fields["AppVersion"] = e.Data[0].Value, e.Data[1].Value
		fields["ModuleName"], fields["ExceptionCode"], fields["FaultingOffset"] = e.Data[3].Value, e.Data[6].Value, e.Data[7].Value
	}
	if !strings.EqualFold(fields["AppName"], "QuietDesk.exe") {
		return Finding{}, false
	}
	f := Finding{Day: t.UTC().Format(time.DateOnly), Version: "unknown", Module: moduleGroup(fields["ModuleName"]), Exception: exceptionCode(fields["ExceptionCode"])}
	if v := fields["AppVersion"]; versionPattern.MatchString(v) {
		f.Version = v
	}
	// Keep only a bounded relative offset in the application's own image.
	if f.Module == "QuietDesk" {
		rawOffset := strings.TrimPrefix(strings.ToLower(fields["FaultingOffset"]), "0x")
		if off, err := strconv.ParseUint(rawOffset, 16, 29); err == nil && off != 0 && len(rawOffset) <= 16 {
			f.Offset = fmt.Sprintf("0x%x", off)
		}
	}
	return f, true
}

func (s Summary) Message() string {
	var out strings.Builder
	if len(s.Events) == 0 && !s.Partial {
		return "最近 14 天没有找到 QuietDesk 应用崩溃事件。\n\nWindows 可能未记录这次退出，或记录已被清理。仅凭这个结果无法排除闪退。"
	}
	if len(s.Events) > 0 {
		out.WriteString("最近的应用错误（UTC 日期，最多 5 条）\n")
	}
	for _, f := range s.Events {
		fmt.Fprintf(&out, "\n%s  ·  %s  ·  %s  ·  %s", f.Day, f.Version, f.Module, f.Exception)
		if f.Offset != "" {
			fmt.Fprintf(&out, "  ·  +%s", f.Offset)
		}
	}
	if s.Partial {
		out.WriteString("\n有记录无法解析，结果可能不完整。")
	}
	out.WriteString("\n\n仅本地显示。模块分类表示错误发生的位置，仍需进一步核实原因。")
	return strings.TrimSpace(out.String())
}
