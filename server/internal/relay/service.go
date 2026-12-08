// Package relay owns trusted platform relay inventory, probes and ticket signing.
package relay

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"slices"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/audit"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/keys"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/store"
)

const (
	healthInterval = time.Minute
	healthLifetime = 2 * healthInterval
	hostTicketTTL  = 24 * time.Hour
	// Three missed heartbeats make a node's own report too old to act on.
	heartbeatLifetime = 90 * time.Second
	// Sixty-four devices and tunnels halve a node's share of new hosts.
	loadHalving     = 64
	viewerTicketTTL = 5 * time.Minute
)

type Health struct {
	CheckedAt    int64    `json:"checkedAt"`
	Version      string   `json:"version,omitempty"`
	Ticket       bool     `json:"ticket,omitempty"`
	UDP          bool     `json:"udp,omitempty"`
	Info         bool     `json:"info,omitempty"`
	Capabilities []string `json:"capabilities,omitempty"`
	SignerKID    string   `json:"signerKID,omitempty"`
}

// Beat is the last load a node reported about itself.
type Beat struct {
	At            int64  `json:"at,omitempty"`
	Devices       int    `json:"devices,omitempty"`
	Tunnels       int    `json:"tunnels,omitempty"`
	Draining      bool   `json:"draining,omitempty"`
	RelayVersion  string `json:"relayVersion,omitempty"`
	Platform      string `json:"platform,omitempty"`
	ManagedUpdate bool   `json:"managedUpdate,omitempty"`
	UpdateStatus  string `json:"updateStatus,omitempty"`
}

func (b Beat) Fresh(now time.Time) bool { return b.At > now.Add(-heartbeatLifetime).Unix() }

type Node struct {
	ID, Name, Address, Region string
	CertSHA256                *string
	Enabled                   bool
	Health                    Health
	Beat                      Beat
	UsageConfigured           bool
	AutoUpdate                bool
}

type Service struct {
	DB       *sql.DB
	Ring     keys.Ring
	ServerID string
	Updates  *UpdateCatalog
}

func (n Node) State(now time.Time) string {
	switch {
	case !n.Enabled:
		return "disabled"
	case n.Health.CheckedAt == 0:
		return "unchecked"
	case n.Health.CheckedAt <= now.Add(-healthLifetime).Unix():
		return "stale"
	case n.Health.Ticket && n.Beat.Draining && n.Beat.Fresh(now):
		return "draining"
	case n.Health.Ticket:
		return "ready"
	case n.Health.Info || n.Health.Version != "":
		return "no-ticket"
	default:
		return "failed"
	}
}

func (s *Service) TicketKeys(ctx context.Context) ([]wire.SigningKey, error) {
	_, tickets, err := s.Ring.PublicKeys(ctx)
	return tickets, err
}

const nodeFields = `id,name,address,region,cert_sha256,enabled,health_json,heartbeat_json,usage_key_ciphertext IS NOT NULL,auto_update`

type scanner interface{ Scan(...any) error }

func readNode(row scanner) (Node, error) {
	var node Node
	var raw, beat []byte
	if err := row.Scan(&node.ID, &node.Name, &node.Address, &node.Region, &node.CertSHA256, &node.Enabled, &raw, &beat, &node.UsageConfigured, &node.AutoUpdate); err != nil {
		return node, err
	}
	if err := json.Unmarshal(beat, &node.Beat); err != nil {
		return node, err
	}
	return node, json.Unmarshal(raw, &node.Health)
}

