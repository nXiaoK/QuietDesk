package relay

import (
	"context"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
	"quietdesk/server/internal/auth"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/secret"
	"quietdesk/server/internal/store"
)

var (
	ErrUsageSignature    = auth.Reject(wire.CodeBadSignature, "中继用量签名无效")
	errUsageReplay       = auth.Reject(wire.CodeReplay, "中继用量请求已提交")
	errUsageFormat       = auth.Reject(wire.CodeBadRequest, "中继用量数据无效")
	errUpdateUnavailable = auth.Reject(wire.CodeNotFound, "中继程序更新不可用")
)

type UsageOverrides struct {
	Kbps, DailyBytes *int64
}

func (overrides UsageOverrides) Apply(defaults config.RelayPolicy) config.RelayPolicy {
	if overrides.Kbps != nil {
		defaults.Kbps = *overrides.Kbps
	}
	if overrides.DailyBytes != nil {
		defaults.DailyBytes = *overrides.DailyBytes
	}
	return defaults
}

func ReadUsageOverrides(ctx context.Context, db store.DBTX, account string) (UsageOverrides, error) {
	var overrides UsageOverrides
	err := db.QueryRowContext(ctx, "SELECT relay_rate_kbps,relay_daily_bytes FROM accounts WHERE id=?", account).Scan(&overrides.Kbps, &overrides.DailyBytes)
	return overrides, err
}

type DailyUsage struct {
	Day, TCP, UDP, Seconds int64
}

func (u DailyUsage) Date() string { return time.Unix(u.Day*86400, 0).UTC().Format(time.DateOnly) }
func (u DailyUsage) Bytes() int64 { return SumUsage(u.TCP, u.UDP) }
func SumUsage(first, second int64) int64 {
	return first + min(second, math.MaxInt64-first)
}

func usageDays(rows *sql.Rows) ([]DailyUsage, error) {
	defer rows.Close()
	var days []DailyUsage
	for rows.Next() {
		var row DailyUsage
		if err := rows.Scan(&row.Day, &row.TCP, &row.UDP, &row.Seconds); err != nil {
			return nil, err
		}
		if len(days) == 0 || days[len(days)-1].Day != row.Day {
			days = append(days, row)
		} else {
			day := &days[len(days)-1]
			day.TCP, day.UDP, day.Seconds = SumUsage(day.TCP, row.TCP), SumUsage(day.UDP, row.UDP), SumUsage(day.Seconds, row.Seconds)
		}
	}
	return days, rows.Err()
}

func AccountUsage(ctx context.Context, db store.DBTX, account string, earliest, latest int64) ([]DailyUsage, error) {
	rows, err := db.QueryContext(ctx, `SELECT day,tcp,udp,seconds FROM relay_usage_daily WHERE account=? AND day BETWEEN ? AND ? ORDER BY day DESC`,
		account, earliest, latest)
	if err != nil {
		return nil, err
	}
	return usageDays(rows)
}

func (s *Service) NodeUsage(ctx context.Context, id string, day int64) (DailyUsage, error) {
	rows, err := s.DB.QueryContext(ctx, `SELECT day,tcp,udp,seconds FROM relay_usage_daily WHERE node=? AND day=?`, id, day)
	if err != nil {
		return DailyUsage{}, err
	}
	days, err := usageDays(rows)
	if err != nil || len(days) == 0 {
		return DailyUsage{Day: day}, err
	}
	return days[0], nil
}

const mergeDailyUsage = `ON CONFLICT(node,account,day) DO UPDATE SET
    tcp=tcp+min(excluded.tcp,9223372036854775807-tcp),
    udp=udp+min(excluded.udp,9223372036854775807-udp),
    seconds=seconds+min(excluded.seconds,9223372036854775807-seconds)`

