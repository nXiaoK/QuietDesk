package server

import (
	"context"
	"net/http"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/httpx"
)

func (s *Services) mountSessions(mux *http.ServeMux) {
	mux.Handle("POST "+wire.APIPrefix+"/sessions", s.Guard.Device(http.HandlerFunc(s.createSession)))
	mux.Handle("POST "+wire.APIPrefix+"/sessions/{id}/heartbeat", s.Guard.Device(http.HandlerFunc(s.sessionHeartbeat)))
	mux.Handle("POST "+wire.APIPrefix+"/sessions/{id}/end", s.Guard.Device(http.HandlerFunc(s.endSession)))
	mux.Handle("POST "+wire.APIPrefix+"/relay/tickets", s.Guard.Device(http.HandlerFunc(s.relayTicket)))
	mux.HandleFunc("POST "+wire.APIPrefix+"/relay/usage", s.relayUsage)
	mux.HandleFunc("POST "+protocol.HeartbeatPath, s.relayHeartbeat)
	mux.HandleFunc("POST "+protocol.UpdateDownloadPath, s.relayUpdateDownload)
	mux.Handle("POST "+wire.APIPrefix+wire.SessionNotesPath, s.Guard.Device(deviceJSONHandler(s, s.Sessions.SessionNotes)))
	ctx := s.options.Lifecycle
	if ctx == nil {
		ctx = context.Background()
	}
	if err := s.Sessions.Restore(ctx); err != nil && s.logger != nil {
		s.logger.Error("could not rebuild startup session policy")
	}
	if s.options.Lifecycle != nil {
		go s.Sessions.Run(ctx)
		go s.Relay.Run(ctx)
		if s.Relay.Updates != nil {
			go s.Relay.Updates.Run(ctx)
		}
	}
}

func (s *Services) createSession(w http.ResponseWriter, r *http.Request) {
	var request wire.CreateSessionRequest
	if httpx.DecodeJSON(auth.RequestBody(r.Context()), &request) != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	response, err := s.Sessions.CreateWithOptions(r.Context(), actor, request.Target, request.PreferredLine)
	s.reply(w, http.StatusOK, response, err)
}

func (s *Services) sessionHeartbeat(w http.ResponseWriter, r *http.Request) {
	var request wire.SessionHeartbeatRequest
	if httpx.DecodeJSON(auth.RequestBody(r.Context()), &request) != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	response, err := s.Sessions.Heartbeat(r.Context(), actor, r.PathValue("id"), request)
	s.reply(w, http.StatusOK, response, err)
}

func (s *Services) endSession(w http.ResponseWriter, r *http.Request) {
	var request wire.EndSessionRequest
	if httpx.DecodeJSON(auth.RequestBody(r.Context()), &request) != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	s.reply(w, http.StatusOK, wire.OKResponse{OK: true}, s.Sessions.End(r.Context(), actor, r.PathValue("id"), request))
}

func (s *Services) relayTicket(w http.ResponseWriter, r *http.Request) {
	var request wire.RelayTicketRequest
	if httpx.DecodeJSON(auth.RequestBody(r.Context()), &request) != nil {
		s.reply(w, 0, nil, badRequest())
		return
	}
	actor, _ := auth.DeviceActor(r.Context())
	response, err := s.Sessions.Ticket(r.Context(), actor, request)
	s.reply(w, http.StatusOK, response, err)
}
