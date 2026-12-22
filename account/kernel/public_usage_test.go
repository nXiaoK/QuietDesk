package kernel

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"quietdesk/account/wire"
)

type usageCounterFixture struct {
	NodeController
	origin, boot string
	bytes        int64
	read         []string
}

func (f *usageCounterFixture) PublicDERPCounter(_ context.Context, id string) (string, string, int64, error) {
	f.read = append(f.read, id)
	return f.boot, f.origin, f.bytes, nil
}

func (f *usageCounterFixture) StopAll() error { return nil }

func TestPublicUsagePersistsSignedDailyCountersAcrossOfflineRestart(t *testing.T) {
	f := newKernelFixture(t)
	var mu sync.Mutex
	var disabled atomic.Bool
	var requests []wire.PublicDERPUsageRequest
	f.override = func(w http.ResponseWriter, r *http.Request, device wire.DeviceRegistration) bool {
		if r.URL.Path == "/api/v1/server/info" {
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.PublicDERPUsage = !disabled.Load()
			jsonReply(w, http.StatusOK, info)
			return true
		}
		if r.URL.Path != "/api/v1/lines/platform/usage" {
			return false
		}
		data, _ := io.ReadAll(r.Body)
		h, _ := wire.ReadRequestHeaders(r.Header)
		key, _ := device.PublicKey()
		var req wire.PublicDERPUsageRequest
		if r.Method != http.MethodPost || wire.VerifyRequest(r.Method, r.RequestURI, data, h, key, f.clock.Now()) != nil || json.Unmarshal(data, &req) != nil {
			t.Error("invalid signed usage request")
		}
		mu.Lock()
		requests = append(requests, req)
		mu.Unlock()
		jsonReply(w, http.StatusOK, wire.OKResponse{OK: true})
		return true
	}
	k, options := f.open(t)
	fixtureLogin(t, f, k, 1)
	meter := &usageCounterFixture{origin: "https://node.example.test", boot: fixturePeer, bytes: 80}
	attach := func(k *Kernel) {
		k.mu.Lock()
		defer k.mu.Unlock()
		k.nodes = &lineNodes{controller: meter}
		k.lineRoutes = []wire.Line{{ID: "platform", Kind: "platform", ControlURL: meter.origin},
			{ID: "headscale", Kind: "headscale"}, {ID: "unverified", Kind: "platform"}}
		k.linePresence = []wire.PresenceLine{{Line: "platform"}, {Line: "headscale"}}
	}
	attach(k)
	ctx := t.Context()
	day := f.clock.Now().Unix() / 86400
	f.offline.Store(true)
	k.samplePublicUsage(ctx, "")
	if !slices.Equal(meter.read, []string{"platform"}) {
		t.Fatalf("read unexpected lines %v", meter.read)
	}
	meter.bytes = 100
	k.samplePublicUsage(ctx, "")
	active, _ := k.activeSession()
	k.sendPublicUsage(ctx, active)
	// Cross midnight offline by advancing the server-adjusted clock on the client.
	k.client.offset.Store(int64(24 * time.Hour))
	meter.bytes = 125
	k.samplePublicUsage(ctx, "")
	meter.bytes = 144
	k.Close() // final local snapshot also survives the outage
	k, err := Open(options)
	if err != nil {
		t.Fatal(err)
	}
	defer k.Close()
	active, err = k.activeSession()
	if err != nil {
		t.Fatal(err)
	}
	f.clock.advance(24 * time.Hour)
	attach(k)
	meter.boot, meter.bytes = testAccount, 0
	k.samplePublicUsage(ctx, "")
	f.offline.Store(false)
	k.sendPublicUsage(ctx, active)
	k.samplePublicUsage(ctx, "")
	k.sendPublicUsage(ctx, active)
	mu.Lock()
	if len(requests) != 3 || requests[0].Day != day || requests[0].Bytes != 100 || requests[1].Day != day+1 || requests[1].Bytes != 44 ||
		requests[0].Boot != fixturePeer || requests[1].ControlURL != meter.origin || requests[2].Boot != testAccount || requests[2].Bytes != 0 {
		t.Errorf("unexpected cumulative reports: %+v", requests)
	}
	mu.Unlock()
	// A server without the feature never receives the queued report and the next account inherits no series.
	disabled.Store(true)
	// Cancel any refresh that fetched the previous flag before the clock advanced.
	// Fetch the new capability from the fixture just as a server-info event would.
	k.mu.Lock()
	if k.stopMaint != nil {
		k.stopMaint()
	}
	k.mu.Unlock()
	if err := k.commitSynchronized(active, nil, syncRefresh{info: true}, nil); err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	state := k.state
	state.PublicUsage.Pending = []derpReport{{Line: "platform", PublicDERPUsageRequest: wire.PublicDERPUsageRequest{Boot: fixturePeer, Day: day + 1, Bytes: 99, ControlURL: meter.origin}}}
	err = k.storeLocked(state)
	k.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	k.sendPublicUsage(ctx, active)
	if err := k.Logout(ctx); err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	retained := k.state.PublicUsage != nil
	k.mu.Unlock()
	mu.Lock()
	defer mu.Unlock()
	if retained || len(requests) != 3 {
		t.Fatalf("usage crossed the logout or feature boundary: retained=%t requests=%d", retained, len(requests))
	}
}

func TestPublicUsageDayWithoutNewEgressIsReportedOnce(t *testing.T) {
	usage := publicUsage{Cursors: make(map[string]derpCursor)}
	const origin = "https://node.example.test"
	usage.observe("platform", fixturePeer, origin, 80, -1, 1000)
	usage.Pending = nil
	usage.observe("platform", fixturePeer, origin, 80, -1, 1001)
	if len(usage.Pending) != 1 || usage.Pending[0].Bytes != 0 || usage.Pending[0].Day != 1001 {
		t.Fatalf("missing observed zero: %+v", usage.Pending)
	}
	usage.Pending = nil
	if usage.observe("platform", fixturePeer, origin, 80, -1, 1001) || len(usage.Pending) != 0 {
		t.Fatal("requeued the same acknowledged zero sample")
	}
}

func TestPublicUsageReportsDirectEgressBesideDERP(t *testing.T) {
	usage := publicUsage{Cursors: make(map[string]derpCursor)}
	const origin = "https://node.example.test"
	usage.observe("platform", fixturePeer, origin, 0, 500, 1000)
	if !usage.observe("platform", fixturePeer, origin, 0, 900, 1000) {
		t.Fatal("direct egress alone did not produce a report")
	}
	if len(usage.Pending) != 1 || usage.Pending[0].Bytes != 0 || usage.Pending[0].Direct != 900 {
		t.Fatalf("direct egress missing: %+v", usage.Pending)
	}
	usage.observe("platform", fixturePeer, origin, 10, 1000, 1001)
	if last := usage.Pending[len(usage.Pending)-1]; last.Day != 1001 || last.Bytes != 10 || last.Direct != 100 {
		t.Fatalf("next day did not subtract the earlier direct egress: %+v", last)
	}
}
