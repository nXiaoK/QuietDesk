package wire

type DeviceApprovalChallenge struct {
	PollToken string `json:"pollToken"`
	ExpiresAt int64  `json:"expiresAt"`
	Interval  int    `json:"interval"`
}

type DeviceApprovalPending struct {
	Status   string                   `json:"status"`
	Approval *DeviceApprovalChallenge `json:"approval,omitempty"`
}

type DeviceApprovalPollRequest struct {
	PollToken string `json:"pollToken"`
}

type DeviceApprovalSummary struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Platform  string `json:"platform"`
	CreatedAt int64  `json:"createdAt"`
	ExpiresAt int64  `json:"expiresAt"`
}

type DeviceApprovalsResponse struct {
	Approvals []DeviceApprovalSummary `json:"approvals"`
}

type DeviceApprovalDecision struct {
	Approve bool `json:"approve"`
}

func ValidDeviceApprovalID(id string) bool {
	_, err := decodeB64USize(id, 32)
	return err == nil
}

func (a DeviceApprovalSummary) Valid() bool {
	return ValidDeviceApprovalID(a.ID) && ValidDeviceName(a.Name) && ValidPlatform(a.Platform) &&
		a.CreatedAt > 0 && a.ExpiresAt > a.CreatedAt
}
