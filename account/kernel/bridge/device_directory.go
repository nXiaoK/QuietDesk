package bridge

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"quietdesk/account/kernel"
	"quietdesk/account/wire"
)

type directoryDraft struct {
	Write    wire.AddressBookWriteRequest `json:"write"`
	Base     *wire.AddressBookFields      `json:"base,omitempty"`
	Conflict *wire.AddressBookEntry       `json:"conflict,omitempty"`
}

type directoryCache struct {
	Cursor  int64                            `json:"cursor"`
	Entries map[string]wire.AddressBookEntry `json:"entries"`
	Drafts  map[string]directoryDraft        `json:"drafts"`
}

type directoryView struct {
	Token string `json:"token"`
	directoryCache
	Issue string `json:"issue,omitempty"`
}

type directoryEdit struct {
	Epoch       *uint64                 `json:"epoch"`
	Token       string                  `json:"token"`
	Ref         wire.DeviceReference    `json:"ref"`
	BaseVersion int64                   `json:"baseVersion"`
	Base        *wire.AddressBookFields `json:"base"`
	Value       *wire.AddressBookFields `json:"value"`
	Resolve     string                  `json:"resolve"`
}

type localDirectory struct {
	session context.Context
	token   string
	scope   wire.AddressBookScope
	path    string
	cache   directoryCache
}

