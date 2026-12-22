package retention

import (
	"context"
	"database/sql"
	"errors"
	"time"

	"quietdesk/account/wire"
	"quietdesk/server/internal/config"
	"quietdesk/server/internal/events"
	"quietdesk/server/internal/store"
)

type Status struct {
	Kind, Title string
	RanAt       int64
	Removed     int64
	Succeeded   bool
}

type operation struct {
	kind, title string
	prune       func(context.Context, *sql.Tx, time.Time, config.Settings) (int64, error)
}

var operations = [...]operation{
	{"audit", "审计与举报", pruneAudit},
	{"sessions", "连接记录", pruneSessions},
	{"events", "事件", pruneEvents},
	{"machine-health", "设备资产与健康", pruneMachineHealth},
	{"tokens", "失效令牌", pruneTokens},
}

func Last(ctx context.Context, db *sql.DB) ([]Status, error) {
	rows, err := db.QueryContext(ctx, "SELECT kind,ran_at,removed,success FROM ops_retention_status")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	byKind := make(map[string]Status, len(operations))
	for rows.Next() {
		var s Status
		if err := rows.Scan(&s.Kind, &s.RanAt, &s.Removed, &s.Succeeded); err != nil {
			return nil, err
		}
		byKind[s.Kind] = s
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	var result []Status
	for _, group := range operations {
		s := byKind[group.kind]
		s.Kind, s.Title = group.kind, group.title
		result = append(result, s)
	}
	return result, nil
}

func Sweep(ctx context.Context, db *sql.DB, now time.Time) error {
	settings, err := config.Read(ctx, db)
	if err != nil {
		return err
	}
	var failures error
	for _, group := range operations {
		err := store.Transaction(ctx, db, func(tx *sql.Tx) error {
			n, err := group.prune(ctx, tx, now, settings)
			if err != nil {
				return err
			}
			return record(ctx, tx, group.kind, now.Unix(), n, true)
		})
		if err != nil {
			failures = errors.Join(failures, err, record(ctx, db, group.kind, now.Unix(), 0, false))
		}
	}
	return failures
}

func record(ctx context.Context, db store.DBTX, kind string, at, removed int64, ok bool) error {
	_, err := db.ExecContext(ctx, `INSERT INTO ops_retention_status(kind,ran_at,removed,success) VALUES(?,?,?,?)
		ON CONFLICT(kind) DO UPDATE SET ran_at=excluded.ran_at,removed=excluded.removed,success=excluded.success`,
		kind, at, removed, ok)
	return err
}

func pruneAudit(ctx context.Context, tx *sql.Tx, now time.Time, settings config.Settings) (int64, error) {
	cutoff := now.Unix() - int64(settings.AuditDays)*86400
	removed, err := remove(ctx, tx, "DELETE FROM organization_event_archive WHERE expires_at<=?", now.Unix())
	if err != nil {
		return 0, err
	}
	for _, query := range []string{
		"DELETE FROM audit WHERE at<=?",
		"DELETE FROM organization_webhooks WHERE revoked_at<=?",
		"DELETE FROM organization_access_requests WHERE expires_at<=?",
		"DELETE FROM organization_delegations WHERE min(ends_at, COALESCE(revoked_at,ends_at))<=?",
		"DELETE FROM hs_migration_batches WHERE finished_at<=?",
		"DELETE FROM reports WHERE created_at<=?",
	} {
		count, err := remove(ctx, tx, query, cutoff)
		if err != nil {
			return 0, err
		}
		removed += count
	}
	quota, err := remove(ctx, tx, "DELETE FROM report_usage WHERE at<=?", now.Add(-24*time.Hour).Unix())
	return removed + quota, err
}

func pruneSessions(ctx context.Context, tx *sql.Tx, now time.Time, settings config.Settings) (int64, error) {
	cutoff := now.Unix() - int64(settings.ConnectionDays())*86400
	n, err := remove(ctx, tx, `DELETE FROM sessions WHERE state='ended' AND ended_at<=? AND COALESCE(bad_secret_at,0)<=?`,
		cutoff, now.Unix()-86400)
	if err != nil {
		return 0, err
	}
	m, err := remove(ctx, tx, "DELETE FROM account_sessions WHERE ended_at<=?", cutoff)
	if err != nil {
		return 0, err
	}
	reports, err := remove(ctx, tx, "DELETE FROM connection_reports WHERE received_at<=?", max(cutoff, now.Unix()-14*86400))
	return n + m + reports, err
}

func pruneEvents(ctx context.Context, tx *sql.Tx, now time.Time, settings config.Settings) (int64, error) {
	old, err := remove(ctx, tx, "DELETE FROM client_incident_counts WHERE day<=?", now.Unix()/86400-14)
	if err != nil {
		return 0, err
	}
	n, err := events.Retain(ctx, tx, now.Unix()-int64(settings.EventHours)*3600)
	return old + n, err
}

func pruneMachineHealth(ctx context.Context, tx *sql.Tx, now time.Time, _ config.Settings) (int64, error) {
	result, err := tx.ExecContext(ctx, `UPDATE organization_machine_health
		SET collected_at=0,received_at=0,inventory='',inventory_hash='',disk_free=NULL
		WHERE received_at>0 AND received_at<=?`, now.Add(-30*24*time.Hour).Unix())
	if err != nil {
		return 0, err
	}
	return result.RowsAffected()
}

func pruneTokens(ctx context.Context, tx *sql.Tx, now time.Time, settings config.Settings) (int64, error) {
	cutoff := now.Unix() - int64(settings.TokenHours)*3600
	statements := []struct {
		sql  string
		args []any
	}{
		{"DELETE FROM email_codes WHERE expires_at<=?", []any{cutoff}},
		{"DELETE FROM enroll_tokens WHERE expires_at<=? OR used_at<=?", []any{cutoff, cutoff}},
		{"DELETE FROM oidc_flows WHERE expires_at<=?", []any{now.Unix()}},
		{"DELETE FROM oidc_pending WHERE expires_at<=?", []any{now.Unix()}},
		{"DELETE FROM web_links WHERE expires_at<=? OR used_at<=?", []any{cutoff, cutoff}},
		{"DELETE FROM device_codes WHERE expires_at<=?", []any{cutoff}},
		{"DELETE FROM device_approvals WHERE expires_at<=?", []any{cutoff}},
		{"DELETE FROM invites WHERE expires_at<=? OR exhausted_at<=?", []any{cutoff, cutoff}},
		{"DELETE FROM web_sessions WHERE expires_at<=? OR last_seen_at<=?", []any{cutoff, cutoff - 12*3600}},
		{"DELETE FROM organization_grants WHERE expires_at<=?", []any{now.Unix()}},
		{"DELETE FROM organization_integration_keys WHERE expires_at<=?", []any{now.Unix()}},
		{"DELETE FROM organization_management_tokens WHERE expires_at<=?", []any{now.Unix()}},
		// The live session still needs its expired record to keep the one-time decision final.
		{`DELETE FROM session_notes WHERE expires_at<=? AND EXISTS
			(SELECT 1 FROM sessions WHERE id=session_notes.session_id AND state='ended')`, []any{now.Unix()}},
		{"DELETE FROM browser_host_sessions WHERE expires_at<=?", []any{now.Unix()}},
		{"DELETE FROM request_nonces WHERE expires_ns<=?", []any{now.UnixNano()}},
		{"DELETE FROM wake_jobs WHERE expires<=?", []any{now.Add(-24 * time.Hour).Unix()}},
		{"DELETE FROM public_derp_usage_series WHERE day<=?", []any{now.Unix()/86400 - wire.PublicDERPUsageDays}},
	}
	var removed int64
	for _, statement := range statements {
		count, err := remove(ctx, tx, statement.sql, statement.args...)
		if err != nil {
			return 0, err
		}
		removed += count
	}
	return removed, nil
}

func remove(ctx context.Context, tx *sql.Tx, statement string, args ...any) (int64, error) {
	result, err := tx.ExecContext(ctx, statement, args...)
	if err != nil {
		return 0, err
	}
	return result.RowsAffected()
}
