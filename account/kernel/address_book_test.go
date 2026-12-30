package kernel

import (
	"encoding/json"
	"testing"

	"quietdesk/account/wire"
)

func TestAddressBookUnavailableWithoutServerCapability(t *testing.T) {
	k := &Kernel{phase: LoggedIn, state: diskState{Account: &wire.AccountSummary{}}}
	if err := json.Unmarshal([]byte(`{"serverID":"0123456789abcdef0123456789abcdef","features":{"unrelatedCapability":true}}`),
		&k.state.Info); err != nil {
		t.Fatal(err)
	}
	_, err := k.PullAddressBook(t.Context(), wire.AddressBookPullRequest{})
	if got := PublicError(err); err == nil || got.Code != "address_book_unsupported" {
		t.Fatalf("previous server should use the original directory, got %v", err)
	}
}