func (s *Service) List(ctx context.Context) ([]Node, error) {
	rows, err := s.DB.QueryContext(ctx, `SELECT `+nodeFields+` FROM relay_nodes ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var nodes []Node
	for rows.Next() {
		node, err := readNode(rows)
		if err != nil {
			return nil, err
		}
		nodes = append(nodes, node)
	}
	return nodes, rows.Err()
}

func (s *Service) Get(ctx context.Context, id string) (Node, error) {
	return readNode(s.DB.QueryRowContext(ctx, `SELECT `+nodeFields+` FROM relay_nodes WHERE id=?`, id))
}

func (s *Service) Upsert(ctx context.Context, node Node) (Node, error) {
	saved, _, err := s.upsert(ctx, node, false)
	return saved, err
}

// Register returns a one-time key for a newly registered node.
func (s *Service) Register(ctx context.Context, node Node) (Node, string, error) {
	return s.upsert(ctx, node, true)
}

func (s *Service) upsert(ctx context.Context, node Node, register bool) (Node, string, error) {
	node, err := normalize(node)
	if err != nil {
		return Node{}, "", err
	}
	var saved Node
	var usageKey string
	err = store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		newNode := false
		if register {
			if err := tx.QueryRowContext(ctx, "SELECT NOT EXISTS(SELECT 1 FROM relay_nodes WHERE id=?)", node.ID).Scan(&newNode); err != nil {
				return err
			}
		}
		var err error
		saved, err = readNode(tx.QueryRowContext(ctx, `INSERT INTO relay_nodes(id,name,address,region,cert_sha256,enabled)
			VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,address=excluded.address,
			region=excluded.region,cert_sha256=excluded.cert_sha256,enabled=excluded.enabled,
			health_json=CASE WHEN address=excluded.address AND cert_sha256 IS excluded.cert_sha256 AND enabled=excluded.enabled
			THEN health_json ELSE '{}' END RETURNING `+nodeFields,
			node.ID, node.Name, node.Address, node.Region, node.CertSHA256, node.Enabled))
		if err != nil {
			return err
		}
		if newNode {
			usageKey, err = s.provisionUsage(ctx, tx, saved.ID)
			if err != nil {
				return err
			}
			saved.UsageConfigured = true
		}
		return (audit.Log{Clock: s.Ring.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "service", ActorID: s.ServerID, Action: "relay.upsert", Target: node.ID})
	})
	if err != nil {
		return Node{}, "", err
	}
	return saved, usageKey, nil
}

var ErrUsageKeyConfigured = errors.New("relay usage key already configured or node missing")

func (s *Service) ProvisionUsage(ctx context.Context, id string) (string, error) {
	var key string
	err := store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var err error
		key, err = s.provisionUsage(ctx, tx, id)
		return err
	})
	if err != nil {
		return "", err
	}
	return key, nil
}

func (s *Service) provisionUsage(ctx context.Context, tx *sql.Tx, id string) (string, error) {
	var key [32]byte
	defer clear(key[:])
	if _, err := rand.Read(key[:]); err != nil {
		return "", err
	}
	encrypted := s.Ring.Cipher.Seal(key[:], secret.RelayUsageKeyAAD(id))
	result, err := tx.ExecContext(ctx, "UPDATE relay_nodes SET usage_key_ciphertext=? WHERE id=? AND usage_key_ciphertext IS NULL", encrypted, id)
	if err != nil {
		return "", err
	}
	count, err := result.RowsAffected()
	if err != nil {
		return "", err
	}
	if count == 0 {
		return "", ErrUsageKeyConfigured
	}
	if err := (audit.Log{Clock: s.Ring.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "service", ActorID: s.ServerID, Action: "relay.usage-key.create", Target: id}); err != nil {
		return "", err
	}
	return hex.EncodeToString(key[:]), nil
}

func (s *Service) Delete(ctx context.Context, id string) error {
	return store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var removed string
		if err := tx.QueryRowContext(ctx, `DELETE FROM relay_nodes WHERE id=? RETURNING id`, id).Scan(&removed); err != nil {
			return err
		}
		return (audit.Log{Clock: s.Ring.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "service", ActorID: s.ServerID, Action: "relay.delete", Target: removed})
	})
}

func (s *Service) SetEnabled(ctx context.Context, id string, enabled bool) error {
	return store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var changed string
		if err := tx.QueryRowContext(ctx, `UPDATE relay_nodes SET enabled=?,health_json=CASE WHEN enabled=? THEN health_json ELSE '{}' END
			WHERE id=? RETURNING id`, enabled, enabled, id).Scan(&changed); err != nil {
			return err
		}
		return (audit.Log{Clock: s.Ring.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "service", ActorID: s.ServerID,
			Action: "relay.enabled", Target: changed, Detail: map[string]any{"enabled": enabled}})
	})
}

func (s *Service) SetAutoUpdate(ctx context.Context, id string, enabled bool) error {
	return store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var changed string
		if err := tx.QueryRowContext(ctx, "UPDATE relay_nodes SET auto_update=? WHERE id=? RETURNING id", enabled, id).Scan(&changed); err != nil {
			return err
		}
		action := "relay.auto-update.disable"
		if enabled {
			action = "relay.auto-update.enable"
		}
		return (audit.Log{Clock: s.Ring.Clock}).Write(ctx, tx, audit.Entry{ActorKind: "service", ActorID: s.ServerID, Action: action, Target: changed})
	})
}

// Ready finds a specific usable node, or with no preference spreads hosts across the usable nodes,
// sending fewer to nodes that report more load. A node that announced its shutdown is not usable.
// A host keeps its node while the usable nodes and their reported load are unchanged.
func (s *Service) Ready(ctx context.Context, db store.DBTX, preferred, host string) (Node, error) {
	rows, err := db.QueryContext(ctx, `SELECT `+nodeFields+` FROM relay_nodes
		WHERE enabled=1 AND json_extract(health_json,'$.ticket')=1 AND json_extract(health_json,'$.checkedAt')>?
		AND (?='' OR id=?) ORDER BY id`, s.Ring.Clock.Now().Add(-healthLifetime).Unix(), preferred, preferred)
	if err != nil {
		return Node{}, err
	}
	defer rows.Close()
	now := s.Ring.Clock.Now()
	var chosen Node
	var best float64
	for rows.Next() {
		node, err := readNode(rows)
		if err != nil {
			return Node{}, err
		}
		share := 1.0
		if node.Beat.Fresh(now) {
			if node.Beat.Draining {
				continue
			}
			share = loadHalving / float64(loadHalving+node.Beat.Devices+node.Beat.Tunnels)
		}
		// Weighted rendezvous hashing: each node wins a host with probability proportional to its share.
		digest := sha256.Sum256([]byte(node.ID + "\x00" + host))
		draw := (float64(binary.BigEndian.Uint64(digest[:8])>>11) + 0.5) / (1 << 53)
		if score := -share / math.Log(draw); chosen.ID == "" || score > best {
			chosen, best = node, score
		}
	}
	if err := rows.Err(); err != nil {
		return Node{}, err
	}
	if chosen.ID == "" {
		return Node{}, sql.ErrNoRows
	}
	return chosen, nil
}

func (s *Service) Available(ctx context.Context) (bool, error) {
	_, err := s.Ready(ctx, s.DB, "", "")
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func (s *Service) Issue(ctx context.Context, tx *sql.Tx, node Node, kind wire.TicketKind,
	actor, target auth.Actor, defaults config.RelayPolicy) (wire.RelayTicketResponse, error) {
	if kind == wire.TicketHost {
		ticket, _, err := s.issue(ctx, tx, node, kind, actor.DeviceUUID, target.DeviceUUID)
		return ticket, err
	}
	return s.issueViewer(ctx, tx, node, actor.AccountID, actor.DeviceUUID, target.DeviceUUID, target.AccountID, defaults,
		s.Ring.Clock.Now().Add(viewerTicketTTL).Unix())
}

// IssueAssist signs both roles for an isolated relay address while billing the technician's account.
func (s *Service) IssueAssist(ctx context.Context, tx *sql.Tx, node Node, account, viewer, host string,
	defaults config.RelayPolicy, deadline int64) (wire.RelayTicketResponse, wire.RelayTicketResponse, error) {
	hostTicket, _, err := s.sign(ctx, tx, node, wire.TicketHost, host, "", "", 0, deadline)
	if err != nil {
		return wire.RelayTicketResponse{}, wire.RelayTicketResponse{}, err
	}
	viewerTicket, err := s.issueViewer(ctx, tx, node, account, viewer, host, "", defaults, deadline)
	return hostTicket, viewerTicket, err
}

func (s *Service) issueViewer(ctx context.Context, tx *sql.Tx, node Node, account, viewer, target, targetAccount string,
	defaults config.RelayPolicy, deadline int64) (wire.RelayTicketResponse, error) {
	overrides, err := ReadUsageOverrides(ctx, tx, account)
	if err != nil {
		return wire.RelayTicketResponse{}, err
	}
	policy := overrides.Apply(defaults)
	now := s.Ring.Clock.Now()
	day := protocol.UsageDay(now)
	if policy.DailyBytes > 0 {
		usage, err := AccountUsage(ctx, tx, account, day, day)
		if err != nil {
			return wire.RelayTicketResponse{}, err
		}
		if len(usage) > 0 && usage[0].Bytes() >= policy.DailyBytes {
			return wire.RelayTicketResponse{}, auth.Failure{Response: wire.ErrorResponse{Error: wire.APIError{
				Code: wire.CodeQuotaExceeded, Message: "本账号今日的平台中继流量已达到上限", RetryAfter: int((day+1)*86400 - now.Unix())}}}
		}
	}
	usage := node.UsageConfigured && slices.Contains(node.Health.Capabilities, "usage1")
	if policy.Kbps > 0 && !slices.Contains(node.Health.Capabilities, "rate1") || policy.DailyBytes > 0 && !usage {
		return wire.RelayTicketResponse{}, auth.Reject(wire.CodeRelayUnavailable, "此中继节点尚不支持已启用的用量策略")
	}
	var uid string
	if usage {
		uid, err = protocol.NewUsageID()
		if err != nil {
			return wire.RelayTicketResponse{}, err
		}
	}
	ticket, _, err := s.sign(ctx, tx, node, wire.TicketViewer, viewer, target, uid, policy.Kbps, deadline)
	if err != nil {
		return wire.RelayTicketResponse{}, err
	}
	if uid != "" {
		if _, err := tx.ExecContext(ctx, "INSERT INTO relay_usage_issues(uid,node,account,device,target,target_account,issued_day) VALUES(?,?,?,?,?,?,?)",
			uid, node.ID, account, viewer, target, targetAccount, day); err != nil {
			return wire.RelayTicketResponse{}, err
		}
	}
	return ticket, nil
}

func (s *Service) issue(ctx context.Context, tx *sql.Tx, node Node, kind wire.TicketKind, device, target string) (wire.RelayTicketResponse, string, error) {
	ttl := viewerTicketTTL
	if kind == wire.TicketHost {
		ttl = hostTicketTTL
	}
	return s.sign(ctx, tx, node, kind, device, target, "", 0, s.Ring.Clock.Now().Add(ttl).Unix())
}

func (s *Service) sign(ctx context.Context, tx *sql.Tx, node Node, kind wire.TicketKind,
	device, target, uid string, kbps, exp int64) (wire.RelayTicketResponse, string, error) {
	ticket, kid, err := s.Ring.SignTicketWithKeyID(ctx, tx, wire.RelayTicket{Version: 1, Issuer: s.ServerID,
		Node: node.ID, Kind: kind, DeviceUUID: device, Target: target, ExpiresAt: exp, Kbps: kbps, UsageID: uid})
	if err != nil {
		return wire.RelayTicketResponse{}, "", err
	}
	if target == "" {
		target = device
	}
	return wire.RelayTicketResponse{RelayRoute: wire.RelayRoute{Node: node.ID, Endpoint: node.Address,
		CertSHA256: node.CertSHA256, DeviceID: target, Ticket: ticket}, Exp: exp}, kid, nil
}
