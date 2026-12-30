package relay

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"runtime"
	"strings"
	"sync/atomic"
	"time"
)

type usageReporter struct {
	wakeExchange  chan struct{}
	node          string
	url           string
	key           []byte
	boot          string
	client        *http.Client
	updates       *NodeUpdates
	proxy         managementProxy
	lastHeartbeat atomic.Int64
	lastUDP       atomic.Pointer[udpSample]
}

func newUsageReporter(cfg Config) (*usageReporter, error) {
	if cfg.UsageURL == "" && len(cfg.UsageKey) == 0 {
		return nil, nil
	}
	u, err := url.Parse(cfg.UsageURL)
	if err != nil || len(cfg.UsageURL) > 2048 || u.Scheme != "https" || u.Hostname() == "" || u.User != nil ||
		u.EscapedPath() != UsagePath || u.RawQuery != "" || u.ForceQuery || strings.ContainsRune(cfg.UsageURL, '#') ||
		len(cfg.UsageKey) != 32 || len(cfg.TicketKeys) == 0 {
		return nil, errors.New("usage reporting requires an HTTPS usage URL, a 32-byte private key and ticket configuration")
	}
	boot, err := NewUsageID()
	if err != nil {
		return nil, err
	}
	r := &usageReporter{wakeExchange: make(chan struct{}, 1), node: cfg.NodeID, url: cfg.UsageURL, key: bytes.Clone(cfg.UsageKey), boot: boot, updates: cfg.Updates}
	if err := r.proxy.init(cfg, u); err != nil {
		return nil, err
	}
	transport := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}}
	if cfg.usageClient != nil {
		// Test servers may supply private trust roots.
		transport = cfg.usageClient.Transport.(*http.Transport).Clone()
	}
	transport.Proxy = r.proxy.route
	r.client = &http.Client{
		Timeout: 5 * time.Second, Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return r, nil
}

const (
	heartbeatInterval = 30 * time.Second
	heartbeatBackoff  = 5 * time.Minute
)

func (r *usageReporter) run(ctx context.Context, book *meterBook, load func() Snapshot, restartWhenIdle func() bool) {
	var recheck <-chan struct{}
	if r.updates != nil {
		defer r.updates.downloads.Wait()
		recheck = r.updates.recheck
	}
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	beat := time.NewTimer(time.Second)
	defer beat.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-recheck:
			beat.Reset(0)
		case <-beat.C:
			request, cancel := context.WithTimeout(ctx, 10*time.Second)
			// An account server that predates heartbeats is asked again only occasionally.
			offer, err := r.sendHeartbeat(request, load(), false)
			if err == nil {
				if r.updates != nil {
					r.updates.reconcile(ctx, offer, r, restartWhenIdle)
				}
				beat.Reset(heartbeatInterval)
			} else if r.updates != nil && r.updates.Status() == "waiting_idle" {
				beat.Reset(heartbeatInterval)
			} else {
				beat.Reset(heartbeatBackoff)
			}
			cancel()
		case <-ticker.C:
			report, cancel := context.WithTimeout(ctx, 50*time.Second)
			_ = r.report(report, book)
			cancel()
		}
	}
}

func (r *usageReporter) report(ctx context.Context, book *meterBook) error {
	now := time.Now()
	pending := book.snapshot(now)
	for len(pending) != 0 {
		batch := pending[:min(len(pending), UsageMaxBatch)]
		payload := UsageReport{Version: 1, Boot: r.boot, Records: make([]UsageRecord, 0, len(batch))}
		for _, record := range batch {
			payload.Records = append(payload.Records, record.row)
		}
		if err := r.send(ctx, payload); err != nil {
			return err
		}
		book.acknowledge(batch, now.Unix())
		pending = pending[len(batch):]
	}
	return nil
}

func (r *usageReporter) heartbeat(ctx context.Context, load Snapshot, draining bool) error {
	_, err := r.sendHeartbeat(ctx, load, draining)
	return err
}

func (r *usageReporter) sendHeartbeat(ctx context.Context, load Snapshot, draining bool) (json.RawMessage, error) {
	beat := Heartbeat{Version: 1, Boot: r.boot, RelayVersion: NormalizedServerVersion(), Platform: runtime.GOOS + "-" + runtime.GOARCH,
		SlotsUsed: load.SlotsUsed, SlotCapacity: load.SlotCapacity, SlotRejections: load.SlotRejections, PendingTunnels: load.PendingTunnels,
		ForwardedDatagramBytes: load.ForwardedDatagramBytes, RateLimitedDatagrams: load.RateLimitedDatagrams,
		Devices: min(load.OnlineDevices, heartbeatMaxCount), Tunnels: min(load.ActiveTunnels+load.DatagramSessions, heartbeatMaxCount), Draining: draining}
	if r.updates != nil {
		beat.ManagedUpdate = true
		beat.UpdateStatus, beat.UpdateDetail = r.updates.report()
	}
	beat.ProxyRoute, beat.ProxyIssue = ProxyRouteID(r.proxy.state.Address), r.proxy.issue
	sample := udpSample{at: time.Now(), load: load}
	if !draining {
		beat.UDPHealth = sample.healthSince(r.lastUDP.Load())
	}
	target := strings.TrimSuffix(r.url, UsagePath) + HeartbeatPath
	reply, err := r.post(ctx, r.client, target, heartbeatMACLabel, beat, MaxRelayManifestBytes+1024)
	if err == nil && !draining {
		r.lastUDP.Store(&sample)
		if reply.ManagementProxy != nil {
			r.applyProxy(ctx, target, beat, &reply)
		}
		if r.proxy.issue == "" {
			r.lastHeartbeat.Store(time.Now().Unix())
		}
	}
	return reply.Update, err
}

func (r *usageReporter) send(ctx context.Context, report UsageReport) error {
	_, err := r.post(ctx, r.client, r.url, usageMACLabel, report, 1024)
	return err
}

func (r *usageReporter) signedPost(ctx context.Context, target, label string, payload any) (*http.Request, error) {
	body, err := json.Marshal(payload)
	// Proxy trials can add fields after the first send. Drop only this optional
	// extension before signing if it would exceed an old manager's body limit.
	if beat, ok := payload.(Heartbeat); ok && beat.UDPHealth != nil && len(body) > heartbeatMaxBytes {
		beat.UDPHealth = nil
		body, err = json.Marshal(beat)
	}
	if err != nil {
		return nil, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, target, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	request.Header.Set("Content-Type", "application/json")
	if err := signUsage(request.Header, label, r.key, body, r.node, time.Now()); err != nil {
		return nil, err
	}
	return request, nil
}

func (r *usageReporter) post(ctx context.Context, client *http.Client, target, label string, payload any, limit int64) (HeartbeatReply, error) {
	var ack HeartbeatReply
	request, err := r.signedPost(ctx, target, label, payload)
	if err != nil {
		return ack, err
	}
	response, err := client.Do(request)
	if err != nil {
		return ack, errors.New("relay usage request failed")
	}
	defer response.Body.Close()
	reply, err := io.ReadAll(io.LimitReader(response.Body, limit+1))
	if response.StatusCode != http.StatusOK || err != nil || int64(len(reply)) > limit || json.Unmarshal(reply, &ack) != nil || !ack.OK {
		return HeartbeatReply{}, errors.New("relay usage request was not acknowledged")
	}
	return ack, nil
}
