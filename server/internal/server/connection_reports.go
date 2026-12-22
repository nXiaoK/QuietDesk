package server

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"quietdesk/account/wire"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/ratelimit"
	"quietdesk/server/internal/store"
)

const maxDeviceReports = 512

func (s *Services) connectionReport(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	actor, _ := auth.DeviceActor(ctx)
	raw := auth.RequestBody(ctx)
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	var item wire.ConnectionReport
	if len(raw) > wire.MaxReportBytes || decoder.Decode(&item) != nil || decoder.Decode(new(any)) != io.EOF || !item.Valid() {
		s.reply(w, 0, nil, badRequest())
		return
	}
	wait := s.Limiter.Allow(ratelimit.Key{Scope: "connection-reports", Value: actor.DeviceUUID}, config.Bucket{Count: 180, Seconds: 600})
	if wait > 0 {
		s.reply(w, 0, nil, auth.Limited(wait))
		return
	}
	// Only the normalized, allowlisted fields are persisted. Never store the
	// original request body, nor use client values to identify the reporter.
	payload, err := json.Marshal(item)
	if err != nil || len(payload) > wire.MaxReportBytes {
		s.reply(w, 0, nil, badRequest())
		return
	}
	var connectionID, peerTrace uint32
	direct := item.MediaRoute == "punchedUDP"
	triedNode, viaNode := item.MediaRoute == "relayUDP", false
	tcp := strings.HasSuffix(item.MediaRoute, "TCP")
	for _, event := range item.Peers {
		if event.PeerTrace > 0 {
			peerTrace = event.PeerTrace
		}
		direct = direct || event.Reason == 11
	}
	for _, event := range item.Media {
		connectionID = event.ConnectionID
		// A successful probe or switching the outer DTLS destination
		// doesn't prove a video frame reached the decoder on that path.
		if event.Path == 1 && event.RelayedUDP && !event.DirectPeer {
			triedNode = triedNode || event.Phase == 1 || event.Phase == 2 || event.Phase == 7
			viaNode = viaNode || event.Phase == 2
		}
		if event.Phase == 2 || event.Phase == 7 {
			direct = direct || event.Path == 1 && event.DirectPeer
			tcp = tcp || event.Path == 2 || event.Path == 3
		}
	}
	received := s.ring.Clock.Now().Unix()
	err = store.Transaction(ctx, s.db, func(tx *sql.Tx) error {
		if err := auth.RequireActive(ctx, tx, actor); err != nil {
			return err
		}
		// A late retry cannot replace a newer snapshot or reopen a finished attempt.
		_, err := tx.ExecContext(ctx, `INSERT INTO connection_reports
        (account_id,device_uuid,report_id,started_at,received_at,role,result,connection_id,peer_trace,p2p,relay_udp,tcp,relay_attempted,payload)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(account_id,device_uuid,report_id) DO UPDATE SET
        received_at=excluded.received_at,result=excluded.result,payload=excluded.payload,
        connection_id=COALESCE(NULLIF(excluded.connection_id,0),connection_id),
        peer_trace=COALESCE(NULLIF(excluded.peer_trace,0),peer_trace),
        relay_attempted=MAX(relay_attempted,excluded.relay_attempted),
        p2p=MAX(p2p,excluded.p2p),relay_udp=MAX(relay_udp,excluded.relay_udp),tcp=MAX(tcp,excluded.tcp)
        WHERE started_at=excluded.started_at AND role=excluded.role AND result IN ('connecting','connected')
        AND (excluded.result NOT IN ('connecting','connected')
          OR ((result='connecting' OR excluded.result='connected') AND
              json_extract(excluded.payload,'$.durationMs')>=json_extract(payload,'$.durationMs')))`,
			actor.AccountID, actor.DeviceUUID, item.ReportID, item.StartedAt, received, item.Role, item.Result,
			connectionID, peerTrace, direct, viaNode, tcp, triedNode, string(payload))
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, `DELETE FROM connection_reports WHERE device_uuid=? AND id<(
          SELECT id FROM connection_reports WHERE device_uuid=? ORDER BY id DESC LIMIT 1 OFFSET ?)`, actor.DeviceUUID, actor.DeviceUUID, maxDeviceReports-1)
		return err
	})
	s.reply(w, http.StatusOK, wire.OKResponse{OK: err == nil}, err)
}
