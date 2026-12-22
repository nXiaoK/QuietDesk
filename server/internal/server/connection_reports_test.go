package server

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/retention"
)

func TestAuthenticatedConnectionReports(t *testing.T) {
	f := newFixture(t, false)
	owner := f.create("diagnostic-owner")
	device := f.device()
	device.Device.Platform = "macos"
	f.logIn(device, owner.Username)
	const path = wire.ConnectionReportPath
	url := f.test.URL + wire.APIPrefix + path
	resp, err := http.Post(url, "application/json", strings.NewReader("{}"))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode < 400 {
		t.Fatal("unsigned submission accepted")
	}
	event := wire.ConnectionReport{ReportID: strings.Repeat("a", 32), StartedAt: f.clock().Unix(), Role: "viewer", Entry: "account", Version: "0.7.129", Result: "connecting"}
	for _, bad := range []any{
		struct {
			wire.ConnectionReport
			Message string `json:"message"`
		}{event, "never-store-this-private-message"},
		struct {
			wire.ConnectionReport
			Device string `json:"deviceUUID"`
		}{event, "another-device"},
		struct {
			wire.ConnectionReport
			Media []map[string]any `json:"mediaTransitions"`
		}{event, []map[string]any{{"phase": 2, "path": 1, "connectionID": 44, "input": "secret"}}},
		wire.ConnectionReport{Role: "viewer"},
	} {
		signed[wire.ErrorResponse](t, device, http.MethodPost, path, bad, http.StatusBadRequest)
	}
	submit := func(r wire.ConnectionReport) {
		t.Helper()
		if !signed[wire.OKResponse](t, device, http.MethodPost, path, r, http.StatusOK).OK {
			t.Fatal("missing receipt")
		}
	}
	submit(event)
	connected := event
	connected.Result = "connected"
	connected.DurationMS = 1000
	connected.Peers = []wire.PeerObservation{{AtMS: 500, Reason: 11, PeerTrace: 333}}
	connected.Media = []wire.MediaTransition{{AtMS: 99, Phase: 2, Path: 1, ConnectionID: 222, RelayedUDP: true}}
	submit(connected)
	final := connected
	final.Result = "interrupted"
	final.DurationMS = 5000
	final.Media = append(final.Media, wire.MediaTransition{AtMS: 4000, Phase: 2, Path: 2, ConnectionID: 222, Cause: 15})
	submit(final)
	submit(final)
	submit(connected)
	submit(event)
	var rows int
	var body string
	err = f.db.QueryRow(`SELECT count(*),payload FROM connection_reports WHERE account_id=? AND device_uuid=? AND
    role='viewer' AND result='interrupted' AND p2p=1 AND relay_udp=1 AND tcp=1 AND connection_id=222 AND peer_trace=333`,
		owner.ID, device.Device.UUID).Scan(&rows, &body)
	data, _ := json.Marshal(final)
	if err != nil || rows != 1 || body != string(data) {
		t.Fatalf("stored reports %d %v %q", rows, err, body)
	}
	if strings.Contains(f.logs.output(), "never-store-this-private-message") {
		t.Fatal("rejected text logged")
	}
	f.update(func(settings *config.Settings) { settings.SessionDays = 1 })
	f.now.Add(86401)
	if err := retention.Sweep(t.Context(), f.db, f.clock()); err != nil {
		t.Fatal(err)
	}
	if err = f.db.QueryRow("SELECT count(*) FROM connection_reports").Scan(&rows); err != nil || rows != 0 {
		t.Fatal("retention", rows, err)
	}
}

func TestConnectionReportLimitPerDevice(t *testing.T) {
	f := newFixture(t, false)
	owner := f.create("reports-cap")
	a, b := f.device(), f.device()
	f.logIn(a, owner.Username)
	f.logIn(b, owner.Username)
	event := wire.ConnectionReport{ReportID: strings.Repeat("b", 32), StartedAt: f.clock().Unix(), Role: "host", Version: "unknown", Result: "ended"}
	_, err := f.db.Exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?)
		INSERT INTO connection_reports(account_id,device_uuid,report_id,started_at,received_at,role,result,connection_id,peer_trace,p2p,relay_udp,tcp,payload)
		SELECT ?,?,printf('%032x',i),1,1,'host','ended',0,0,0,0,0,'{}' FROM n`, maxDeviceReports, owner.ID, a.Device.UUID)
	if err != nil {
		t.Fatal(err)
	}
	for range 180 {
		signed[wire.OKResponse](t, a, http.MethodPost, wire.ConnectionReportPath, event, http.StatusOK)
	}
	signed[wire.ErrorResponse](t, a, http.MethodPost, wire.ConnectionReportPath, event, http.StatusTooManyRequests)
	signed[wire.OKResponse](t, b, http.MethodPost, wire.ConnectionReportPath, event, http.StatusOK)
	var rows, matches int
	if err = f.db.QueryRow("SELECT count(*),sum(report_id=?) FROM connection_reports", event.ReportID).Scan(&rows, &matches); err != nil || rows != maxDeviceReports+1 || matches != 2 {
		t.Fatal(rows, matches, err)
	}
}
