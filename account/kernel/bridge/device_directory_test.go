package bridge

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"quietdesk/account/wire"
)

type testDirectory struct {
	page  wire.AddressBookPage
	write func(wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error)
}

func (s testDirectory) PullAddressBook(_ context.Context, req wire.AddressBookPullRequest) (wire.AddressBookPage, error) {
	if req.After == s.page.Cursor && !s.page.Reset {
		return wire.AddressBookPage{Cursor: req.After}, nil
	}
	return s.page, nil
}

func (s testDirectory) WriteAddressBook(_ context.Context, req wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error) {
	return s.write(req)
}

func TestDirectoryOfflineConflictAndLostReceipt(t *testing.T) {
	ctx := context.Background()
	ref := wire.DeviceReference{Kind: wire.DeviceReferencePersonal, ID: directoryUUID()}
	key := directoryKey(ref)
	d := localDirectory{session: ctx, token: directoryUUID(), path: filepath.Join(t.TempDir(), "directory.json"),
		scope: wire.AddressBookScope{ServerID: "0123456789abcdef0123456789abcdef", AccountID: directoryUUID()},
		cache: directoryCache{Entries: map[string]wire.AddressBookEntry{}, Drafts: map[string]directoryDraft{}}}
	first := wire.AddressBookEntry{Ref: ref, Version: 1, Value: wire.AddressBookFields{Alias: "Original"}}
	d.cache.Entries[key], d.cache.Cursor = first, 1
	if err := d.edit(directoryEdit{Token: d.token, Ref: ref, BaseVersion: 1, Base: &first.Value,
		Value: &wire.AddressBookFields{Alias: "Windows name"}}); err != nil {
		t.Fatal(err)
	}

	raw, err := os.ReadFile(d.path)
	var restored directoryCache
	if err != nil || json.Unmarshal(raw, &restored) != nil {
		t.Fatal("offline draft was not persisted")
	}
	d.cache = restored
	current := wire.AddressBookEntry{Ref: ref, Version: 2, Value: wire.AddressBookFields{Alias: "Apple name", Tags: []string{"Studio"}}}
	service := testDirectory{page: wire.AddressBookPage{Entries: []wire.AddressBookEntry{current}, Cursor: 2},
		write: func(req wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error) {
			return wire.AddressBookWriteReply{Conflict: &wire.AddressBookConflict{Current: current, Proposed: req}}, nil
		}}
	if err := d.exchange(ctx, service); err != nil || d.cache.Drafts[key].Conflict == nil {
		t.Fatalf("offline edit did not retain the conflicting values: %v", err)
	}
	firstID := d.cache.Drafts[key].Write.MutationID
	if err := d.edit(directoryEdit{Token: d.token, Ref: ref, BaseVersion: 2, Resolve: "merge"}); err != nil {
		t.Fatal(err)
	}
	mergedID := d.cache.Drafts[key].Write.MutationID
	if firstID == mergedID {
		t.Fatal("resolving a conflict reused the original mutation ID")
	}
	tries := 0
	service.write = func(req wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error) {
		if req.Scope != d.scope || req.MutationID != mergedID || req.BaseVersion != 2 ||
			req.Value.Alias != "Windows name" || len(req.Value.Tags) != 1 || req.Value.Tags[0] != "Studio" {
			t.Fatalf("unexpected merged edit: %+v", req)
		}
		tries++
		if tries == 1 {
			return wire.AddressBookWriteReply{}, errors.New("simulated lost receipt")
		}
		return wire.AddressBookWriteReply{Applied: &wire.AddressBookEntry{Ref: ref, Version: 3, Value: *req.Value}}, nil
	}
	if err := d.exchange(ctx, service); err == nil {
		t.Fatal("lost receipt should leave a draft and return a visible error")
	}
	if err := d.exchange(ctx, service); err != nil || len(d.cache.Drafts) != 0 || d.cache.Cursor != 2 || d.cache.Entries[key].Version != 3 {
		t.Fatalf("retry did not apply the same receipt without advancing pull cursor: %v", err)
	}
}
