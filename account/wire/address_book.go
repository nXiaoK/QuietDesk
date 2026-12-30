package wire

const (
	DeviceReferencePersonal = "personal"
	AddressBookGroup        = "group"
	AddressBookPullPath     = "/address-book/pull"
	AddressBookWritePath    = "/address-book/write"
)

type DeviceReference struct {
	Kind string `json:"kind"`
	ID   string `json:"id"`
}

func (d DirectoryDevice) Reference() DeviceReference {
	return DeviceReference{Kind: DeviceReferencePersonal, ID: d.UUID}
}

type AddressBookScope struct {
	ServerID  string `json:"serverID"`
	AccountID string `json:"accountID"`
}

type AddressBookPullRequest struct {
	Scope AddressBookScope `json:"scope"`
	After int64            `json:"after"`
}

type AddressBookPage struct {
	Entries []AddressBookEntry `json:"entries"`
	Cursor  int64              `json:"cursor"`
	More    bool               `json:"more"`
	Reset   bool               `json:"reset,omitempty"`
}

// AddressBookFields contains a group name or the metadata of a personal or machine reference.
type AddressBookFields struct {
	Name    string   `json:"name,omitempty"`
	Alias   string   `json:"alias,omitempty"`
	GroupID string   `json:"groupID,omitempty"`
	Tags    []string `json:"tags,omitempty"`
	Pinned  bool     `json:"pinned,omitempty"`
}

type AddressBookEntry struct {
	Ref     DeviceReference   `json:"ref"`
	Version int64             `json:"version"`
	Deleted bool              `json:"deleted"`
	Value   AddressBookFields `json:"value"`
}

type AddressBookWriteRequest struct {
	Scope       AddressBookScope   `json:"scope"`
	MutationID  string             `json:"mutationID"`
	Ref         DeviceReference    `json:"ref"`
	BaseVersion int64              `json:"baseVersion"`
	Delete      bool               `json:"delete,omitempty"`
	Value       *AddressBookFields `json:"value,omitempty"`
}

type AddressBookConflict struct {
	Current  AddressBookEntry        `json:"current"`
	Proposed AddressBookWriteRequest `json:"proposed"`
}

type AddressBookWriteReply struct {
	Applied  *AddressBookEntry    `json:"applied,omitempty"`
	Conflict *AddressBookConflict `json:"conflict,omitempty"`
}