// DeleteAccountUsage removes identifying usage rows and preserves opaque receipts for delayed retries.
func DeleteAccountUsage(ctx context.Context, tx *sql.Tx, account string) error {
	if _, err := tx.ExecContext(ctx, "DELETE FROM relay_usage_series WHERE uid IN (SELECT uid FROM relay_usage_issues WHERE account=?)", account); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO relay_usage_daily(node,account,day,tcp,udp,seconds)
        SELECT node,'',day,tcp,udp,seconds FROM relay_usage_daily WHERE account=? `+mergeDailyUsage, account); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM relay_usage_daily WHERE account=?", account); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, "UPDATE relay_usage_issues SET account='',device='',target='',target_account='' WHERE account=?", account); err != nil {
		return err
	}
	_, err := tx.ExecContext(ctx, "UPDATE relay_usage_issues SET target='',target_account='' WHERE target_account=?", account)
	return err
}

// admit authenticates a node request with its usage key and records its nonce.
// decode runs between the two so a malformed body does not consume the nonce.
func (s *Service) admit(ctx context.Context, tx *sql.Tx, identity protocol.UsageAuth, body []byte,
	verify func(protocol.UsageAuth, []byte, []byte) bool, decode func() error) error {
	now := s.Ring.Clock.Now()
	if !identity.ValidAt(now) {
		return ErrUsageSignature
	}
	var encrypted []byte
	err := tx.QueryRowContext(ctx, "SELECT usage_key_ciphertext FROM relay_nodes WHERE id=?", identity.Node).Scan(&encrypted)
	if errors.Is(err, sql.ErrNoRows) || err == nil && len(encrypted) == 0 {
		return ErrUsageSignature
	}
	if err != nil {
		return err
	}
	key, err := s.Ring.Cipher.Open(encrypted, secret.RelayUsageKeyAAD(identity.Node))
	if err != nil || len(key) != 32 {
		return ErrUsageSignature
	}
	defer clear(key)
	if !verify(identity, key, body) {
		return ErrUsageSignature
	}
	if decode() != nil {
		return errUsageFormat
	}
	if _, err := tx.ExecContext(ctx, "DELETE FROM relay_usage_nonces WHERE valid_until<?", now.Unix()); err != nil {
		return err
	}
	result, err := tx.ExecContext(ctx, `INSERT INTO relay_usage_nonces(node,nonce,valid_until) VALUES(?,?,?) ON CONFLICT DO NOTHING`,
		identity.Node, identity.Nonce, identity.Time+int64(protocol.UsageWindow/time.Second))
	if err != nil {
		return err
	}
	count, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if count == 0 {
		return errUsageReplay
	}
	return nil
}

// AcceptHeartbeat records the authenticated report before issuing an offer under the node's current policy.
func (s *Service) AcceptHeartbeat(ctx context.Context, identity protocol.UsageAuth, body []byte) (protocol.HeartbeatReply, error) {
	var reply protocol.HeartbeatReply
	var note string
	err := store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var beat protocol.Heartbeat
		if err := s.admit(ctx, tx, identity, body, protocol.UsageAuth.VerifyHeartbeat, func() (err error) {
			beat, err = protocol.DecodeHeartbeat(body)
			return err
		}); err != nil {
			return err
		}
		state := Beat{At: s.Ring.Clock.Now().Unix(), Devices: beat.Devices, Tunnels: beat.Tunnels, Draining: beat.Draining,
			SlotsUsed: beat.SlotsUsed, SlotCapacity: beat.SlotCapacity, SlotRejections: beat.SlotRejections, PendingTunnels: beat.PendingTunnels,
			ForwardedDatagramBytes: beat.ForwardedDatagramBytes, RateLimitedDatagrams: beat.RateLimitedDatagrams,
			UDPHealth:    beat.UDPHealth,
			RelayVersion: beat.RelayVersion, Platform: beat.Platform, ManagedUpdate: beat.ManagedUpdate, UpdateStatus: beat.UpdateStatus, UpdateDetail: beat.UpdateDetail,
			ProxyRoute: beat.ProxyRoute, ProxyIssue: beat.ProxyIssue}
		raw, err := json.Marshal(state)
		if err != nil {
			return err
		}
		var enabled, automatic bool
		var target string
		var proxy *string
		if err := tx.QueryRowContext(ctx, "UPDATE relay_nodes SET heartbeat_json=? WHERE id=? RETURNING enabled,auto_update,manual_update_version,management_proxy", string(raw), identity.Node).Scan(&enabled, &automatic, &target, &proxy); err != nil {
			return err
		}
		// Download and staging are not installation. Wait for the new worker's signed heartbeat.
		if target != "" && (state.RelayVersion == target || protocol.IsNewerRelayVersion(state.RelayVersion, target)) {
			if _, err := tx.ExecContext(ctx, "UPDATE relay_nodes SET manual_update_version='' WHERE id=?", identity.Node); err != nil {
				return err
			}
			target = ""
		}
		if enabled && (automatic || target != "") && s.Updates != nil {
			reply.Update = s.Updates.offer(state, automatic, target)
		}
		if enabled && !state.Draining && state.ProxyRoute != "" {
			reply.ManagementProxy = proxy
		}
		note = beatSummary(state) + "；" + s.Updates.decision(state, enabled, automatic, target, len(reply.Update) != 0)
		return nil
	})
	if err == nil {
		reply.OK = true
		s.Log.state(identity.Node, note)
	}
	return reply, err
}

func (s *Service) OpenNodeUpdate(ctx context.Context, identity protocol.UsageAuth, body []byte) (file *os.File, size int64, err error) {
	var download struct {
		SHA256 string `json:"sha256"`
	}
	err = store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		if err := s.admit(ctx, tx, identity, body, protocol.UsageAuth.VerifyUpdateDownload, func() error {
			if json.Unmarshal(body, &download) != nil || len(download.SHA256) != 64 {
				return errUsageFormat
			}
			_, err := hex.DecodeString(download.SHA256)
			return err
		}); err != nil {
			return err
		}
		node, err := readNode(tx.QueryRowContext(ctx, "SELECT "+nodeFields+" FROM relay_nodes WHERE id=?", identity.Node))
		if err != nil {
			return err
		}
		if !node.Enabled || !node.Beat.Fresh(s.Ring.Clock.Now()) || s.Updates == nil {
			return errUpdateUnavailable
		}
		file, size, err = s.Updates.openUpdate(node, download.SHA256)
		return err
	})
	if err != nil && file != nil {
		file.Close()
		file = nil
	}
	if err == nil {
		s.Log.Add(identity.Node, fmt.Sprintf("节点请求下载更新程序，管理端开始传输 %d 字节", size))
	} else if len(download.SHA256) == 64 {
		s.Log.Add(identity.Node, "节点请求下载更新程序，管理端已拒绝：节点已停用、心跳过期、未获授权或版本已变化")
	}
	return
}

func (s *Service) AcceptUsage(ctx context.Context, identity protocol.UsageAuth, body []byte) error {
	return store.Transaction(ctx, s.DB, func(tx *sql.Tx) error {
		var report protocol.UsageReport
		if err := s.admit(ctx, tx, identity, body, protocol.UsageAuth.Verify, func() (err error) {
			report, err = protocol.DecodeUsageReport(body, identity)
			return err
		}); err != nil {
			return err
		}
		for _, row := range report.Records {
			if err := addUsageRecord(ctx, tx, identity.Node, report.Boot, row); err != nil {
				return err
			}
		}
		return nil
	})
}

func addUsageRecord(ctx context.Context, tx *sql.Tx, node, boot string, row protocol.UsageRecord) error {
	var account, device, target string
	var issued int64
	err := tx.QueryRowContext(ctx, "SELECT account,device,target,issued_day FROM relay_usage_issues WHERE uid=? AND node=?", row.UID, node).
		Scan(&account, &device, &target, &issued)
	if errors.Is(err, sql.ErrNoRows) || err == nil && (row.Day+1 < issued ||
		account != "" && (row.Device != device || target != "" && row.Target != target)) {
		return errUsageFormat
	}
	if err != nil {
		return err
	}
	if account == "" {
		return nil
	}
	var previous DailyUsage
	err = tx.QueryRowContext(ctx, "SELECT tcp,udp,seconds FROM relay_usage_series WHERE node=? AND boot=? AND uid=? AND day=?",
		node, boot, row.UID, row.Day).Scan(&previous.TCP, &previous.UDP, &previous.Seconds)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if row.TCP <= previous.TCP && row.UDP <= previous.UDP && row.Seconds <= previous.Seconds {
		return nil
	}
	if row.TCP < previous.TCP || row.UDP < previous.UDP || row.Seconds < previous.Seconds {
		return errUsageFormat
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO relay_usage_series(node,boot,uid,day,tcp,udp,seconds) VALUES(?,?,?,?,?,?,?)
		ON CONFLICT(node,boot,uid,day) DO UPDATE SET tcp=excluded.tcp,udp=excluded.udp,seconds=excluded.seconds`,
		node, boot, row.UID, row.Day, row.TCP, row.UDP, row.Seconds); err != nil {
		return err
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO relay_usage_daily(node,account,day,tcp,udp,seconds) VALUES(?,?,?,?,?,?) `+mergeDailyUsage,
		node, account, row.Day, row.TCP-previous.TCP, row.UDP-previous.UDP, row.Seconds-previous.Seconds)
	return err
}
