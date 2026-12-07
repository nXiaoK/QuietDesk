package server

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/httpx"
	"quietdesk/server/internal/relay"
)

func (s *Services) relayUsage(w http.ResponseWriter, r *http.Request) {
	s.relayReport(w, r, s.Relay.AcceptUsage)
}

func (s *Services) relayHeartbeat(w http.ResponseWriter, r *http.Request) {
	s.relayReport(w, r, s.Relay.AcceptHeartbeat)
}

func (s *Services) relayReport(w http.ResponseWriter, r *http.Request, accept func(context.Context, protocol.UsageAuth, []byte) error) {
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		s.reply(w, 0, nil, badRequest())
		return
	}
	identity, err := protocol.ReadUsageAuth(r.Header)
	if err != nil {
		s.reply(w, 0, nil, relay.ErrUsageSignature)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, protocol.UsageMaxBody)
	body, err := httpx.ReadBody(r)
	if err != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	s.reply(w, http.StatusOK, wire.OKResponse{OK: true}, accept(r.Context(), identity, body))
}
