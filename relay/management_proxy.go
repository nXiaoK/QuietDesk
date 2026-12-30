package relay

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
)

// An empty policy means direct. Only a proxy address (never credentials, a
// request path or another management origin) may travel in a heartbeat reply.
var ErrManagementProxy = errors.New("expected an HTTP, HTTPS or SOCKS5 proxy URL with host and port and no credentials")

func NormalizeManagementProxy(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	if len(raw) > 320 || strings.ContainsAny(raw, "?#%") {
		return "", ErrManagementProxy
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil || u.Opaque != "" ||
		(u.Path != "" && u.Path != "/") || (u.Scheme != "http" && u.Scheme != "https" && u.Scheme != "socks5" && u.Scheme != "socks5h") {
		return "", ErrManagementProxy
	}
	host := strings.ToLower(u.Hostname())
	port, err := strconv.ParseUint(u.Port(), 10, 16)
	if err != nil || port == 0 || len(host) > 253 {
		return "", ErrManagementProxy
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		host = ip.String()
	} else {
		for _, label := range strings.Split(host, ".") {
			if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
				return "", ErrManagementProxy
			}
			for _, c := range label {
				if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
					return "", ErrManagementProxy
				}
			}
		}
	}
	// Both the installer (curl) and the Go transport must resolve the
	// management hostname through the SOCKS proxy.
	if u.Scheme == "socks5" {
		u.Scheme = "socks5h"
	}
	return u.Scheme + "://" + net.JoinHostPort(host, strconv.Itoa(int(port))), nil
}

func ProxyRouteID(address string) string {
	if address == "" {
		return "direct"
	}
	sum := sha256.Sum256([]byte(address))
	return hex.EncodeToString(sum[:16])
}

const proxyStateFile = "management-proxy.json"

// Only the reporter changes a route. An in-flight download may still be using
// the same transport. Go keys pooled HTTPS connections by proxy and origin.
type managementProxy struct {
	active atomic.Pointer[url.URL]
	state  proxyState
	issue  string
}

type proxyState struct {
	Node      string `json:"node"`
	Origin    string `json:"usageURL"`
	Bootstrap string `json:"bootstrap"`
	Address   string `json:"address"`
}

func (p *managementProxy) route(*http.Request) (*url.URL, error) {
	return p.active.Load(), nil
}

func (p *managementProxy) init(cfg Config, origin *url.URL) error {
	var initial *url.URL
	var err error
	switch cfg.ManagementProxy {
	case "":
		initial, err = http.ProxyFromEnvironment(&http.Request{URL: origin})
	case "direct":
	default:
		var address string
		address, err = NormalizeManagementProxy(cfg.ManagementProxy)
		if err == nil {
			initial, err = url.Parse(address)
		}
	}
	if err != nil {
		return ErrManagementProxy
	}
	// Never include local proxy credentials in the journal or heartbeat.
	var address string
	if initial != nil {
		address = initial.Scheme + "://" + initial.Host
	}
	// Explicit direct mode must override a saved route even when the previous
	// environment also had no proxy. A new issuer must start with a clean route.
	binding := cfg.TicketIssuer + "\n" + cfg.ProxyEpoch + "\n" + cfg.ManagementProxy + "\n" + address
	p.state = proxyState{Node: cfg.NodeID, Origin: cfg.UsageURL, Bootstrap: ProxyRouteID(binding), Address: address}
	if cfg.Updates != nil {
		var saved proxyState
		data, err := ReadPrivateFile(filepath.Join(cfg.Updates.dir, proxyStateFile), 4096)
		if err == nil && json.Unmarshal(data, &saved) == nil && saved.Node == p.state.Node &&
			saved.Origin == cfg.UsageURL && saved.Bootstrap == p.state.Bootstrap {
			if valid, err := NormalizeManagementProxy(saved.Address); err == nil && valid == saved.Address {
				p.state = saved
				initial = nil
				if valid != "" {
					initial, _ = url.Parse(valid)
				}
			}
		} else if err != nil && !os.IsNotExist(err) {
			p.issue = "storage"
		}
	}
	p.active.Store(initial)
	return nil
}

// Test the exact signed, TLS-verified heartbeat over the proposed path before
// switching. Require the manager to confirm the same policy on that path too.
// A rejected change never makes the node unreachable for the next correction.
func (r *usageReporter) applyProxy(ctx context.Context, target string, beat Heartbeat, reply *HeartbeatReply) {
	p := &r.proxy
	desired := *reply.ManagementProxy
	address, err := NormalizeManagementProxy(desired)
	if err != nil {
		p.issue = "invalid"
		return
	}
	if address == p.state.Address {
		p.issue = ""
		return
	}
	var candidate *url.URL
	if address != "" {
		candidate, _ = url.Parse(address)
	}
	transport := r.client.Transport.(*http.Transport).Clone()
	transport.Proxy = http.ProxyURL(candidate)
	trial := *r.client
	trial.Transport = transport
	defer trial.CloseIdleConnections()
	ack, err := r.post(ctx, &trial, target, heartbeatMACLabel, beat, MaxRelayManifestBytes+1024)
	// The second authenticated heartbeat can also withdraw a pending update.
	if err == nil {
		reply.Update = ack.Update
	}
	if err != nil || ack.ManagementProxy == nil || *ack.ManagementProxy != desired {
		p.issue = "unreachable"
		return
	}
	next := p.state
	next.Address = address
	if r.updates != nil {
		raw, err := json.Marshal(next)
		if err != nil || atomicUpdateFile(r.updates.dir, proxyStateFile, raw) != nil {
			p.issue = "storage"
			return
		}
	}
	p.state, p.issue = next, ""
	p.active.Store(candidate)
	r.client.CloseIdleConnections()
}
