package server

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"html"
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
	age, ageAfter, videoAge := uint32(45), uint32(6), uint32(813)
	event := wire.ConnectionReport{Version: "0.7.129", Role: "viewer", Entry: "id", StartedAt: f.clock().Unix(), Result: "ended", ControlRoute: "relay", MediaRoute: "relayTCP", DurationMS: 4500, FirstFrameMS: &zero,
		ConnectionPicture: wire.ConnectionPicture{Codec: "hevc", Chroma: "yuv420", Width: 2560, Height: 1440, FPS: 30, VideoKbps: 3000},
		Media: []wire.MediaTransition{
			{AtMS: 800, Phase: 2, Path: 1, RelayedUDP: true, ConnectionID: 990},
			{AtMS: 3970, Phase: 1, Path: 2, Cause: 15, PongAgeMS: &age, VideoAgeMS: &videoAge, ConnectionID: 990,
				Picture: &wire.ConnectionPicture{Codec: "hevc", Chroma: "yuv444", Width: 3200, Height: 1800, FPS: 30, VideoKbps: 15000}},
			{AtMS: 4200, Phase: 2, Path: 2, Cause: 15, PongAgeMS: &ageAfter, ConnectionID: 990},
		},
		Peers: []wire.PeerObservation{{AtMS: 2300, Reason: 11, PeerTrace: 770}, {AtMS: 4400, Reason: 15, PeerTrace: 770}}}
	for i := 1; i <= 70; i++ {
		event.ReportID = fmt.Sprintf("%032x", i)
		if i == 70 {
			event.Result = "interrupted"
			event.Peers = append(event.Peers, wire.PeerObservation{AtMS: 3950, Reason: 16, StatusOnly: true, PeerTrace: 770})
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
	if !strings.Contains(root.get(path+"?trace=770&result=interrupted&transport=videoProbeFailed", http.StatusOK).body, "共 1 条记录") {
		t.Fatal("peer trace filter")
	}
	if !strings.Contains(admin.get(path+"?transport=relayReplyMissing", http.StatusOK).body, "共 1 条记录") {
		t.Fatal("missing relay evidence filter used a different observation")
	}
	var id int64
	if err := f.db.QueryRow("SELECT max(id) FROM connection_reports").Scan(&id); err != nil {
		t.Fatal(err)
	}
	detail := "?id=" + strconv.FormatInt(id, 10)
	page := admin.get(path+detail, http.StatusOK)
	if !strings.Contains(page.body, "恢复时近 3 秒未收到有效的中继探测应答") || !strings.Contains(page.body, "3950 ms") {
		t.Fatal("missing relay evidence in detail")
	}
	for _, text := range []string{"连接时间线", "直连已建立", "P2P 视频大小的数据包未通过验证", "画面恢复超时", "距心跳 45 ms", "0 ms", "导出本次 JSON", "连接入口", "设备 ID", "最后上报的视频路径", "中继 TCP", "最后确认的关键帧路径", "最近一次 P2P 视频包验证失败", "4400 ms"} {
		if !strings.Contains(page.body, text) {
			t.Fatal("missing detail", text)
		}
	}
	const original = "3200 × 1800 · HEVC 4:4:4 · 30 fps · 15000 kbps"
	if !strings.Contains(page.body, "事发时 "+original) || !strings.Contains(page.body, "2560 × 1440 · HEVC 4:2:0 · 30 fps · 3000 kbps") {
		t.Fatal("missing picture before or after adaptation")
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
	if fields := rows[1]; strings.Join(fields[34:38], ",") != "TCP,4200,,4400" {
		t.Fatal("missing frame confirmation or probe failure")
	}
	if len(rows[0]) != len(rows[1]) || rows[1][38] != "yuv420" || rows[1][39] != original {
		t.Fatal("incorrect chroma or disruption picture in CSV")
	}
	if fields := rows[1]; strings.Join(fields[40:44], ",") != "3970,画面恢复超时,45,813" {
		t.Fatal("missing failure time or wrong event metrics")
	}
	if len(rows[0]) != 46 || rows[1][45] != "3950" || rows[2][45] != "" {
		t.Fatal("unavailable relay evidence omitted or attributed to a different report")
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

func TestRelayUDPSelectionNeedsKeyframeConfirmation(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	admin := phaseBrowser(f, phaseAccount(t, f, "path-admin", "admin"))
	c := f.device()
	owner := phaseAccount(t, f, "path-user", "user")
	f.logIn(c, owner.Username)
	const path = "/admin/connection-reports"
	r := wire.ConnectionReport{ReportID: strings.Repeat("b", 32), Version: "0.7.129", Role: "viewer", Result: "connected", StartedAt: f.clock().Unix(), DurationMS: 5000, ControlRoute: "relay", MediaRoute: "relayUDP",
		Media: []wire.MediaTransition{
			{AtMS: 100, Phase: 2, Path: 1, ConnectionID: 51, RelayedUDP: true, DirectPeer: true},
			{AtMS: 3000, Phase: 7, Path: 1, ConnectionID: 51, RelayedUDP: true},
			{AtMS: 3010, Phase: 1, Path: 1, ConnectionID: 51, RelayedUDP: true, Cause: 15},
		}}
	send := func() { signed[wire.OKResponse](t, c, http.MethodPost, wire.ConnectionReportPath, r, http.StatusOK) }
	send()
	if !strings.Contains(admin.get(path+"?transport=relayUDP", http.StatusOK).body, "没有匹配的记录") {
		t.Fatal("outer change counted as usable relay video")
	}
	var id int64
	if err := f.db.QueryRow("SELECT id FROM connection_reports").Scan(&id); err != nil {
		t.Fatal(err)
	}
	detail := path + "?id=" + strconv.FormatInt(id, 10)
	for _, s := range []string{"尚无该路径的关键帧确认", "尚未收到结束记录", "最后确认的关键帧路径", "之后的 UDP 路径变化", "不能单凭路径变化确认画面送达"} {
		if !strings.Contains(admin.get(detail, http.StatusOK).body, s) {
			t.Fatal("missing uncertainty", s)
		}
	}
	r.Result = "ended"
	r.MediaRoute = "relayTCP"
	r.Media = append(r.Media, wire.MediaTransition{AtMS: 3520, Phase: 2, Path: 2, ConnectionID: 51})
	send()
	// An old successful update after completion must not change the outcome.
	r.Result = "connected"
	r.MediaRoute = "relayUDP"
	r.Media[2].Phase = 2
	send()
	url := path + "?transport=relayUnconfirmed"
	rows, err := csv.NewReader(strings.NewReader(strings.TrimPrefix(admin.get(url+"&format=csv", http.StatusOK).body, "\ufeff"))).ReadAll()
	if err != nil || len(rows) != 2 || rows[1][16] != "false" || rows[1][33] != "true" {
		t.Fatal("unconfirmed relay CSV", err)
	}
	var reports []struct{ P2P, RelayUDP, RelayUDPAttempted, TCP bool }
	if err = json.Unmarshal([]byte(admin.get(url+"&format=json", http.StatusOK).body), &reports); err != nil || len(reports) != 1 || !reports[0].P2P || !reports[0].RelayUDPAttempted || reports[0].RelayUDP || !reports[0].TCP {
		t.Fatal("unconfirmed relay JSON", err)
	}
	r.ReportID = strings.Repeat("c", 32)
	send()
	// Later truncation must preserve the committed path in the summary.
	r.Media = nil
	r.Result = "ended"
	r.MediaRoute = "relayTCP"
	send()
	if !strings.Contains(admin.get(path+"?transport=relayUDP", http.StatusOK).body, "共 1 条记录") {
		t.Fatal("lost committed relay")
	}
}

func TestWebOrderedP2PPaths(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	admin := phaseBrowser(f, phaseAccount(t, f, "ordered-admin", "admin"))
	c := f.device()
	f.logIn(c, phaseAccount(t, f, "ordered-user", "user").Username)
	send := func(n int, media ...wire.MediaTransition) {
		item := wire.ConnectionReport{ReportID: fmt.Sprintf("%032x", n), Version: "1.0.0", Role: "viewer", Result: "ended",
			StartedAt: f.clock().Unix(), DurationMS: 4000, Media: media}
		signed[wire.OKResponse](t, c, http.MethodPost, wire.ConnectionReportPath, item, http.StatusOK)
	}
	p := wire.MediaTransition{AtMS: 1500, Phase: 7, Path: 1, ConnectionID: 6, RelayedUDP: true, DirectPeer: true}
	node := wire.MediaTransition{AtMS: 2000, Phase: 2, Path: 1, ConnectionID: 6, RelayedUDP: true}
	tcp := wire.MediaTransition{AtMS: 2600, Phase: 2, Path: 3, ConnectionID: 6}
	send(1, node, p) // arrival order is not necessarily timestamp order
	send(2, p, tcp)
	send(3, p, node, tcp)
	p.AtMS = 3000
	send(4, node, tcp, p) // TCP to P2P upgrade
	p.AtMS = 1000
	p.ConnectionID++
	send(5, p, node, tcp) // separate media connections in one report
	p.ConnectionID--
	node.Phase, tcp.Phase = 1, 1
	send(6, p, node, tcp) // attempts, no confirmed fallback
	if page := admin.get("/admin/connection-reports?transport=videoProbeFailed", http.StatusOK).body; !strings.Contains(page, "没有匹配的记录") {
		t.Fatal("ordinary fallback counted as a failed full-sized video probe")
	}
	for transport, last := range map[string]string{"p2pThenTCP": "2", "p2pThenRelayUDP": "1"} {
		path := "/admin/connection-reports?transport=" + transport
		var got []struct{ Report wire.ConnectionReport }
		if err := json.Unmarshal([]byte(admin.get(path+"&format=json", http.StatusOK).body), &got); err != nil ||
			len(got) != 2 || !strings.HasSuffix(got[0].Report.ReportID, "3") || !strings.HasSuffix(got[1].Report.ReportID, last) {
			t.Fatalf("%s wrong order or path, got %d rows, error %v", transport, len(got), err)
		}
		if page := admin.get(path, http.StatusOK).body; !strings.Contains(page, "共 2 条记录") || !strings.Contains(page, "同一媒体跟踪号") {
			t.Fatal("list/filter mismatch", transport)
		}
	}
}

func TestWebP2PToTCPAccountsOnlyForInterveningRelayVideo(t *testing.T) {
	f := newFixture(t, false)
	f.now.Store(time.Now().Unix())
	admin := phaseBrowser(f, phaseAccount(t, f, "fallback-admin", "admin"))
	c := f.device()
	f.logIn(c, phaseAccount(t, f, "fallback-user", "user").Username)
	item := wire.ConnectionReport{ReportID: strings.Repeat("f", 32), Version: "1.0.0", Role: "viewer", Result: "ended",
		StartedAt: f.clock().Unix(), DurationMS: 7000, Media: []wire.MediaTransition{
			{AtMS: 10, Phase: 1, Path: 1, ConnectionID: 6, RelayedUDP: true},
			{AtMS: 80, Phase: 2, Path: 1, ConnectionID: 6, RelayedUDP: true},
			{AtMS: 90, Phase: 7, Path: 1, ConnectionID: 6, DirectPeer: true},
			{AtMS: 920, Phase: 1, Path: 1, ConnectionID: 6, RelayedUDP: true, DirectPeer: true},
			{AtMS: 950, Phase: 1, Path: 1, ConnectionID: 7, RelayedUDP: true},
			{AtMS: 990, Phase: 7, Path: 1, ConnectionID: 6, RelayedUDP: true},
			{AtMS: 1000, Phase: 2, Path: 2, ConnectionID: 6},
			{AtMS: 1100, Phase: 2, Path: 2, ConnectionID: 6},
			{AtMS: 3000, Phase: 2, Path: 3, ConnectionID: 6},
			{AtMS: 2000, Phase: 2, Path: 1, ConnectionID: 6, DirectPeer: true},
			{AtMS: 2400, Phase: 1, Path: 1, ConnectionID: 6, RelayedUDP: true},
			{AtMS: 4000, Phase: 2, Path: 1, ConnectionID: 6, DirectPeer: true},
			{AtMS: 4300, Phase: 2, Path: 1, ConnectionID: 6, RelayedUDP: true},
			{AtMS: 5000, Phase: 2, Path: 2, ConnectionID: 6},
		}}
	signed[wire.OKResponse](t, c, http.MethodPost, wire.ConnectionReportPath, item, http.StatusOK)
	path := "/admin/connection-reports?transport=p2pThenTCP"
	var reports []struct {
		ID       int64
		RelayUDP bool
		P2PToTCP []struct {
			ConnectionID, P2PAtMs, TCPAtMs         uint64
			RelayRequestedAtMs, RelayConfirmedAtMs *uint64
		}
	}
	if err := json.Unmarshal([]byte(admin.get(path+"&format=json", http.StatusOK).body), &reports); err != nil ||
		len(reports) != 1 || !reports[0].RelayUDP || len(reports[0].P2PToTCP) != 3 {
		t.Fatal("missing P2P to TCP records", err)
	}
	events := reports[0].P2PToTCP
	if first := events[0]; first.ConnectionID != 6 || first.P2PAtMs != 90 || first.TCPAtMs != 1000 || first.RelayRequestedAtMs != nil || first.RelayConfirmedAtMs != nil {
		t.Fatal("initial relay video or unrelated event mistaken for a recovery", first)
	}
	if events[1].RelayRequestedAtMs == nil || *events[1].RelayRequestedAtMs != 2400 || events[1].RelayConfirmedAtMs != nil ||
		events[2].RelayConfirmedAtMs == nil || *events[2].RelayConfirmedAtMs != 4300 {
		t.Fatal("missing or conflated request and keyframe")
	}
	detail := admin.get(path+"&id="+strconv.FormatInt(reports[0].ID, 10), http.StatusOK).body
	rows, err := csv.NewReader(strings.NewReader(strings.TrimPrefix(admin.get(path+"&format=csv", http.StatusOK).body, "\ufeff"))).ReadAll()
	if err != nil || len(rows) != 2 || len(rows[0]) != len(rows[1]) || rows[0][44] != "P2P 至 TCP 期间的中继 UDP" {
		t.Fatal("missing CSV column", err)
	}
	for _, s := range []string{"未记录中继 UDP 请求或关键帧", "中继 UDP 请求 +2400 ms", "中继 UDP 关键帧 +4300 ms"} {
		if !strings.Contains(html.UnescapeString(detail), s) || !strings.Contains(rows[1][44], s) {
			t.Fatal("missing per-fallback evidence", s)
		}
	}
}
