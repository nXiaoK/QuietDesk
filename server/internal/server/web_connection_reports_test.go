package server

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"quietdesk/account/wire"
)

func TestWebConnectionReports(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	root := phaseBrowser(f, phaseAccount(t, f, "diag-root", "superadmin"))
	admin := phaseBrowser(f, phaseAccount(t, f, "diag-admin", "admin"))
	owner := phaseAccount(t, f, "diag-user", "user")
	personal := phaseBrowser(f, owner)
	const path = "/admin/connection-reports"
	for _, suffix := range []string{"", "?format=csv", "?format=json", "?id=1", "?id=1&format=json"} {
		newBrowser(f).get(path+suffix, http.StatusSeeOther)
		personal.get(path+suffix, http.StatusForbidden)
	}
	if !strings.Contains(root.get(path, http.StatusOK).body, "没有匹配的记录") {
		t.Fatal("missing empty state")
	}
	c := f.device()
	c.Device.Platform = "macos"
	f.logIn(c, owner.Username)
	if _, err := f.db.Exec("UPDATE devices SET name=? WHERE uuid=?", "=device <tag>", c.Device.UUID); err != nil {
		t.Fatal(err)
	}
	zero := uint64(0)
	age := uint32(45)
	event := wire.ConnectionReport{Version: "0.7.129", Role: "viewer", StartedAt: f.clock().Unix(), Result: "ended", ControlRoute: "relay", DurationMS: 4500, FirstFrameMS: &zero,
		Media: []wire.MediaTransition{{AtMS: 800, Phase: 2, Path: 1, RelayedUDP: true, ConnectionID: 990}, {AtMS: 4200, Phase: 2, Path: 2, Cause: 15, PongAgeMS: &age, ConnectionID: 990}},
		Peers: []wire.PeerObservation{{AtMS: 2300, Reason: 11, PeerTrace: 770}}}
	for i := 1; i <= 70; i++ {
		event.ReportID = fmt.Sprintf("%032x", i)
		if i == 70 {
			event.Result = "interrupted"
			event.Reason = "network"
		}
		signed[wire.OKResponse](t, c, http.MethodPost, wire.ConnectionReportPath, event, http.StatusOK)
	}
	day := f.clock().UTC().Format("2006-01-02")
	query := "?trace=990&transport=mixed&account=diag-user&device=device&role=viewer&platform=macos&from=" + day + "&to=" + day + "&size=20"
	list := admin.get(path+query, http.StatusOK)
	for _, label := range []string{"共 70 条记录", "=device &lt;tag&gt;", "网络异常", "导出含日志的 JSON", "trace=990", "中继 UDP", "P2P", "TCP"} {
		if !strings.Contains(list.body, label) {
			t.Fatalf("missing list element %q", label)
		}
	}
	if strings.Contains(list.body, "<tag>") {
		t.Fatal("unsafe device name")
	}
	for _, suffix := range []string{"?trace=4", "?platform=ios", "?role=host", "?transport=noP2P", "?result=failed", "?device=unknown", "?account=other"} {
		if !strings.Contains(root.get(path+suffix, http.StatusOK).body, "没有匹配的记录") {
			t.Fatal("ignored filter", suffix)
		}
	}
	for _, suffix := range []string{"?trace=abc", "?format=text", "?transport=secret", "?id=-2", "?from=bad"} {
		admin.get(path+suffix, http.StatusBadRequest)
	}
	if !strings.Contains(root.get(path+"?trace=770&result=interrupted", http.StatusOK).body, "共 1 条记录") {
		t.Fatal("peer trace filter")
	}
	var id int64
	if err := f.db.QueryRow("SELECT max(id) FROM connection_reports").Scan(&id); err != nil {
		t.Fatal(err)
	}
	detail := "?id=" + strconv.FormatInt(id, 10)
	page := admin.get(path+detail, http.StatusOK)
	for _, text := range []string{"连接时间线", "直连已建立", "画面恢复超时", "距心跳 45 ms", "0 ms", "导出本次 JSON"} {
		if !strings.Contains(page.body, text) {
			t.Fatal("missing detail", text)
		}
	}
	if strings.Index(page.body, "直连已建立") > strings.Index(page.body, "画面恢复超时") {
		t.Fatal("wrong timeline order")
	}
	for _, test := range []struct {
		suffix string
		n      int
	}{{query + "&page=2&format=json", 70}, {detail + "&format=json", 1}, {"?result=failed&format=json", 0}} {
		download := admin.get(path+test.suffix, http.StatusOK)
		var reports []struct {
			Report wire.ConnectionReport `json:"report"`
		}
		if download.header.Get("Cache-Control") != "no-store" || !strings.Contains(download.header.Get("Content-Disposition"), "attachment;") ||
			json.Unmarshal([]byte(download.body), &reports) != nil || len(reports) != test.n || test.n > 0 && reports[0].Report.ReportID != event.ReportID {
			t.Fatal("invalid JSON", test.n)
		}
		if strings.Contains(download.body, c.Device.UUID) || strings.Contains(download.body, "signPub") {
			t.Fatal("private fields in JSON")
		}
	}
	download := root.get(path+query+"&format=csv", http.StatusOK)
	rows, err := csv.NewReader(strings.NewReader(strings.TrimPrefix(download.body, "\ufeff"))).ReadAll()
	if err != nil || len(rows) != 71 || rows[1][4] != "'=device <tag>" || rows[1][10] != "interrupted" {
		t.Fatal("CSV formula, rows or order", err)
	}
	var audits int
	if err = f.db.QueryRow("SELECT count(*) FROM audit WHERE action='admin.connection-reports.export'").Scan(&audits); err != nil || audits != 4 {
		t.Fatal("missing audit", err, audits)
	}
	if _, err = f.db.Exec("UPDATE connection_reports SET received_at=?", f.now.Load()-14*86400); err != nil {
		t.Fatal(err)
	}
	admin.get(path+detail, http.StatusNotFound)
	admin.get(path+detail+"&format=json", http.StatusNotFound)
}