func directoryUUID() string {
	var bytes [16]byte
	_, _ = rand.Read(bytes[:])
	bytes[6] = bytes[6]&0xf | 0x40
	bytes[8] = bytes[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", bytes[:4], bytes[4:6], bytes[6:8], bytes[8:10], bytes[10:])
}

func directoryContext(session, caller context.Context) (context.Context, func()) {
	ctx, cancel := context.WithCancel(session)
	if caller.Err() != nil {
		cancel()
	}
	stop := context.AfterFunc(caller, cancel)
	return ctx, func() { stop(); cancel() }
}

func directoryKey(ref wire.DeviceReference) string { return ref.Kind + ":" + ref.ID }

func (b *Bridge) deviceDirectory(ctx context.Context, k *kernel.Kernel, request Request) (any, error) {
	var edit directoryEdit
	if err := read(request.Params, &edit); err != nil {
		return nil, err
	}
	b.directoryMu.Lock()
	defer b.directoryMu.Unlock()
	session, scope, epoch, err := k.DirectorySession()
	if err != nil {
		b.directory = localDirectory{}
		return nil, err
	}
	if edit.Epoch == nil || *edit.Epoch != epoch {
		return nil, kernel.ErrNotLogged
	}
	if _, err := k.AddressBookScope(); err != nil {
		return nil, err
	}
	d := &b.directory
	if d.session != session || d.scope != scope {
		if !wire.ValidServerID(scope.ServerID) || !wire.ValidUUID(scope.AccountID) {
			return nil, kernel.ErrInvalid
		}
		// Legacy server/account IDs alone cannot prove the issuer of a
		// queued local edit. Leave old caches untouched and fetch the book
		// under an origin-specific namespace.
		path := filepath.Join(b.options.StateDir, "official-directory-"+scope.ServerID+"-"+scope.AccountID+".json")
		cache := directoryCache{}
		if data, err := os.ReadFile(path); err == nil {
			if err := json.Unmarshal(data, &cache); err != nil {
				return nil, kernel.Error{Code: "storage", Message: "无法读取本机地址簿缓存"}
			}
		} else if !os.IsNotExist(err) {
			return nil, kernel.Error{Code: "storage", Message: "无法读取本机地址簿缓存"}
		}
		if cache.Entries == nil {
			cache.Entries = make(map[string]wire.AddressBookEntry)
		}
		if cache.Drafts == nil {
			cache.Drafts = make(map[string]directoryDraft)
		}
		*d = localDirectory{session: session, scope: scope, token: directoryUUID(), path: path, cache: cache}
	}
	if session.Err() != nil || (edit.Token != "" && edit.Token != d.token) {
		return nil, kernel.ErrNotLogged
	}
	var issue string
	switch request.Op {
	case "directory.book.read":
	case "directory.book.edit":
		if err := d.edit(edit); err != nil {
			return nil, err
		}
	case "directory.book.sync":
		ctx, cancel := directoryContext(session, ctx)
		defer cancel()
		if err := d.exchange(ctx, k); err != nil {
			issue = kernel.PublicError(err).Message
		}
	default:
		return nil, kernel.ErrInvalid
	}
	if session.Err() != nil {
		return nil, kernel.ErrNotLogged
	}
	return d.view(issue)
}

func (d *localDirectory) view(issue string) (any, error) {
	data, err := json.Marshal(directoryView{d.token, d.cache, issue})
	if err != nil {
		return nil, err
	}
	// Windows' helper reads bounded JSON lines. Large views share the existing
	// atomically written, account-scoped cache within the application's state directory.
	if len(data) > MaxRequestBytes/2 {
		return struct {
			Token     string `json:"token"`
			Issue     string `json:"issue,omitempty"`
			CacheFile string `json:"cacheFile"`
		}{d.token, issue, filepath.Base(d.path)}, nil
	}
	return json.RawMessage(data), nil
}

func (d *localDirectory) edit(edit directoryEdit) error {
	if edit.Token == "" || !wire.ValidDeviceUUID(edit.Ref.ID) || edit.BaseVersion < 0 {
		return kernel.ErrInvalid
	}
	key := directoryKey(edit.Ref)
	draft, pending := d.cache.Drafts[key]
	drafts := maps.Clone(d.cache.Drafts)
	switch edit.Resolve {
	case "discard":
		if !pending {
			return kernel.ErrInvalid
		}
		delete(drafts, key)
	case "overwrite", "merge":
		if draft.Conflict == nil || draft.Conflict.Version != edit.BaseVersion {
			return kernel.ErrInvalid
		}
		write := draft.Write
		write.BaseVersion, write.MutationID = edit.BaseVersion, directoryUUID()
		if edit.Resolve == "merge" && !write.Delete {
			write.Value = mergeDirectoryFields(*write.Value, draft.Conflict.Value, draft.Base)
		}
		drafts[key] = directoryDraft{Write: write, Base: &draft.Conflict.Value}
	case "":
		if pending || !validDirectoryEdit(edit) {
			return kernel.ErrInvalid
		}
		drafts[key] = directoryDraft{Write: wire.AddressBookWriteRequest{
			Scope: d.scope, MutationID: directoryUUID(), Ref: edit.Ref,
			BaseVersion: edit.BaseVersion, Delete: edit.Value == nil, Value: edit.Value,
		}, Base: edit.Base}
	default:
		return kernel.ErrInvalid
	}
	return d.commit(directoryCache{d.cache.Cursor, d.cache.Entries, drafts})
}

func validDirectoryEdit(edit directoryEdit) bool {
	v := edit.Value
	name := func(s string) bool { return strings.TrimSpace(s) != "" && wire.ValidDeviceName(s) }
	switch edit.Ref.Kind {
	case wire.DeviceReferencePersonal, wire.AddressBookGroup:
	default:
		return false
	}
	if v == nil {
		return edit.BaseVersion > 0
	}
	if edit.Ref.Kind == wire.AddressBookGroup {
		return name(v.Name) && v.Alias == "" && v.GroupID == "" && len(v.Tags) == 0 && !v.Pinned
	}
	if v.Name != "" || v.Alias != "" && !name(v.Alias) || v.GroupID != "" && !wire.ValidDeviceUUID(v.GroupID) || len(v.Tags) > 16 {
		return false
	}
	seen := make(map[string]bool, len(v.Tags))
	for _, tag := range v.Tags {
		if !name(tag) || seen[tag] {
			return false
		}
		seen[tag] = true
	}
	return true
}

func mergeDirectoryFields(mine, current wire.AddressBookFields, base *wire.AddressBookFields) *wire.AddressBookFields {
	if base == nil {
		base = &wire.AddressBookFields{}
	}
	if mine.Name != base.Name {
		current.Name = mine.Name
	}
	if mine.Alias != base.Alias {
		current.Alias = mine.Alias
	}
	if mine.GroupID != base.GroupID {
		current.GroupID = mine.GroupID
	}
	if !slices.Equal(mine.Tags, base.Tags) {
		current.Tags = mine.Tags
	}
	if mine.Pinned != base.Pinned {
		current.Pinned = mine.Pinned
	}
	return &current
}

type directoryTransport interface {
	PullAddressBook(context.Context, wire.AddressBookPullRequest) (wire.AddressBookPage, error)
	WriteAddressBook(context.Context, wire.AddressBookWriteRequest) (wire.AddressBookWriteReply, error)
}

func (d *localDirectory) exchange(ctx context.Context, k directoryTransport) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	for {
		page, err := k.PullAddressBook(ctx, wire.AddressBookPullRequest{Scope: d.scope, After: d.cache.Cursor})
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		entries := maps.Clone(d.cache.Entries)
		if page.Reset {
			clear(entries)
		} else if page.Cursor < d.cache.Cursor || page.More && page.Cursor == d.cache.Cursor {
			return kernel.ErrInvalid
		}
		for _, entry := range page.Entries {
			applyDirectoryEntry(entries, entry)
		}
		if page.Reset || len(page.Entries) > 0 || page.Cursor != d.cache.Cursor {
			if err := d.commit(directoryCache{page.Cursor, entries, d.cache.Drafts}); err != nil {
				return err
			}
		}
		if !page.More {
			break
		}
	}
	var issue error
	for key, draft := range d.cache.Drafts {
		if draft.Conflict != nil {
			continue
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		receipt, err := k.WriteAddressBook(ctx, draft.Write)
		if err != nil {
			issue = err
			continue
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		entries, drafts := maps.Clone(d.cache.Entries), maps.Clone(d.cache.Drafts)
		if receipt.Applied != nil && receipt.Applied.Ref == draft.Write.Ref {
			applyDirectoryEntry(entries, *receipt.Applied)
			delete(drafts, key)
		} else if receipt.Conflict != nil && receipt.Conflict.Current.Ref == draft.Write.Ref {
			applyDirectoryEntry(entries, receipt.Conflict.Current)
			draft.Conflict = &receipt.Conflict.Current
			drafts[key] = draft
		} else {
			return kernel.ErrInvalid
		}
		if err := d.commit(directoryCache{d.cache.Cursor, entries, drafts}); err != nil {
			return err
		}
	}
	return issue
}

func applyDirectoryEntry(entries map[string]wire.AddressBookEntry, entry wire.AddressBookEntry) {
	key := directoryKey(entry.Ref)
	if entry.Version > 0 && entry.Version >= entries[key].Version {
		entries[key] = entry
	}
}

func (d *localDirectory) commit(cache directoryCache) error {
	if d.session.Err() != nil {
		return kernel.ErrNotLogged
	}
	if err := persistDirectory(d.path, cache); err != nil {
		return kernel.Error{Code: "storage", Message: "无法保存本机地址簿缓存"}
	}
	d.cache = cache
	return nil
}

func persistDirectory(path string, cache directoryCache) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".directory-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if err := json.NewEncoder(file).Encode(cache); err != nil {
		file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
