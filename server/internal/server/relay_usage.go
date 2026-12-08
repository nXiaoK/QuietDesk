package server

import (
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/httpx"
	"quietdesk/server/internal/relay"
)

func readRelayRequest(w http.ResponseWriter, r *http.Request, maxSize int64) (protocol.UsageAuth, []byte, error) {
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		return protocol.UsageAuth{}, nil, badRequest()
	}
	identity, err := protocol.ReadUsageAuth(r.Header)
	if err != nil {
		return identity, nil, relay.ErrUsageSignature
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxSize)
	body, err := httpx.ReadBody(r)
	if err != nil {
		return identity, nil, badRequest()
	}
	return identity, body, nil
}

func (s *Services) relayUsage(w http.ResponseWriter, r *http.Request) {
	identity, body, err := readRelayRequest(w, r, protocol.UsageMaxBody)
	if err == nil {
		err = s.Relay.AcceptUsage(r.Context(), identity, body)
	}
	s.reply(w, http.StatusOK, wire.OKResponse{OK: true}, err)
}

func (s *Services) relayHeartbeat(w http.ResponseWriter, r *http.Request) {
	identity, body, err := readRelayRequest(w, r, 1024)
	var ack struct {
		OK     bool            `json:"ok"`
		Update json.RawMessage `json:"update,omitempty"`
	}
	ack.OK = true
	if err == nil {
		ack.Update, err = s.Relay.AcceptHeartbeat(r.Context(), identity, body)
	}
	w.Header().Set("Cache-Control", "no-store")
	s.reply(w, http.StatusOK, ack, err)
}

func (s *Services) relayUpdateDownload(w http.ResponseWriter, r *http.Request) {
	identity, body, err := readRelayRequest(w, r, 256)
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	file, size, err := s.Relay.OpenNodeUpdate(r.Context(), identity, body)
	if err != nil {
		s.reply(w, 0, nil, err)
		return
	}
	defer file.Close()
	_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(5 * time.Minute))
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	_, _ = io.Copy(w, file)
}
