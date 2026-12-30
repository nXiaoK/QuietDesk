package wire

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

type ReportRequest struct {
	TargetNID *int   `json:"targetNID,omitempty"`
	Session   string `json:"session,omitempty"`
	Reason    string `json:"reason"`
	Note      string `json:"note,omitempty"`
}

type ReportResponse struct {
	ID string `json:"id"`
}

func (r ReportRequest) Valid() bool {
	if (r.TargetNID == nil) == (r.Session == "") ||
		r.TargetNID != nil && !ValidNID(*r.TargetNID) || r.Session != "" && !ValidSessionID(r.Session) {
		return false
	}
	switch r.Reason {
	case "spam", "harassment", "fraud", "other":
	default:
		return false
	}
	return utf8.ValidString(r.Note) && utf8.RuneCountInString(r.Note) <= 500 &&
		!strings.ContainsFunc(r.Note, func(c rune) bool { return unicode.IsControl(c) && c != '\n' && c != '\t' })
}
