package kernel

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"time"

	"quietdesk/account/wire"
	protocol "quietdesk/relay"
)

// A shared endpoint is supplied by another account. Resolve it once, reject
// mixed public/private results, then authenticate both the original hostname
// and the leaf explicitly pinned by the authorized directory.
func (k *Kernel) dialExchange(ctx context.Context, route wire.RelayRoute) (net.Conn, error) {
	if k.requireOutboundProxy || route.CertSHA256 == nil || !wire.ValidRelaySHA256(*route.CertSHA256) || !validRelayEndpoint(route.Endpoint) {
		return nil, ErrInvalid
	}
	u, _ := url.Parse(route.Endpoint)
	port, _ := strconv.Atoi(u.Port())
	ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", u.Hostname())
	if err != nil || len(ips) == 0 {
		return nil, ErrNotFound
	}
	for _, addr := range ips {
		ip := addr.Unmap()
		if _, ok := (wire.PublicDirectEndpoint{IP: ip.String(), Port: port}).Canonical(); !ok && !(k.loopback && ip.IsLoopback() && ip.Zone() == "") {
			return nil, ErrInvalid
		}
	}
	dialer := tls.Dialer{Config: &tls.Config{
		MinVersion: tls.VersionTLS12, ServerName: u.Hostname(),
		// The node may use a private CA. Verify against its exact leaf below.
		InsecureSkipVerify: true,
		VerifyConnection: func(st tls.ConnectionState) error {
			if len(st.PeerCertificates) == 0 {
				return ErrInvalid
			}
			leaf := st.PeerCertificates[0]
			sum := sha256.Sum256(leaf.Raw)
			if hex.EncodeToString(sum[:]) != *route.CertSHA256 {
				return ErrInvalid
			}
			roots := x509.NewCertPool()
			roots.AddCert(leaf)
			_, err := leaf.Verify(x509.VerifyOptions{Roots: roots, DNSName: u.Hostname(), KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}})
			return err
		},
	}}
	for _, addr := range ips {
		var c net.Conn
		c, err = dialer.DialContext(ctx, "tcp", net.JoinHostPort(addr.Unmap().String(), u.Port()))
		if err == nil {
			return c, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return nil, err
}

func (k *Kernel) sampleExchange(ctx context.Context, route wire.RelayRoute, expectedBoot string) (wire.ExchangeSample, error) {
	var sample wire.ExchangeSample
	var sum, variation, prev int64
	var successes int
	var boot string
	const tries = 3
	for attempt := 0; attempt < tries && ctx.Err() == nil; attempt++ {
		probe, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		c, err := k.dialExchange(probe, route)
		if err != nil {
			cancel()
			continue
		}
		stop := context.AfterFunc(probe, func() { c.Close() })
		nonce, err := protocol.NewUsageID()
		start := time.Now()
		var result protocol.Message
		if err == nil {
			err = protocol.WriteMessage(c, protocol.Message{Op: "info", Ticket: &route.Ticket, ExchangeNonce: nonce, Capabilities: []string{"exchange2", "exchangeQuality1"}})
		}
		if err == nil {
			result, err = protocol.ReadMessage(c)
		}
		rtt := max(int64(1), time.Since(start).Microseconds())
		stop()
		c.Close()
		cancel()
		if err != nil {
			continue
		}
		if result.Op != "nodeInfo" || !slices.Contains(result.Capabilities, protocol.ExchangeLinkCapability) || !slices.Contains(result.Capabilities, "exchangeQuality1") || result.ExchangeNonce != nonce ||
			!protocol.ValidUsageID(result.ExchangeBoot) || expectedBoot != "" && result.ExchangeBoot != expectedBoot || boot != "" && result.ExchangeBoot != boot ||
			result.ExchangeLoad == nil || *result.ExchangeLoad < 0 || *result.ExchangeLoad > 1000 {
			return wire.ExchangeSample{}, ErrNotFound
		}
		boot = result.ExchangeBoot
		sample.Load = max(sample.Load, *result.ExchangeLoad)
		if successes > 0 {
			variation += max(prev-rtt, rtt-prev)
		}
		successes++
		sum += rtt
		prev = rtt
	}
	if successes < 2 || ctx.Err() != nil {
		return wire.ExchangeSample{}, ErrNotFound
	}
	sample.RTT = sum / int64(successes)
	sample.Jitter = variation / int64(successes-1)
	sample.Loss = (tries - successes) * 1000 / tries
	if !sample.Valid() {
		return wire.ExchangeSample{}, ErrNotFound
	}
	return sample, nil
}

// A successful registration is the start of a short-lived measurement
// worker. Stop it on removal, a different account or a relay reset. Refresh
// authorization even if the native host socket is still connected.
func (k *Kernel) startHostSamplesLocked(node string) {
	gen := k.exchangeGeneration[node]
	scope := k.exchangeSession[node]
	active, err := k.activeSessionLocked()
	if gen < 1 || !k.meteredHostLocked() || err != nil || k.sampleWorkers[node] != nil {
		return
	}
	if k.sampleWorkers == nil {
		k.sampleWorkers = make(map[string]context.CancelFunc)
	}
	ctx, cancel := context.WithCancel(active.ctx)
	k.sampleWorkers[node] = cancel
	k.startLocked(func() {
		for ctx.Err() == nil {
			k.mu.Lock()
			ok := k.sessionCurrentLocked(active) && active.relayEpoch == k.relayEpoch && k.exchangeGeneration[node] == gen &&
				(slices.Contains(k.extraRelays, node) || k.primaryExchangeLocked(node, gen))
			ready := k.meteredHostLocked()
			k.mu.Unlock()
			if !ok {
				return
			}
			if !ready {
				if !k.sleep(ctx, time.Second) {
					return
				}
				continue
			}
			next := time.Now().Add(3 * time.Second)
			attempt, end := context.WithTimeout(ctx, 6*time.Second)
			ticket, err := k.hostRegistrationTicket(attempt, node, true)
			if err == nil {
				period := min(10*time.Second, time.Unix(ticket.Exp, 0).Sub(active.client.now())/2)
				if ticket.maxAge > 0 {
					period = min(period, time.Duration(ticket.maxAge)*time.Second/2)
				}
				next = time.Now().Add(max(500*time.Millisecond, period))
				if value, err := k.sampleExchange(attempt, ticket.RelayRoute, ticket.boot); err == nil {
					var response wire.ExchangeResponse
					_ = k.deviceRequest(attempt, active, http.MethodPost, "/relay/exchange", wire.ExchangeRequest{
						Session: scope, Operation: "quality", Node: node, Generation: gen, Sample: &value, Boot: ticket.boot,
					}, &response)
				}
			}
			end()
			if !k.sleep(ctx, max(250*time.Millisecond, time.Until(next))) {
				return
			}
		}
	})
}
func (k *Kernel) primaryExchangeLocked(node string, gen int64) bool {
	return gen > 0 && k.platformRelay != nil && k.platformRelay.Node == node && k.hostRelayTicket != nil &&
		k.hostRelayTicket.Node == node && k.hostRelayTicket.ExchangeGeneration == gen
}

func (k *Kernel) stopNodeSamplesLocked(node string) {
	if stop := k.sampleWorkers[node]; stop != nil {
		stop()
		delete(k.sampleWorkers, node)
	}
	delete(k.exchangeGeneration, node)
	delete(k.exchangeSession, node)
}

func (k *Kernel) stopHostSamplesLocked() {
	for _, stop := range k.sampleWorkers {
		stop()
	}
	k.sampleWorkers = nil
	k.exchangeGeneration = nil
	k.exchangeSession = nil
}
func (k *Kernel) meteredHostLocked() bool {
	return k.canRegisterExtraLocked() && k.platformRelay.Exchange && k.state.Info.Features.ExchangeRelay && !k.requireOutboundProxy
}
