package kernel

import (
	"encoding/json"
	"net/http"
	"sync/atomic"
	"testing"

	"quietdesk/account/wire"
)

func TestSessionNotesRejectsQueuedWriteAfterSameAccountRelogin(t *testing.T) {
	f := newKernelFixture(t)
	var writes atomic.Int32
	f.override = func(w http.ResponseWriter, r *http.Request, _ wire.DeviceRegistration) bool {
		switch r.URL.Path {
		case "/api/v1/server/info":
			info := publishedInfo(t, f.url, f.clock.Now(), f.public)
			info.Features.SessionNotes = true
			jsonReply(w, http.StatusOK, info)
		case wire.APIPrefix + wire.SessionNotesPath:
			var req wire.SessionNotesRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Action != "send" {
				t.Errorf("unexpected session note request: %+v, %v", req, err)
			}
			writes.Add(1)
			jsonReply(w, http.StatusOK, wire.SessionNotesResponse{})
		default:
			return false
		}
		return true
	}
	k, _ := f.open(t)
	fixtureLogin(t, f, k, 1)
	old := k.Snapshot()
	if err := k.Logout(t.Context()); err != nil {
		t.Fatal(err)
	}
	fixtureLogin(t, f, k, 1)
	current := k.Snapshot()
	if current.Device.UUID != old.Device.UUID || current.Account.ID != old.Account.ID ||
		current.Server.URL != old.Server.URL || current.DirectoryEpoch == old.DirectoryEpoch {
		t.Fatal("fixture must change only the login generation of the request scope")
	}
	req := wire.SessionNotesRequest{Action: "send", Session: "synthetic", Body: "queued synthetic draft"}
	send := func(epoch *uint64) error {
		_, err := k.SessionNotesAtEpoch(t.Context(), old.Server.URL, old.Account.ID, old.Device.UUID, epoch, req)
		return err
	}
	if err := send(&old.DirectoryEpoch); err != ErrNotLogged || writes.Load() != 0 {
		t.Fatalf("stale write reached the new login: err=%v requests=%d", err, writes.Load())
	}
	for _, epoch := range []*uint64{&current.DirectoryEpoch, nil} {
		if err := send(epoch); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := k.SessionNotes(t.Context(), old.Server.URL, old.Account.ID, old.Device.UUID, req); err != nil {
		t.Fatal(err)
	}
	if writes.Load() != 3 {
		t.Fatalf("the current login, an omitted epoch and the original Go API must each reach the service, got %d writes", writes.Load())
	}
}
