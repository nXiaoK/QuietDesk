package kernel

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"quietdesk/account/wire"
)

const maxPendingReports = 32

// Store only the validated JSON inside the existing encrypted account state.
// Payload also identifies the exact snapshot acknowledged by the server.
type pendingConnectionReport struct {
	ID       string          `json:"id"`
	QueuedAt int64           `json:"queuedAt"`
	Payload  json.RawMessage `json:"payload"`
}

func (item pendingConnectionReport) expired(now int64) bool {
	return now-item.QueuedAt >= 86400 || item.QueuedAt > now+300
}

func (k *Kernel) reportsAllowedLocked(revision string) bool {
	return !k.closed && !k.loggingOut && k.phase == LoggedIn && k.client != nil && k.state.Account != nil &&
		revision != "" && k.state.ConnectionReportRevision == revision && k.state.Info.Features.ConnectionReports
}

// QueueConnectionReport never waits for a network operation. Each caller
// supplies the consent it captured when this particular attempt began.
func (k *Kernel) QueueConnectionReport(revision string, item wire.ConnectionReport) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if !k.reportsAllowedLocked(revision) {
		return Error{string(wire.CodeNotAllowed), "连接诊断未启用或授权已变化"}
	}
	item.Version = strings.TrimPrefix(k.metadata.AppVersion, "v")
	if !item.Valid() {
		item.Version = "unknown"
		if !item.Valid() {
			return ErrInvalid
		}
	}
	data, err := json.Marshal(item)
	if err != nil || len(data) > wire.MaxReportBytes {
		return ErrInvalid
	}
	now := k.clock.Now().Unix()
	queue := make([]pendingConnectionReport, 0, len(k.state.PendingReports)+1)
	for _, old := range k.state.PendingReports {
		if old.expired(now) {
			continue
		}
		if item.ReportID != old.ID {
			queue = append(queue, old)
			continue
		}
		var earlier wire.ConnectionReport
		if json.Unmarshal(old.Payload, &earlier) == nil {
			if earlier.StartedAt != item.StartedAt || earlier.Role != item.Role {
				return ErrInvalid
			}
			if earlier.Final() || (!item.Final() && (earlier.DurationMS > item.DurationMS || earlier.Result == "connected" && item.Result == "connecting")) {
				return nil
			}
		}
	}
	queue = append(queue, pendingConnectionReport{ID: item.ReportID, QueuedAt: now, Payload: data})
	if len(queue) > maxPendingReports {
		queue = queue[len(queue)-maxPendingReports:]
	}
	if err := k.saveReportsLocked(queue); err != nil {
		return err
	}
	k.startReportWorkerLocked()
	return nil
}

func (k *Kernel) saveReportsLocked(queue []pendingConnectionReport) error {
	next := k.state
	next.PendingReports = queue
	// No snapshot notification for internal outbox churn.
	if err := k.store.save(next); err != nil {
		return err
	}
	k.state = next
	return nil
}

func (k *Kernel) startReportWorkerLocked() {
	revision := k.state.ConnectionReportRevision
	if len(k.state.PendingReports) == 0 || k.reports.cancel != nil || !k.reportsAllowedLocked(revision) {
		return
	}
	ctx, cancel := context.WithCancel(k.work)
	active := k.sessionLocked(ctx)
	k.reports.serial++
	serial := k.reports.serial
	k.reports.cancel = cancel
	k.startLocked(func() { k.flushConnectionReports(active, revision, serial) })
}

func (k *Kernel) flushConnectionReports(active session, revision string, serial uint64) {
	k.mu.Lock()
	defer k.mu.Unlock()
	defer func() {
		if k.reports.serial == serial {
			k.reports.stop()
		}
	}()
	delay := 5 * time.Second
	for k.reports.serial == serial && k.sessionCurrentLocked(active) && k.reportsAllowedLocked(revision) && len(k.state.PendingReports) > 0 {
		pending := k.state.PendingReports[0]
		var item wire.ConnectionReport
		if pending.expired(k.clock.Now().Unix()) || json.Unmarshal(pending.Payload, &item) != nil || !item.Valid() {
			if k.saveReportsLocked(k.state.PendingReports[1:]) != nil {
				return
			}
			continue
		}
		k.mu.Unlock()
		ctx, cancel := context.WithTimeout(active.ctx, 6*time.Second)
		var receipt wire.OKResponse
		status, err := active.client.request(ctx, http.MethodPost, wire.ConnectionReportPath, item, &active.identity, &receipt)
		cancel()
		k.mu.Lock()
		if k.reports.serial != serial || !k.sessionCurrentLocked(active) || !k.reportsAllowedLocked(revision) {
			return
		}
		permanent := status >= 400 && status < 500 && status != http.StatusRequestTimeout && status != http.StatusTooManyRequests
		if permanent || err == nil && receipt.OK {
			// An end report may supersede an in-flight snapshot of the same attempt.
			if queue := k.state.PendingReports; len(queue) > 0 && bytes.Equal(queue[0].Payload, pending.Payload) {
				if k.saveReportsLocked(queue[1:]) != nil {
					return
				}
			}
			delay = 5 * time.Second
			continue
		}
		if status == http.StatusTooManyRequests {
			delay = max(delay, time.Minute)
		}
		k.mu.Unlock()
		k.sleep(active.ctx, delay)
		k.mu.Lock()
		delay = min(5*time.Minute, delay*2)
	}
}
